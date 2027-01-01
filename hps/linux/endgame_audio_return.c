// SPDX-License-Identifier: GPL-2.0-only
/* ACT1/PCM1 audio return, RF source mux (word 31), and signature-gated video/RF
 * sysfs controls. No DMA, arbitrary physical mapping, bridge or system reset. */
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/io.h>
#include <linux/ioport.h>
#include <linux/miscdevice.h>
#include <linux/fs.h>
#include <linux/uaccess.h>
#include <linux/mutex.h>
#include <linux/slab.h>
#include <linux/sysfs.h>
#include <linux/delay.h>
#include <linux/version.h>

#define RF_SOURCE_OFFSET 124
#define RF_SOURCE_KEY 0xADC10000u
#define VIDEO_RATE_OFFSET 120
#define VIDEO_RATE_KEY 0x56520000u
#define VBI_OFFSET 120
#define VBI_WRITE_KEY 0x56420000u
#define RF_CORRECTION_OFFSET 116
#define RF_CORRECTION_KEY 0x52430000u
#define VIDEO_DNR_OFFSET 112
#define VIDEO_DNR_KEY 0x444E0000u
#define AUDIO_MODE_OFFSET 108
#define AUDIO_MODE_KEY 0x414D0000u
#define VIDEO_CTI_OFFSET 104
#define VIDEO_CTI_KEY 0x43540000u
#define VIDEO_RFEQ_CTRL_KEY 0x52450000u
#define VIDEO_RFEQ_TAP_KEY 0x52500000u
#define VIDEO_P2_CTRL_KEY 0x50320000u
#define VIDEO_ZOOM_CTRL_KEY 0x5A4D0000u
#define VIDEO_DOC_KEY 0x444F0000u
#define VIDEO_OSD_OFFSET 100
#define VIDEO_OSD_KEY 0x4F530000u
#define VIDEO_OSD_CELL_KEY 0x4F400000u
#define VIDEO_OSD_ROWS 4u
#define VIDEO_OSD_COLS 60u
#define VIDEO_CC_ROWS 4u
#define VIDEO_CC_COLS 32u
#define VIDEO_CC_ROW_BASE 4u

struct ar_device {
	struct device *dev;
	struct resource *region;
	void __iomem *regs;
	struct miscdevice misc;
	struct mutex lock;
	bool opened, online;
	bool has_video_rate, has_rf_correction, has_video_dnr, has_video_cti, has_audio_mode, has_vbi,
	     has_video_deint, has_video_osd, has_rf_eq, has_phase2, has_video_zoom, has_video_cc_wss,
	     has_video_health, has_video_doc, has_video_snapshot;
	u32 rf_eq_req, fm_wb_req, p2_ctrl_req;
};

static bool ar_optional_csr_present(struct ar_device *d, unsigned int offset, u32 key)
{
	return (readl(d->regs + RF_SOURCE_OFFSET) >> 16) == 0xadc1 &&
	       (readl(d->regs + 108) >> 16) != 0x5246 &&
	       (readl(d->regs + offset) & ~3u) == key;
}

static bool ar_dnr_csr_present(struct ar_device *d)
{
	return (readl(d->regs + RF_SOURCE_OFFSET) >> 16) == 0xadc1 &&
	       (readl(d->regs + 108) >> 16) != 0x5246 &&
	       (readl(d->regs + VIDEO_DNR_OFFSET) & ~0xffffu) == VIDEO_DNR_KEY;
}

static bool ar_cti_csr_present(struct ar_device *d)
{
	return (readl(d->regs + RF_SOURCE_OFFSET) >> 16) == 0xadc1 &&
	       (readl(d->regs + 108) >> 16) != 0x5246 &&
	       (readl(d->regs + VIDEO_CTI_OFFSET) & ~0xfu) == VIDEO_CTI_KEY;
}

static bool ar_audio_mode_csr_present(struct ar_device *d)
{
	return (readl(d->regs + RF_SOURCE_OFFSET) >> 16) == 0xadc1 &&
	       (readl(d->regs + AUDIO_MODE_OFFSET) & ~0x1fu) == AUDIO_MODE_KEY;
}

static bool ar_vbi_csr_present(struct ar_device *d)
{
	u32 v;

	if ((readl(d->regs + RF_SOURCE_OFFSET) >> 16) != 0xadc1)
		return false;
	v = readl(d->regs + VBI_OFFSET);
	return ((v >> 24) == 0x56u || (v >> 24) == 0x57u) &&
	       (v & 0xffff0000u) != VIDEO_RATE_KEY;
}

static int ar_vbi_read_word(struct ar_device *d, u32 cmd, u32 *out)
{
	int tries;
	u32 v;

	writel(VBI_WRITE_KEY | cmd, d->regs + VBI_OFFSET);
	for (tries = 0; tries < 200; ++tries) {
		v = readl(d->regs + VBI_OFFSET);
		if ((v >> 24) == 0x56u) {
			*out = v & 0x00ffffffu;
			return 0;
		}
		if ((v >> 24) != 0x57u)
			return -ENODEV;
		udelay(1);
	}
	return -ETIMEDOUT;
}

static ssize_t vbi_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 status = 0, w[6] = { 0 };
	int i, err;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		/* Bit 3 triggers atomic snapshot of all 6 VBI words + {mask, seq} */
		err = ar_vbi_read_word(d, 0x0eu, &status);
		for (i = 0; !err && i < 6; ++i)
			err = ar_vbi_read_word(d, (u32)i, &w[i]);
		if (err)
			ret = err;
		else
			ret = sysfs_emit(buf, "%04x %02x %06x %06x %06x %06x %06x %06x\n",
					 status & 0xffffu, (status >> 16) & 0x3fu,
					 w[0], w[1], w[2], w[3], w[4], w[5]);
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RO(vbi);
static struct attribute *vbi_attrs[] = { &dev_attr_vbi.attr, NULL };
static const struct attribute_group vbi_group = { .attrs = vbi_attrs };

static bool ar_deint_csr_present(struct ar_device *d)
{
	u32 vbi_st = 0, word = 0;

	if (!ar_vbi_csr_present(d))
		return false;
	/* Read sel=6 first (top 2 bits always 0), then sel=7 (magic nibble 0xD). */
	if (ar_vbi_read_word(d, 0x0eu, &vbi_st))
		return false;
	if (ar_vbi_read_word(d, 0x07u, &word))
		return false;
	return (word >> 20) == 0xdu;
}

static ssize_t video_deint_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 word = 0;
	int err;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		err = ar_vbi_read_word(d, 0x07u, &word);
		if (err)
			ret = err;
		else if ((word >> 20) != 0xdu)
			ret = -ENODEV;
		else
			ret = sysfs_emit(buf, "%u %u %u %u %u\n",
					 (word >> 19) & 1u, (word >> 18) & 1u,
					 (word >> 17) & 1u, (word >> 16) & 1u,
					 word & 0xffffu);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_deint_store(struct device *dev, struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int val = 1;
	u32 word = 0;
	int err;
	ssize_t ret = count;

	if (!sysfs_streq(buf, "reset") && (kstrtouint(buf, 10, &val) || val != 0u))
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		/* Bit 4 emits a 1-cycle deint_clear pulse in core_clk and returns cleared sel=7. */
		err = ar_vbi_read_word(d, 0x17u, &word);
		if (err)
			ret = err;
		else if ((word >> 20) != 0xdu)
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(video_deint);
static struct attribute *video_deint_attrs[] = { &dev_attr_video_deint.attr, NULL };
static const struct attribute_group video_deint_group = { .attrs = video_deint_attrs };

static bool ar_osd_csr_present(struct ar_device *d)
{
	return (readl(d->regs + RF_SOURCE_OFFSET) >> 16) == 0xadc1 &&
	       (readl(d->regs + 108) >> 16) != 0x5246 &&
	       (readl(d->regs + VIDEO_OSD_OFFSET) & ~0xffu) == VIDEO_OSD_KEY;
}

static int ar_osd_write_ctrl(struct ar_device *d, u32 osd_en, u32 cc_en, u32 edge_mask)
{
	u32 w = VIDEO_OSD_KEY | (osd_en & 1u) | ((cc_en & 1u) << 1) | ((edge_mask & 3u) << 2);
	u32 v;

	writel(w, d->regs + VIDEO_OSD_OFFSET);
	v = readl(d->regs + VIDEO_OSD_OFFSET);
	if ((v & ~0xffu) != VIDEO_OSD_KEY || (v & 1u) != (osd_en & 1u) ||
	    ((v >> 2) & 1u) != (cc_en & 1u) || ((v >> 3) & 3u) != (edge_mask & 3u))
		return -EIO;
	return 0;
}

static ssize_t video_osd_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 value;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_osd_csr_present(d)) {
		ret = -ENODEV;
	} else {
		value = readl(d->regs + VIDEO_OSD_OFFSET);
		ret = sysfs_emit(buf, "%u %u\n", value & 1u, (value >> 1) & 1u);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_osd_store(struct device *dev, struct device_attribute *attr,
			       const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int enable;
	ssize_t ret = count;

	if (kstrtouint(buf, 10, &enable) || enable > 1u)
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_osd_csr_present(d)) {
		ret = -ENODEV;
	} else {
		u32 cur = readl(d->regs + VIDEO_OSD_OFFSET);
		int err = ar_osd_write_ctrl(d, enable, (cur >> 2) & 1u, (cur >> 3) & 3u);

		if (err)
			ret = err;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(video_osd);

static ssize_t video_cc_en_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 value;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_osd_csr_present(d)) {
		ret = -ENODEV;
	} else {
		value = readl(d->regs + VIDEO_OSD_OFFSET);
		ret = sysfs_emit(buf, "%u %u\n", (value >> 2) & 1u, (value >> 5) & 1u);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_cc_en_store(struct device *dev, struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int enable;
	ssize_t ret = count;

	if (kstrtouint(buf, 10, &enable) || enable > 1u)
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_osd_csr_present(d)) {
		ret = -ENODEV;
	} else {
		u32 cur = readl(d->regs + VIDEO_OSD_OFFSET);
		int err = ar_osd_write_ctrl(d, cur & 1u, enable, (cur >> 3) & 3u);

		if (err)
			ret = err;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(video_cc_en);

static ssize_t video_edge_mask_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 value;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_osd_csr_present(d)) {
		ret = -ENODEV;
	} else {
		value = readl(d->regs + VIDEO_OSD_OFFSET);
		ret = sysfs_emit(buf, "%u %u\n", (value >> 3) & 3u, (value >> 6) & 3u);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_edge_mask_store(struct device *dev, struct device_attribute *attr,
				     const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int mode;
	ssize_t ret = count;

	if (kstrtouint(buf, 10, &mode) || mode > 3u)
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_osd_csr_present(d)) {
		ret = -ENODEV;
	} else {
		u32 cur = readl(d->regs + VIDEO_OSD_OFFSET);
		int err = ar_osd_write_ctrl(d, cur & 1u, (cur >> 2) & 1u, mode);

		if (err)
			ret = err;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(video_edge_mask);

/* Encoded text grid: up to 4 '\n'-separated rows, each a sequence of (attr, ch) pairs
 * where attr in '0'..'7' (bit 2 = bg_en, bits 1:0 = color) and ch in 0x20..0x7f.
 * Omitted trailing columns and rows are automatically cleared to transparent spaces. */
static ssize_t video_osd_cells_store(struct device *dev, struct device_attribute *attr,
				     const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u16 cells[VIDEO_OSD_ROWS * VIDEO_OSD_COLS];
	unsigned int row = 0, col = 0, r, c;
	size_t i = 0;
	ssize_t ret = count;

	for (i = 0; i < VIDEO_OSD_ROWS * VIDEO_OSD_COLS; ++i)
		cells[i] = 0x0020u;

	i = 0;
	while (i < count) {
		unsigned char a, ch;

		if (buf[i] == '\n') {
			if (row >= VIDEO_OSD_ROWS)
				return -EINVAL;
			++row;
			col = 0;
			++i;
			continue;
		}
		if (buf[i] == '\r') {
			++i;
			continue;
		}
		if (row >= VIDEO_OSD_ROWS || col >= VIDEO_OSD_COLS || i + 1 >= count)
			return -EINVAL;
		a = (unsigned char)buf[i];
		ch = (unsigned char)buf[i + 1];
		if (a < '0' || a > '7' || ch < 0x20u || ch > 0x7fu)
			return -EINVAL;
		cells[row * VIDEO_OSD_COLS + col] = (u16)(((a - '0') << 7) | ch);
		++col;
		i += 2;
	}

	mutex_lock(&d->lock);
	if (!d->online || !ar_osd_csr_present(d)) {
		ret = -ENODEV;
	} else {
		for (r = 0; r < VIDEO_OSD_ROWS; ++r) {
			for (c = 0; c < VIDEO_OSD_COLS; ++c) {
				u32 addr = (r << 6) | c;
				u32 word = VIDEO_OSD_CELL_KEY | (addr << 10) |
					   (u32)cells[r * VIDEO_OSD_COLS + c];
				writel(word, d->regs + VIDEO_OSD_OFFSET);
			}
		}
		readl(d->regs + VIDEO_OSD_OFFSET);
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_WO(video_osd_cells);

/* Bottom 4x32 CEA-608 closed caption grid (char_ram rows 4..7, cols 0..31). */
static ssize_t video_cc_cells_store(struct device *dev, struct device_attribute *attr,
				    const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u16 cells[VIDEO_CC_ROWS * VIDEO_CC_COLS];
	unsigned int row = 0, col = 0, r, c;
	size_t i = 0;
	ssize_t ret = count;

	for (i = 0; i < VIDEO_CC_ROWS * VIDEO_CC_COLS; ++i)
		cells[i] = 0x0020u;

	i = 0;
	while (i < count) {
		unsigned char a, ch;

		if (buf[i] == '\n') {
			if (row >= VIDEO_CC_ROWS)
				return -EINVAL;
			++row;
			col = 0;
			++i;
			continue;
		}
		if (buf[i] == '\r') {
			++i;
			continue;
		}
		if (row >= VIDEO_CC_ROWS || col >= VIDEO_CC_COLS || i + 1 >= count)
			return -EINVAL;
		a = (unsigned char)buf[i];
		ch = (unsigned char)buf[i + 1];
		if (a < '0' || a > '7' || ch < 0x20u || ch > 0x7fu)
			return -EINVAL;
		cells[row * VIDEO_CC_COLS + col] = (u16)(((a - '0') << 7) | ch);
		++col;
		i += 2;
	}

	mutex_lock(&d->lock);
	if (!d->online || !ar_osd_csr_present(d)) {
		ret = -ENODEV;
	} else {
		for (r = 0; r < VIDEO_CC_ROWS; ++r) {
			for (c = 0; c < VIDEO_CC_COLS; ++c) {
				u32 addr = ((VIDEO_CC_ROW_BASE + r) << 6) | c;
				u32 word = VIDEO_OSD_CELL_KEY | (addr << 10) |
					   (u32)cells[r * VIDEO_CC_COLS + c];
				writel(word, d->regs + VIDEO_OSD_OFFSET);
			}
		}
		readl(d->regs + VIDEO_OSD_OFFSET);
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_WO(video_cc_cells);

static struct attribute *video_osd_attrs[] = {
	&dev_attr_video_osd.attr,
	&dev_attr_video_osd_cells.attr,
	&dev_attr_video_cc_en.attr,
	&dev_attr_video_cc_cells.attr,
	&dev_attr_video_edge_mask.attr,
	NULL,
};
static const struct attribute_group video_osd_group = { .attrs = video_osd_attrs };

static ssize_t video_rate_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 value;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online) {
		ret = -ENODEV;
	} else {
		value = readl(d->regs + VIDEO_RATE_OFFSET);
		if ((value & ~3u) != VIDEO_RATE_KEY)
			ret = -ENODEV;
		else
			ret = sysfs_emit(buf, "%u %u\n", value & 1u, (value >> 1) & 1u);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_rate_store(struct device *dev, struct device_attribute *attr,
				const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int rate;
	ssize_t ret = count;

	if (kstrtouint(buf, 10, &rate) || rate > 1)
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_optional_csr_present(d, VIDEO_RATE_OFFSET, VIDEO_RATE_KEY)) {
		ret = -ENODEV;
	} else {
		writel(VIDEO_RATE_KEY | rate, d->regs + VIDEO_RATE_OFFSET);
		if ((readl(d->regs + VIDEO_RATE_OFFSET) & ~2u) != (VIDEO_RATE_KEY | rate))
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(video_rate);
static struct attribute *video_attrs[] = { &dev_attr_video_rate.attr, NULL };
static const struct attribute_group video_group = { .attrs = video_attrs };

static ssize_t rf_correction_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 value;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online) {
		ret = -ENODEV;
	} else {
		value = readl(d->regs + RF_CORRECTION_OFFSET);
		if ((value & ~3u) != RF_CORRECTION_KEY)
			ret = -ENODEV;
		else
			ret = sysfs_emit(buf, "%u %u\n", value & 1u, (value >> 1) & 1u);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t rf_correction_store(struct device *dev, struct device_attribute *attr,
				   const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int value;
	ssize_t ret = count;

	if (kstrtouint(buf, 10, &value) || value > 1)
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_optional_csr_present(d, RF_CORRECTION_OFFSET, RF_CORRECTION_KEY)) {
		ret = -ENODEV;
	} else {
		writel(RF_CORRECTION_KEY | value, d->regs + RF_CORRECTION_OFFSET);
		if ((readl(d->regs + RF_CORRECTION_OFFSET) & ~2u) != (RF_CORRECTION_KEY | value))
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(rf_correction);
static struct attribute *rf_correction_attrs[] = { &dev_attr_rf_correction.attr, NULL };
static const struct attribute_group rf_correction_group = { .attrs = rf_correction_attrs };

static ssize_t video_dnr_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 value;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online) {
		ret = -ENODEV;
	} else {
		value = readl(d->regs + VIDEO_DNR_OFFSET);
		if ((value & ~0xffffu) != VIDEO_DNR_KEY)
			ret = -ENODEV;
		else
			ret = sysfs_emit(buf, "%u %u %u %u %u %u %u %u %u %u\n",
					 value & 3u, (value >> 2) & 3u,
					 (value >> 4) & 3u, (value >> 6) & 3u,
					 (value >> 8) & 3u, (value >> 10) & 3u,
					 (value >> 12) & 1u, (value >> 13) & 1u,
					 (value >> 14) & 1u, (value >> 15) & 1u);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_dnr_store(struct device *dev, struct device_attribute *attr,
			       const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int y_mode, c_mode, dehalo_mode = 0, rf_mtf_mode = 0, ire0_mode = 0;
	u32 req;
	char extra;
	int parsed;
	ssize_t ret = count;

	parsed = sscanf(buf, "%u %u %u %u %u %c", &y_mode, &c_mode, &dehalo_mode, &rf_mtf_mode,
			&ire0_mode, &extra);
	if ((parsed < 2 || parsed > 5) ||
	    y_mode > 3u || c_mode > 3u || dehalo_mode > 3u || rf_mtf_mode > 1u || ire0_mode > 1u)
		return -EINVAL;
	req = (ire0_mode << 14) | (rf_mtf_mode << 12) | (dehalo_mode << 8) | (c_mode << 2) | y_mode;
	mutex_lock(&d->lock);
	if (!d->online || !ar_dnr_csr_present(d)) {
		ret = -ENODEV;
	} else {
		writel(VIDEO_DNR_KEY | req, d->regs + VIDEO_DNR_OFFSET);
		if ((readl(d->regs + VIDEO_DNR_OFFSET) & ~0xacf0u) != (VIDEO_DNR_KEY | req))
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(video_dnr);
static struct attribute *video_dnr_attrs[] = { &dev_attr_video_dnr.attr, NULL };
static const struct attribute_group video_dnr_group = { .attrs = video_dnr_attrs };

static ssize_t video_cti_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 value;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online) {
		ret = -ENODEV;
	} else {
		value = readl(d->regs + VIDEO_CTI_OFFSET);
		if ((value & ~0xfu) != VIDEO_CTI_KEY)
			ret = -ENODEV;
		else
			ret = sysfs_emit(buf, "%u %u\n",
					 value & 3u, (value >> 2) & 3u);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_cti_store(struct device *dev, struct device_attribute *attr,
			       const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int mode;
	ssize_t ret = count;

	if (kstrtouint(buf, 10, &mode) || mode > 3u)
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_cti_csr_present(d)) {
		ret = -ENODEV;
	} else {
		writel(VIDEO_CTI_KEY | mode, d->regs + VIDEO_CTI_OFFSET);
		if ((readl(d->regs + VIDEO_CTI_OFFSET) & ~0xcu) != (VIDEO_CTI_KEY | mode))
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(video_cti);
static struct attribute *video_cti_attrs[] = { &dev_attr_video_cti.attr, NULL };
static const struct attribute_group video_cti_group = { .attrs = video_cti_attrs };

static bool ar_rfeq_csr_present(struct ar_device *d)
{
	u32 w7 = 0, w8 = 0, w9 = 0;

	if (!ar_cti_csr_present(d) || !ar_vbi_csr_present(d))
		return false;
	if (ar_vbi_read_word(d, 0x07u, &w7))
		return false;
	if (ar_vbi_read_word(d, 0x28u, &w8))
		return false;
	if (((w8 >> 4) & 0xfu) != 0xeu)
		return false;
	if (w8 == w7 && (ar_vbi_read_word(d, 0x21u, &w9) || w9 == w7))
		return false;
	d->rf_eq_req = w8 & 1u;
	d->fm_wb_req = (w8 >> 2) & 1u;
	return true;
}

static s32 ar_sign_extend_24(u32 v)
{
	v &= 0x00ffffffu;
	return (v & 0x00800000u) ? (s32)(v | 0xff000000u) : (s32)v;
}

static ssize_t video_fm_wb_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 w8 = 0;
	int err;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		err = ar_vbi_read_word(d, 0x28u, &w8);
		if (err)
			ret = err;
		else if (((w8 >> 4) & 0xfu) != 0xeu)
			ret = -ENODEV;
		else
			ret = sysfs_emit(buf, "%u %u\n",
					 (w8 >> 2) & 1u, (w8 >> 3) & 1u);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_fm_wb_store(struct device *dev, struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int mode;
	u32 w8 = 0;
	int err;
	ssize_t ret = count;

	if (kstrtouint(buf, 10, &mode) || mode > 1u)
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_cti_csr_present(d) || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		u32 cur_rf_eq = d->rf_eq_req;

		if (!ar_vbi_read_word(d, 0x28u, &w8) && ((w8 >> 4) & 0xfu) == 0xeu)
			cur_rf_eq = w8 & 1u;
		writel(VIDEO_RFEQ_CTRL_KEY | (mode << 1) | cur_rf_eq,
		       d->regs + VIDEO_CTI_OFFSET);
		d->fm_wb_req = mode;
		d->rf_eq_req = cur_rf_eq;
		udelay(2);
		err = ar_vbi_read_word(d, 0x28u, &w8);
		if (err)
			ret = err;
		else if (((w8 >> 4) & 0xfu) != 0xeu || ((w8 >> 2) & 1u) != mode)
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_rf_eq_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 w[6] = { 0 };
	int i, err;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		/* sel=8..13: bit 5 selects RF telemetry bank, bit 3 freezes snapshot */
		err = ar_vbi_read_word(d, 0x28u, &w[0]);
		if (!err && ((w[0] >> 4) & 0xfu) != 0xeu)
			err = -ENODEV;
		for (i = 1; !err && i < 6; ++i)
			err = ar_vbi_read_word(d, 0x20u | (u32)i, &w[i]);
		if (err)
			ret = err;
		else
			ret = sysfs_emit(buf, "%u %u %u %u %u %u %d %d\n",
					 w[0] & 1u, (w[0] >> 1) & 1u,
					 (w[0] >> 8) & 0xffffu,
					 w[1], w[2], w[3],
					 ar_sign_extend_24(w[4]),
					 ar_sign_extend_24(w[5]));
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_rf_eq_store(struct device *dev, struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	char kbuf[256];
	char *p, *tok;
	int taps[14];
	bool has_taps = false;
	u32 next_en = 0, w8 = 0;
	int i, err;
	ssize_t ret = count;

	if (count == 0 || count >= sizeof(kbuf))
		return -EINVAL;
	memcpy(kbuf, buf, count);
	kbuf[count] = '\0';
	p = strim(kbuf);

	if (strcmp(p, "0") == 0 || strcmp(p, "off") == 0) {
		next_en = 0u;
	} else if (strcmp(p, "1") == 0 || strcmp(p, "on") == 0) {
		next_en = 1u;
	} else if (strncmp(p, "apply ", 6) == 0 || strncmp(p, "taps ", 5) == 0) {
		has_taps = true;
		next_en = (p[0] == 'a') ? 1u : 2u; /* 2 = keep current enable */
		p = strim(p + ((p[0] == 'a') ? 6 : 5));
		for (i = 0; i < 14; ++i) {
			tok = strsep(&p, " \t");
			while (tok && *tok == '\0')
				tok = strsep(&p, " \t");
			if (!tok || kstrtoint(tok, 10, &taps[i]) ||
			    taps[i] < -32768 || taps[i] > 32767)
				return -EINVAL;
		}
		while (p && (*p == ' ' || *p == '\t'))
			++p;
		if (p && *p != '\0')
			return -EINVAL;
	} else {
		return -EINVAL;
	}

	mutex_lock(&d->lock);
	if (!d->online || !ar_cti_csr_present(d) || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		u32 cur_rf_eq = d->rf_eq_req;
		u32 cur_fm_wb = d->fm_wb_req;
		u32 want_en;

		if (!ar_vbi_read_word(d, 0x28u, &w8) && ((w8 >> 4) & 0xfu) == 0xeu) {
			cur_rf_eq = w8 & 1u;
			cur_fm_wb = (w8 >> 2) & 1u;
		}
		want_en = (next_en <= 1u) ? next_en : cur_rf_eq;

		if (has_taps) {
			for (i = 0; i < 14; ++i) {
				u32 idx = (u32)(i >> 1);
				u32 imag = (u32)(i & 1);
				u32 word = VIDEO_RFEQ_TAP_KEY | (idx << 17) |
					   (imag << 16) | ((u32)taps[i] & 0xffffu);
				writel(word, d->regs + VIDEO_CTI_OFFSET);
				udelay(1);
			}
		}
		writel(VIDEO_RFEQ_CTRL_KEY | (has_taps ? 4u : 0u) |
		       (cur_fm_wb << 1) | want_en,
		       d->regs + VIDEO_CTI_OFFSET);
		d->rf_eq_req = want_en;
		d->fm_wb_req = cur_fm_wb;
		udelay(2);
		err = ar_vbi_read_word(d, 0x28u, &w8);
		if (err)
			ret = err;
		else if (((w8 >> 4) & 0xfu) != 0xeu || (w8 & 1u) != want_en)
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}

static DEVICE_ATTR_RW(video_fm_wb);
static DEVICE_ATTR_RW(video_rf_eq);
static struct attribute *rf_eq_attrs[] = {
	&dev_attr_video_rf_eq.attr,
	&dev_attr_video_fm_wb.attr,
	NULL,
};
static const struct attribute_group rf_eq_group = { .attrs = rf_eq_attrs };

static u32 ar_read_b5_slope(struct ar_device *d)
{
	u32 w21 = 0;

	/* sel=21 (cmd 0x45, magic nibble 0x6) exposes live hardware b5_slope[3:0]. */
	if (!ar_vbi_read_word(d, 0x45u, &w21) && (w21 >> 20) == 0x6u)
		return w21 & 0xfu;
	return (d->p2_ctrl_req >> 8) & 0xfu;
}

static bool ar_phase2_csr_present(struct ar_device *d)
{
	u32 w6 = 0, w14 = 0, w15 = 0, slope = 4u;

	if (!ar_cti_csr_present(d) || !ar_vbi_csr_present(d))
		return false;
	/* Read sel=6 first (top 2 bits always 0), then sel=14 (magic nibble 0x2) & sel=15. */
	if (ar_vbi_read_word(d, 0x0eu, &w6))
		return false;
	if (ar_vbi_read_word(d, 0x26u, &w14))
		return false;
	if ((w14 >> 20) != 0x2u || w14 == w6)
		return false;
	if (ar_vbi_read_word(d, 0x27u, &w15))
		return false;
	d->p2_ctrl_req = (4u << 8) | (((w14 >> 15) & 0xfu) << 1) | ((w15 >> 20) & 1u);
	slope = ar_read_b5_slope(d);
	d->p2_ctrl_req = (slope << 8) | (d->p2_ctrl_req & 0xffu);
	return true;
}

static int ar_sign_extend_6(u32 v)
{
	v &= 0x3fu;
	return (v & 0x20u) ? (int)(v | ~0x3fu) : (int)v;
}

static ssize_t video_phase2_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 w14 = 0, w15 = 0;
	int err;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		err = ar_vbi_read_word(d, 0x26u, &w14);
		if (!err && (w14 >> 20) != 0x2u)
			err = -ENODEV;
		if (!err)
			err = ar_vbi_read_word(d, 0x27u, &w15);
		if (err)
			ret = err;
		else {
			u32 slope = ar_read_b5_slope(d);

			d->p2_ctrl_req = (slope << 8) | (d->p2_ctrl_req & 0xffu);
			ret = sysfs_emit(buf, "%u %u %u %u %u %u %u %d %u %u %u %u %u %u\n",
					 (w15 >> 20) & 1u,
					 (w14 >> 15) & 1u,
					 (w14 >> 16) & 1u,
					 (w14 >> 17) & 1u,
					 (w14 >> 18) & 1u,
					 slope,
					 (w14 >> 14) & 1u,
					 ar_sign_extend_6((w14 >> 8) & 0x3fu),
					 w14 & 0xffu,
					 (w14 >> 19) & 1u,
					 (w15 >> 23) & 1u,
					 (w15 >> 21) & 3u,
					 (w15 >> 10) & 0x3ffu,
					 w15 & 0x3ffu);
		}
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_phase2_store(struct device *dev, struct device_attribute *attr,
				  const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int rfsic, yc_align, asym_iq, cfl, b5, b5_slope = 4;
	u32 req, w14 = 0, w15 = 0;
	char extra;
	int parsed, err;
	ssize_t ret = count;

	parsed = sscanf(buf, "%u %u %u %u %u %u %c",
			&rfsic, &yc_align, &asym_iq, &cfl, &b5, &b5_slope, &extra);
	if ((parsed != 5 && parsed != 6) ||
	    rfsic > 1u || yc_align > 1u || asym_iq > 1u || cfl > 1u || b5 > 1u ||
	    (parsed == 6 && b5_slope > 15u))
		return -EINVAL;

	mutex_lock(&d->lock);
	if (!d->online || !ar_cti_csr_present(d) || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		if (parsed == 5)
			b5_slope = ar_read_b5_slope(d);
		req = (b5_slope << 8) | (b5 << 4) | (cfl << 3) |
		      (asym_iq << 2) | (yc_align << 1) | rfsic;
		writel(VIDEO_P2_CTRL_KEY | req, d->regs + VIDEO_CTI_OFFSET);
		d->p2_ctrl_req = req;
		udelay(2);
		err = ar_vbi_read_word(d, 0x26u, &w14);
		if (!err)
			err = ar_vbi_read_word(d, 0x27u, &w15);
		if (err)
			ret = err;
		else if ((w14 >> 20) != 0x2u ||
			 ((w14 >> 15) & 0xfu) != ((b5 << 3) | (cfl << 2) | (asym_iq << 1) | yc_align) ||
			 ((w15 >> 20) & 1u) != rfsic)
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}

static DEVICE_ATTR_RW(video_phase2);
static struct attribute *phase2_attrs[] = { &dev_attr_video_phase2.attr, NULL };
static const struct attribute_group phase2_group = { .attrs = phase2_attrs };

static bool ar_zoom_csr_present(struct ar_device *d)
{
	u32 w6 = 0, w16 = 0;

	if (!ar_cti_csr_present(d) || !ar_vbi_csr_present(d))
		return false;
	if (ar_vbi_read_word(d, 0x0eu, &w6))
		return false;
	if (ar_vbi_read_word(d, 0x40u, &w16))
		return false;
	return (w16 >> 20) == 0xau;
}

static ssize_t video_zoom_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 w16 = 0;
	int err;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		err = ar_vbi_read_word(d, 0x40u, &w16);
		if (err)
			ret = err;
		else if ((w16 >> 20) != 0xau)
			ret = -ENODEV;
		else
			ret = sysfs_emit(buf, "%u %u %u %u\n",
					 (w16 >> 7) & 3u, w16 & 0x7fu,
					 (w16 >> 16) & 3u, (w16 >> 9) & 0x7fu);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_zoom_store(struct device *dev, struct device_attribute *attr,
				const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int mode, vstart = 60u;
	u32 req, w16 = 0;
	char extra;
	int parsed, err;
	ssize_t ret = count;

	parsed = sscanf(buf, "%u %u %c", &mode, &vstart, &extra);
	if ((parsed != 1 && parsed != 2) || mode > 2u || vstart > 120u)
		return -EINVAL;
	req = (mode << 7) | vstart;
	mutex_lock(&d->lock);
	if (!d->online || !ar_cti_csr_present(d) || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		writel(VIDEO_ZOOM_CTRL_KEY | req, d->regs + VIDEO_CTI_OFFSET);
		udelay(2);
		err = ar_vbi_read_word(d, 0x40u, &w16);
		if (err)
			ret = err;
		else if ((w16 >> 20) != 0xau || (w16 & 0x1ffu) != req)
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}

static DEVICE_ATTR_RW(video_zoom);
static struct attribute *video_zoom_attrs[] = { &dev_attr_video_zoom.attr, NULL };
static const struct attribute_group video_zoom_group = { .attrs = video_zoom_attrs };

static bool ar_cc_wss_csr_present(struct ar_device *d)
{
	u32 w17 = 0, w18 = 0;

	if (!ar_vbi_csr_present(d))
		return false;
	/* Peek sel=17 (snap=0 -> cmd 0x41) and sel=18 (cmd 0x42) without popping CC FIFO. */
	if (ar_vbi_read_word(d, 0x41u, &w17))
		return false;
	if (ar_vbi_read_word(d, 0x42u, &w18))
		return false;
	return (w17 >> 20) == 0xcu && (w18 >> 20) == 0x5u;
}

static ssize_t video_cc_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 pairs[16];
	unsigned int count = 0, present = 0, i;
	int err = 0;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		for (i = 0; i < 16u; ++i) {
			u32 w = 0;

			/* sel=17 with snap=1 (cmd 0x49) pops one queued pair when valid. */
			err = ar_vbi_read_word(d, 0x49u, &w);
			if (err)
				break;
			if ((w >> 20) != 0xcu) {
				err = -ENODEV;
				break;
			}
			if (i == 0u)
				present = (w >> 18) & 1u;
			if (w & (1u << 17))
				pairs[count++] = w & 0x1ffffu;
			else
				break;
			if (!(w & (1u << 19)))
				break;
		}
		if (err && count == 0u) {
			ret = err;
		} else {
			int len = sysfs_emit(buf, "%u", present);

			for (i = 0; i < count; ++i)
				len += sysfs_emit_at(buf, len, " %05x", pairs[i]);
			len += sysfs_emit_at(buf, len, "\n");
			ret = len;
		}
	}
	mutex_unlock(&d->lock);
	return ret;
}
static struct device_attribute dev_attr_video_cc = __ATTR(video_cc, 0400, video_cc_show, NULL);

static ssize_t video_wss_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 w18 = 0;
	int err;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		err = ar_vbi_read_word(d, 0x42u, &w18);
		if (err)
			ret = err;
		else if ((w18 >> 20) != 0x5u)
			ret = -ENODEV;
		else
			ret = sysfs_emit(buf, "%u %u %04x\n",
					 (w18 >> 19) & 1u, (w18 >> 14) & 0x1fu, w18 & 0x3fffu);
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RO(video_wss);

static struct attribute *video_cc_wss_attrs[] = {
	&dev_attr_video_cc.attr,
	&dev_attr_video_wss.attr,
	NULL,
};
static const struct attribute_group video_cc_wss_group = { .attrs = video_cc_wss_attrs };

static bool ar_video_health_csr_present(struct ar_device *d)
{
	u32 w19 = 0, w20 = 0;

	if (!ar_vbi_csr_present(d))
		return false;
	/* sel=19 (cmd 0x43, sig 0xB) and sel=20 (cmd 0x44, sig 0xF). */
	if (ar_vbi_read_word(d, 0x43u, &w19))
		return false;
	if (ar_vbi_read_word(d, 0x44u, &w20))
		return false;
	return (w19 >> 20) == 0xbu && (w20 >> 20) == 0xfu;
}

static ssize_t video_health_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 w19 = 0, w20 = 0;
	int err;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		err = ar_vbi_read_word(d, 0x43u, &w19);
		if (!err && (w19 >> 20) != 0xbu)
			err = -ENODEV;
		if (!err)
			err = ar_vbi_read_word(d, 0x44u, &w20);
		if (!err && (w20 >> 20) != 0xfu)
			err = -ENODEV;
		if (err) {
			ret = err;
		} else {
			int ped_min_q2 = (int)(s8)((w19 >> 11) & 0xffu);

			ret = sysfs_emit(buf, "%u %d %u %u %u %u %u\n",
					 (w19 >> 19) & 1u,
					 ped_min_q2,
					 (w19 >> 6) & 0x1fu,
					 (w19 >> 1) & 0x1fu,
					 w19 & 1u,
					 (w20 >> 16) & 0xfu,
					 w20 & 0xffffu);
		}
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RO(video_health);
static struct attribute *video_health_attrs[] = { &dev_attr_video_health.attr, NULL };
static const struct attribute_group video_health_group = { .attrs = video_health_attrs };

static bool ar_video_doc_csr_present(struct ar_device *d)
{
	u32 w22 = 0, w23 = 0;

	if (!ar_cti_csr_present(d) || !ar_vbi_csr_present(d))
		return false;
	/* sel=22 (cmd 0x46, sig 0xC) and sel=23 (cmd 0x47, sig 0x9). */
	if (ar_vbi_read_word(d, 0x46u, &w22))
		return false;
	if (ar_vbi_read_word(d, 0x47u, &w23))
		return false;
	return (w22 >> 20) == 0xcu && (w23 >> 20) == 0x9u &&
	       ((w22 >> 16) & 3u) <= 2u && ((w22 >> 18) & 3u) <= 2u;
}

static ssize_t video_doc_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 w22 = 0, w23 = 0;
	int err;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		err = ar_vbi_read_word(d, 0x46u, &w22);
		if (!err && (w22 >> 20) != 0xcu)
			err = -ENODEV;
		if (!err)
			err = ar_vbi_read_word(d, 0x47u, &w23);
		if (!err && (w23 >> 20) != 0x9u)
			err = -ENODEV;
		if (err) {
			ret = err;
		} else {
			ret = sysfs_emit(buf, "%u %u %u %u\n",
					 (w22 >> 16) & 3u,
					 (w22 >> 18) & 3u,
					 w22 & 0xffffu,
					 w23 & 0xffffu);
		}
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t video_doc_store(struct device *dev, struct device_attribute *attr,
			       const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int mode;
	u32 w22 = 0;
	int err;
	ssize_t ret = count;

	if (kstrtouint(buf, 10, &mode) || mode > 2u)
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_cti_csr_present(d) || !ar_vbi_csr_present(d)) {
		ret = -ENODEV;
	} else {
		writel(VIDEO_DOC_KEY | mode, d->regs + VIDEO_CTI_OFFSET);
		udelay(2);
		err = ar_vbi_read_word(d, 0x46u, &w22);
		if (err)
			ret = err;
		else if ((w22 >> 20) != 0xcu || ((w22 >> 16) & 3u) != mode)
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(video_doc);
static struct attribute *video_doc_attrs[] = { &dev_attr_video_doc.attr, NULL };
static const struct attribute_group video_doc_group = { .attrs = video_doc_attrs };

static ssize_t audio_mode_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	u32 value;
	ssize_t ret;

	mutex_lock(&d->lock);
	if (!d->online) {
		ret = -ENODEV;
	} else {
		value = readl(d->regs + AUDIO_MODE_OFFSET);
		if ((value & ~0x1fu) != AUDIO_MODE_KEY)
			ret = -ENODEV;
		else
			ret = sysfs_emit(buf, "%u %u %u\n",
					 value & 3u, (value >> 2) & 3u, (value >> 4) & 1u);
	}
	mutex_unlock(&d->lock);
	return ret;
}

static ssize_t audio_mode_store(struct device *dev, struct device_attribute *attr,
				const char *buf, size_t count)
{
	struct ar_device *d = dev_get_drvdata(dev);
	unsigned int mode;
	ssize_t ret = count;

	if (kstrtouint(buf, 10, &mode) || mode > 3u)
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online || !ar_audio_mode_csr_present(d)) {
		ret = -ENODEV;
	} else {
		writel(AUDIO_MODE_KEY | mode, d->regs + AUDIO_MODE_OFFSET);
		if ((readl(d->regs + AUDIO_MODE_OFFSET) & ~0x1cu) != (AUDIO_MODE_KEY | mode))
			ret = -EIO;
	}
	mutex_unlock(&d->lock);
	return ret;
}
static DEVICE_ATTR_RW(audio_mode);
static struct attribute *audio_mode_attrs[] = { &dev_attr_audio_mode.attr, NULL };
static const struct attribute_group audio_mode_group = { .attrs = audio_mode_attrs };

/* Single-lock batched snapshot of all non-destructive video/audio CSR telemetry.
 * Replaces ~14 separate sysfs open/read/mutex round-trips per dashboard poll tick. */
static ssize_t video_snapshot_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ar_device *d = dev_get_drvdata(dev);
	int len = 0;

	mutex_lock(&d->lock);
	if (!d->online) {
		mutex_unlock(&d->lock);
		return -ENODEV;
	}
	if (d->has_video_rate) {
		u32 v = readl(d->regs + VIDEO_RATE_OFFSET);
		if ((v & ~3u) == VIDEO_RATE_KEY)
			len += sysfs_emit_at(buf, len, "video_rate=%u %u\n", v & 1u, (v >> 1) & 1u);
	}
	if (d->has_rf_correction) {
		u32 v = readl(d->regs + RF_CORRECTION_OFFSET);
		if ((v & ~3u) == RF_CORRECTION_KEY)
			len += sysfs_emit_at(buf, len, "rf_correction=%u %u\n", v & 1u, (v >> 1) & 1u);
	}
	if (d->has_video_dnr) {
		u32 v = readl(d->regs + VIDEO_DNR_OFFSET);
		if ((v & ~0xffffu) == VIDEO_DNR_KEY)
			len += sysfs_emit_at(buf, len,
					     "video_dnr=%u %u %u %u %u %u %u %u %u %u\n",
					     v & 3u, (v >> 2) & 3u,
					     (v >> 4) & 3u, (v >> 6) & 3u,
					     (v >> 8) & 3u, (v >> 10) & 3u,
					     (v >> 12) & 1u, (v >> 13) & 1u,
					     (v >> 14) & 1u, (v >> 15) & 1u);
	}
	if (d->has_video_cti) {
		u32 v = readl(d->regs + VIDEO_CTI_OFFSET);
		if ((v & ~0xfu) == VIDEO_CTI_KEY)
			len += sysfs_emit_at(buf, len, "video_cti=%u %u\n", v & 3u, (v >> 2) & 3u);
	}
	if (d->has_audio_mode) {
		u32 v = readl(d->regs + AUDIO_MODE_OFFSET);
		if ((v & ~0x1fu) == AUDIO_MODE_KEY)
			len += sysfs_emit_at(buf, len, "audio_mode=%u %u %u\n",
					     v & 3u, (v >> 2) & 3u, (v >> 4) & 1u);
	}
	if (d->has_video_osd && ar_osd_csr_present(d)) {
		u32 v = readl(d->regs + VIDEO_OSD_OFFSET);
		len += sysfs_emit_at(buf, len, "video_osd=%u %u\n", v & 1u, (v >> 1) & 1u);
		len += sysfs_emit_at(buf, len, "video_cc_en=%u %u\n", (v >> 2) & 1u, (v >> 5) & 1u);
		len += sysfs_emit_at(buf, len, "video_edge_mask=%u %u\n", (v >> 3) & 3u, (v >> 6) & 3u);
	}
	if (ar_vbi_csr_present(d)) {
		if (d->has_vbi) {
			u32 status = 0, w[6] = { 0 };
			int i, err = ar_vbi_read_word(d, 0x0eu, &status);
			for (i = 0; !err && i < 6; ++i)
				err = ar_vbi_read_word(d, (u32)i, &w[i]);
			if (!err)
				len += sysfs_emit_at(buf, len,
						     "vbi=%04x %02x %06x %06x %06x %06x %06x %06x\n",
						     status & 0xffffu, (status >> 16) & 0x3fu,
						     w[0], w[1], w[2], w[3], w[4], w[5]);
		}
		if (d->has_video_deint) {
			u32 w = 0;
			if (!ar_vbi_read_word(d, 0x07u, &w) && (w >> 20) == 0xdu)
				len += sysfs_emit_at(buf, len, "video_deint=%u %u %u %u %u\n",
						     (w >> 19) & 1u, (w >> 18) & 1u,
						     (w >> 17) & 1u, (w >> 16) & 1u, w & 0xffffu);
		}
		if (d->has_rf_eq) {
			u32 w[6] = { 0 };
			int i, err = ar_vbi_read_word(d, 0x28u, &w[0]);
			if (!err && ((w[0] >> 4) & 0xfu) == 0xeu) {
				len += sysfs_emit_at(buf, len, "video_fm_wb=%u %u\n",
						     (w[0] >> 2) & 1u, (w[0] >> 3) & 1u);
				for (i = 1; !err && i < 6; ++i)
					err = ar_vbi_read_word(d, 0x20u | (u32)i, &w[i]);
				if (!err)
					len += sysfs_emit_at(buf, len,
							     "video_rf_eq=%u %u %u %u %u %u %d %d\n",
							     w[0] & 1u, (w[0] >> 1) & 1u,
							     (w[0] >> 8) & 0xffffu,
							     w[1], w[2], w[3],
							     ar_sign_extend_24(w[4]),
							     ar_sign_extend_24(w[5]));
			}
		}
		if (d->has_phase2) {
			u32 w14 = 0, w15 = 0;
			if (!ar_vbi_read_word(d, 0x26u, &w14) && (w14 >> 20) == 0x2u &&
			    !ar_vbi_read_word(d, 0x27u, &w15)) {
				u32 slope = ar_read_b5_slope(d);

				d->p2_ctrl_req = (slope << 8) | (d->p2_ctrl_req & 0xffu);
				len += sysfs_emit_at(buf, len,
						     "video_phase2=%u %u %u %u %u %u %u %d %u %u %u %u %u %u\n",
						     (w15 >> 20) & 1u,
						     (w14 >> 15) & 1u, (w14 >> 16) & 1u,
						     (w14 >> 17) & 1u, (w14 >> 18) & 1u,
						     slope,
						     (w14 >> 14) & 1u,
						     ar_sign_extend_6((w14 >> 8) & 0x3fu),
						     w14 & 0xffu, (w14 >> 19) & 1u,
						     (w15 >> 23) & 1u, (w15 >> 21) & 3u,
						     (w15 >> 10) & 0x3ffu, w15 & 0x3ffu);
			}
		}
		if (d->has_video_zoom) {
			u32 w16 = 0;
			if (!ar_vbi_read_word(d, 0x40u, &w16) && (w16 >> 20) == 0xau)
				len += sysfs_emit_at(buf, len, "video_zoom=%u %u %u %u\n",
						     (w16 >> 7) & 3u, w16 & 0x7fu,
						     (w16 >> 16) & 3u, (w16 >> 9) & 0x7fu);
		}
		if (d->has_video_cc_wss) {
			u32 w18 = 0;
			if (!ar_vbi_read_word(d, 0x42u, &w18) && (w18 >> 20) == 0x5u)
				len += sysfs_emit_at(buf, len, "video_wss=%u %u %04x\n",
						     (w18 >> 19) & 1u, (w18 >> 14) & 0x1fu,
						     w18 & 0x3fffu);
		}
		if (d->has_video_health) {
			u32 w19 = 0, w20 = 0;
			if (!ar_vbi_read_word(d, 0x43u, &w19) && (w19 >> 20) == 0xbu &&
			    !ar_vbi_read_word(d, 0x44u, &w20) && (w20 >> 20) == 0xfu)
				len += sysfs_emit_at(buf, len, "video_health=%u %d %u %u %u %u %u\n",
						     (w19 >> 19) & 1u,
						     (int)(s8)((w19 >> 11) & 0xffu),
						     (w19 >> 6) & 0x1fu, (w19 >> 1) & 0x1fu,
						     w19 & 1u,
						     (w20 >> 16) & 0xfu, w20 & 0xffffu);
		}
		if (d->has_video_doc) {
			u32 w22 = 0, w23 = 0;
			if (!ar_vbi_read_word(d, 0x46u, &w22) && (w22 >> 20) == 0xcu &&
			    !ar_vbi_read_word(d, 0x47u, &w23) && (w23 >> 20) == 0x9u)
				len += sysfs_emit_at(buf, len, "video_doc=%u %u %u %u\n",
						     (w22 >> 16) & 3u,
						     (w22 >> 18) & 3u,
						     w22 & 0xffffu,
						     w23 & 0xffffu);
		}
	}
	mutex_unlock(&d->lock);
	return len;
}
static DEVICE_ATTR_RO(video_snapshot);
static struct attribute *video_snapshot_attrs[] = { &dev_attr_video_snapshot.attr, NULL };
static const struct attribute_group video_snapshot_group = { .attrs = video_snapshot_attrs };

static int ar_open(struct inode *inode, struct file *file)
{
	struct ar_device *d = container_of(file->private_data, struct ar_device, misc);
	int ret = 0;

	mutex_lock(&d->lock);
	if (!d->online || d->opened)
		ret = -EBUSY;
	else {
		d->opened = true;
		file->private_data = d;
	}
	mutex_unlock(&d->lock);
	return ret;
}

static int ar_release(struct inode *inode, struct file *file)
{
	struct ar_device *d = file->private_data;
	u32 status;
	bool cleanup;

	mutex_lock(&d->lock);
	if (d->online) {
		if ((readl(d->regs + RF_SOURCE_OFFSET) & 0xffff0000u) == RF_SOURCE_KEY) {
			writel(RF_SOURCE_KEY, d->regs + RF_SOURCE_OFFSET);
			readl(d->regs + RF_SOURCE_OFFSET);
		}
		status = readl(d->regs + 4);
		if (status & 16) {
			writel(3, d->regs);
			readl(d->regs + 4);
		} /* Mute, never reset another endpoint. */
	}
	d->opened = false;
	cleanup = !d->online;
	mutex_unlock(&d->lock);
	if (cleanup) {
		iounmap(d->regs);
		release_mem_region(d->region->start, resource_size(d->region));
		put_device(d->dev);
		kfree(d);
	}
	return 0;
}

static ssize_t ar_read(struct file *file, char __user *buf, size_t n, loff_t *off)
{
	struct ar_device *d = file->private_data;
	u32 v;

	if (n != 4 || *off < 0 || *off > 124 || (*off & 3))
		return -EINVAL;
	mutex_lock(&d->lock);
	if (!d->online) {
		mutex_unlock(&d->lock);
		return -ENODEV;
	}
	v = readl(d->regs + *off);
	mutex_unlock(&d->lock);
	if (copy_to_user(buf, &v, 4))
		return -EFAULT;
	*off += 4;
	return 4;
}

/* One bounded batch, same PCM1 register sequence as single-word writes.
 * Exclusive open + mutex excludes commit/reset; ownership cannot change until
 * a later COMMIT, so the fabric cannot backpressure this unowned bank. */
static ssize_t ar_packet(struct ar_device *d, const char __user *buf, size_t n)
{
	u32 *words, status, mail;
	size_t i;
	ssize_t ret = n;

	if (n < 40 || n > 2080 || (n & 7))
		return -EINVAL;
	words = memdup_user(buf, n);
	if (IS_ERR(words))
		return PTR_ERR(words);
	if (words[5] != (n - 32) / 8 || words[6] || words[7]) {
		ret = -EINVAL;
		goto free_words;
	}
	for (i = 9; i < n / 4; i += 2) {
		if (words[i] > 3) {
			ret = -EINVAL;
			goto free_words;
		}
	}
	mutex_lock(&d->lock);
	if (!d->online) {
		ret = -ENODEV;
		goto unlock;
	}
	status = readl(d->regs + 4);
	mail = readl(d->regs + 68);
	if ((status & 8) || (mail & 8)) {
		ret = -EIO;
		goto unlock;
	}
	if ((status & 2) || !(status & 16) || (mail & 128)) {
		ret = -EAGAIN;
		goto unlock;
	}
	if (!(mail & 16) || (mail & 256)) {
		ret = -EINVAL;
		goto unlock;
	}
	for (i = 0; i < 8; i++)
		writel(words[i], d->regs + 88);
	for (i = 8; i < n / 4; i += 2) {
		writel(words[i], d->regs + 92);
		writel(words[i + 1], d->regs + 96);
	}
	readl(d->regs + 68);
unlock:
	mutex_unlock(&d->lock);
free_words:
	kfree(words);
	return ret;
}

static ssize_t ar_write(struct file *file, const char __user *buf, size_t n, loff_t *off)
{
	struct ar_device *d = file->private_data;
	u32 v, status, mail;
	int ret = 4;
	unsigned int w;

	if (*off == 88 && n != 4)
		return ar_packet(d, buf, n);
	if (n != 4 || *off < 0 || *off > 124 || (*off & 3))
		return -EINVAL;
	if (copy_from_user(&v, buf, 4))
		return -EFAULT;
	w = *off / 4;
	mutex_lock(&d->lock);
	if (!d->online) {
		ret = -ENODEV;
		goto out;
	}
	if (w == 31 && (readl(d->regs + RF_SOURCE_OFFSET) & 0xffff0000u) == RF_SOURCE_KEY) {
		u32 source = readl(d->regs + RF_SOURCE_OFFSET);

		if ((v & 0xfffffffcu) != RF_SOURCE_KEY || (v & 3u) == 3u) {
			ret = -EINVAL;
			goto out;
		}
		if ((v & 3u) && (source & 0x2fu)) {
			ret = -EAGAIN;
			goto out;
		}
		writel(v, d->regs + RF_SOURCE_OFFSET);
		readl(d->regs + RF_SOURCE_OFFSET);
		*off += 4;
		goto out;
	}
	status = readl(d->regs + 4);
	if (status & 2) {
		ret = -EAGAIN;
		goto out;
	}
	if (w >= 16) {
		if (!(status & 16)) {
			ret = (status & 8) ? -EIO : -EAGAIN;
			goto out;
		}
		mail = readl(d->regs + 17 * 4);
		if (mail & 8) {
			ret = -EIO;
			goto out;
		}
		if (w >= 25 && w <= 30) {
			ret = -EINVAL;
			goto out;
		}
		if (w >= 22 && w <= 24 && (mail & 128)) {
			ret = -EAGAIN;
			goto out;
		}
	}
	writel(v, d->regs + *off);
	readl(d->regs + 4);
	*off += 4;
out:
	mutex_unlock(&d->lock);
	return ret;
}

static const struct file_operations ar_ops = {
	.owner = THIS_MODULE,
	.open = ar_open,
	.release = ar_release,
	.read = ar_read,
	.write = ar_write,
	.llseek = noop_llseek,
};

static int ar_probe(struct platform_device *pdev)
{
	int ret;
	struct ar_device *d;
	struct resource *res = platform_get_resource(pdev, IORESOURCE_MEM, 0);

	if (!res || resource_size(res) != 128)
		return -EINVAL;
	d = kzalloc(sizeof(*d), GFP_KERNEL);
	if (!d)
		return -ENOMEM;
	d->dev = &pdev->dev;
	mutex_init(&d->lock);
	d->region = request_mem_region(res->start, resource_size(res), "endgame-audio-return");
	if (!d->region) {
		ret = -EBUSY;
		goto free_state;
	}
	d->regs = ioremap(res->start, 128);
	if (!d->regs) {
		ret = -ENOMEM;
		goto free_region;
	}
	if (readl(d->regs) != 0x41435431 || readl(d->regs + 64) != 0x50434d31) {
		ret = -ENODEV;
		goto free_regs;
	}
	d->misc.minor = MISC_DYNAMIC_MINOR;
	d->misc.name = "endgame-audio-return";
	d->misc.fops = &ar_ops;
	d->misc.parent = d->dev;
	d->misc.mode = 0600;
	d->online = true;
	platform_set_drvdata(pdev, d);
	if (ar_optional_csr_present(d, VIDEO_RATE_OFFSET, VIDEO_RATE_KEY)) {
		ret = sysfs_create_group(&d->dev->kobj, &video_group);
		if (ret)
			goto free_regs;
		d->has_video_rate = true;
	}
	if (ar_optional_csr_present(d, RF_CORRECTION_OFFSET, RF_CORRECTION_KEY)) {
		ret = sysfs_create_group(&d->dev->kobj, &rf_correction_group);
		if (ret)
			goto remove_video_group;
		d->has_rf_correction = true;
	}
	if (ar_dnr_csr_present(d)) {
		ret = sysfs_create_group(&d->dev->kobj, &video_dnr_group);
		if (ret)
			goto remove_rf_correction_group;
		d->has_video_dnr = true;
	}
	if (ar_cti_csr_present(d)) {
		ret = sysfs_create_group(&d->dev->kobj, &video_cti_group);
		if (ret)
			goto remove_video_dnr_group;
		d->has_video_cti = true;
	}
	if (ar_audio_mode_csr_present(d)) {
		ret = sysfs_create_group(&d->dev->kobj, &audio_mode_group);
		if (ret)
			goto remove_video_cti_group;
		d->has_audio_mode = true;
	}
	/* Probe all VBI-muxed CSR capabilities under lock before publishing sysfs groups. */
	mutex_lock(&d->lock);
	{
		bool probe_vbi = ar_vbi_csr_present(d);
		bool probe_deint = ar_deint_csr_present(d);
		bool probe_osd = ar_osd_csr_present(d);
		bool probe_rfeq = ar_rfeq_csr_present(d);
		bool probe_phase2 = ar_phase2_csr_present(d);
		bool probe_zoom = ar_zoom_csr_present(d);
		bool probe_cc_wss = ar_cc_wss_csr_present(d);
		bool probe_health = ar_video_health_csr_present(d);
		bool probe_doc = ar_video_doc_csr_present(d);

		mutex_unlock(&d->lock);
		if (probe_vbi) {
			ret = sysfs_create_group(&d->dev->kobj, &vbi_group);
			if (ret)
				goto remove_audio_mode_group;
			d->has_vbi = true;
		}
		if (probe_deint) {
			ret = sysfs_create_group(&d->dev->kobj, &video_deint_group);
			if (ret)
				goto remove_vbi_group;
			d->has_video_deint = true;
		}
		if (probe_osd) {
			ret = sysfs_create_group(&d->dev->kobj, &video_osd_group);
			if (ret)
				goto remove_video_deint_group;
			d->has_video_osd = true;
		}
		if (probe_rfeq) {
			ret = sysfs_create_group(&d->dev->kobj, &rf_eq_group);
			if (ret)
				goto remove_video_osd_group;
			d->has_rf_eq = true;
		}
		if (probe_phase2) {
			ret = sysfs_create_group(&d->dev->kobj, &phase2_group);
			if (ret)
				goto remove_rf_eq_group;
			d->has_phase2 = true;
		}
		if (probe_zoom) {
			ret = sysfs_create_group(&d->dev->kobj, &video_zoom_group);
			if (ret)
				goto remove_phase2_group;
			d->has_video_zoom = true;
		}
		if (probe_cc_wss) {
			ret = sysfs_create_group(&d->dev->kobj, &video_cc_wss_group);
			if (ret)
				goto remove_video_zoom_group;
			d->has_video_cc_wss = true;
		}
		if (probe_health) {
			ret = sysfs_create_group(&d->dev->kobj, &video_health_group);
			if (ret)
				goto remove_video_cc_wss_group;
			d->has_video_health = true;
		}
		if (probe_doc) {
			ret = sysfs_create_group(&d->dev->kobj, &video_doc_group);
			if (ret)
				goto remove_video_health_group;
			d->has_video_doc = true;
		}
	}
	if (d->has_vbi || d->has_video_dnr || d->has_audio_mode) {
		ret = sysfs_create_group(&d->dev->kobj, &video_snapshot_group);
		if (ret)
			goto remove_video_doc_group;
		d->has_video_snapshot = true;
	}
	ret = misc_register(&d->misc);
	if (ret)
		goto remove_video_snapshot_group;
	/* Retain struct/MMIO across detach if an open FD still references d. */
	get_device(d->dev);
	return 0;
remove_video_snapshot_group:
	if (d->has_video_snapshot)
		sysfs_remove_group(&d->dev->kobj, &video_snapshot_group);
remove_video_doc_group:
	if (d->has_video_doc)
		sysfs_remove_group(&d->dev->kobj, &video_doc_group);
remove_video_health_group:
	if (d->has_video_health)
		sysfs_remove_group(&d->dev->kobj, &video_health_group);
remove_video_cc_wss_group:
	if (d->has_video_cc_wss)
		sysfs_remove_group(&d->dev->kobj, &video_cc_wss_group);
remove_video_zoom_group:
	if (d->has_video_zoom)
		sysfs_remove_group(&d->dev->kobj, &video_zoom_group);
remove_phase2_group:
	if (d->has_phase2)
		sysfs_remove_group(&d->dev->kobj, &phase2_group);
remove_rf_eq_group:
	if (d->has_rf_eq)
		sysfs_remove_group(&d->dev->kobj, &rf_eq_group);
remove_video_osd_group:
	if (d->has_video_osd)
		sysfs_remove_group(&d->dev->kobj, &video_osd_group);
remove_video_deint_group:
	if (d->has_video_deint)
		sysfs_remove_group(&d->dev->kobj, &video_deint_group);
remove_vbi_group:
	if (d->has_vbi)
		sysfs_remove_group(&d->dev->kobj, &vbi_group);
remove_audio_mode_group:
	if (d->has_audio_mode)
		sysfs_remove_group(&d->dev->kobj, &audio_mode_group);
remove_video_cti_group:
	if (d->has_video_cti)
		sysfs_remove_group(&d->dev->kobj, &video_cti_group);
remove_video_dnr_group:
	if (d->has_video_dnr)
		sysfs_remove_group(&d->dev->kobj, &video_dnr_group);
remove_rf_correction_group:
	if (d->has_rf_correction)
		sysfs_remove_group(&d->dev->kobj, &rf_correction_group);
remove_video_group:
	if (d->has_video_rate)
		sysfs_remove_group(&d->dev->kobj, &video_group);
free_regs:
	iounmap(d->regs);
free_region:
	release_mem_region(res->start, resource_size(res));
free_state:
	kfree(d);
	return ret;
}

static void ar_detach(struct platform_device *pdev)
{
	struct ar_device *d = platform_get_drvdata(pdev);
	bool busy;

	misc_deregister(&d->misc);
	if (d->has_video_snapshot)
		sysfs_remove_group(&d->dev->kobj, &video_snapshot_group);
	if (d->has_video_doc)
		sysfs_remove_group(&d->dev->kobj, &video_doc_group);
	if (d->has_video_health)
		sysfs_remove_group(&d->dev->kobj, &video_health_group);
	if (d->has_video_cc_wss)
		sysfs_remove_group(&d->dev->kobj, &video_cc_wss_group);
	if (d->has_video_zoom)
		sysfs_remove_group(&d->dev->kobj, &video_zoom_group);
	if (d->has_phase2)
		sysfs_remove_group(&d->dev->kobj, &phase2_group);
	if (d->has_rf_eq)
		sysfs_remove_group(&d->dev->kobj, &rf_eq_group);
	if (d->has_video_osd)
		sysfs_remove_group(&d->dev->kobj, &video_osd_group);
	if (d->has_video_deint)
		sysfs_remove_group(&d->dev->kobj, &video_deint_group);
	if (d->has_vbi)
		sysfs_remove_group(&d->dev->kobj, &vbi_group);
	if (d->has_audio_mode)
		sysfs_remove_group(&d->dev->kobj, &audio_mode_group);
	if (d->has_video_cti)
		sysfs_remove_group(&d->dev->kobj, &video_cti_group);
	if (d->has_video_dnr)
		sysfs_remove_group(&d->dev->kobj, &video_dnr_group);
	if (d->has_rf_correction)
		sysfs_remove_group(&d->dev->kobj, &rf_correction_group);
	if (d->has_video_rate)
		sysfs_remove_group(&d->dev->kobj, &video_group);
	mutex_lock(&d->lock);
	if ((readl(d->regs + RF_SOURCE_OFFSET) & 0xffff0000u) == RF_SOURCE_KEY) {
		writel(RF_SOURCE_KEY, d->regs + RF_SOURCE_OFFSET);
		readl(d->regs + RF_SOURCE_OFFSET);
	}
	if (readl(d->regs + 4) & 16) {
		writel(3, d->regs);
		readl(d->regs + 4);
	}
	d->online = false;
	busy = d->opened;
	mutex_unlock(&d->lock);
	if (!busy) {
		iounmap(d->regs);
		release_mem_region(d->region->start, resource_size(d->region));
		put_device(d->dev);
		kfree(d);
	}
}

#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 11, 0)
static int ar_remove(struct platform_device *pdev) { ar_detach(pdev); return 0; }
#else
static void ar_remove(struct platform_device *pdev) { ar_detach(pdev); }
#endif

static const struct of_device_id ar_match[] = {
	{ .compatible = "endgame,audio-return-1.0" },
	{ }
};
MODULE_DEVICE_TABLE(of, ar_match);

static struct platform_driver ar_driver = {
	.probe = ar_probe,
	.remove = ar_remove,
	.driver = {
		.name = "endgame-audio-return",
		.of_match_table = ar_match,
		.suppress_bind_attrs = true,
	},
};
module_platform_driver(ar_driver);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Bounded ACT1/PCM1 audio return, RF source mux, and optional video/RF sysfs transport");
