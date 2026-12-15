// SPDX-License-Identifier: GPL-2.0
/* Fixed RFS1 DMA uploader. No user DMA addresses, mmap, global reset or DMA recording. */
#include <linux/module.h>
#include <linux/miscdevice.h>
#include <linux/fs.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/ioport.h>
#include <linux/uaccess.h>
#include <linux/compat.h>
#include <linux/dmaengine.h>
#include <linux/dma-mapping.h>
#include <linux/completion.h>
#include <linux/mutex.h>
#include <linux/ktime.h>

#define CSR_BASE 0x20020000
#define FIFO_BASE 0x40040000
#define BANK_BYTES 4160000
#define RF_READ _IOWR('R', 0, struct rf_reg)
#define RF_WRITE _IOW('R', 1, struct rf_reg)
struct rf_reg { __u32 offset, value; };
extern struct dma_async_tx_descriptor *endgame_fifo_memcpy(struct dma_chan *,
	dma_addr_t, dma_addr_t, size_t, unsigned long);

static void __iomem *csr;
static struct dma_chan *channel;
static struct device *dma_dev;
static void *buffer;
static dma_addr_t buffer_dma, fifo_dma;
static struct completion done;
static enum dmaengine_tx_result result;
static DEFINE_MUTEX(lock);
static bool opened, failed, pinned;
static unsigned long long copy_ns,dma_ns,upload_bytes,upload_calls;
module_param(copy_ns,ullong,0444);module_param(dma_ns,ullong,0444);
module_param(upload_bytes,ullong,0444);module_param(upload_calls,ullong,0444);

static bool select_channel(struct dma_chan *chan, void *unused)
{
	return !strcmp(dev_name(chan->device->dev), "10db0000.dma-controller");
}

static void completed(void *unused, const struct dmaengine_result *r)
{
	result = r ? r->result : DMA_TRANS_ABORTED;
	complete(&done);
}

/* Retain all mappings, buffers, descriptors and module code if stop fails. */
static int stop_dma(void)
{
	int ret = dmaengine_terminate_sync(channel);
	if (ret && !pinned) {
		__module_get(THIS_MODULE);
		pinned = true;
		pr_err("endgame_rf_dma: controller stop failed; resources pinned until reboot\n");
	}
	return ret;
}

static void abort_epoch(void)
{
	failed = true;
	stop_dma();
	writel(3, csr + 24);
	readl(csr + 4);
}

static int rf_open(struct inode *inode, struct file *file)
{
	u32 status;
	int ret = 0;
	mutex_lock(&lock);
	if (opened || pinned) { ret = -EBUSY; goto out; }
	if (readl(csr) != 0x52465331 || readl(csr + 28) != 130000 ||
	    readl(csr + 32) != 39900000 || readl(csr + 36)) {
		ret = -ENODEV; goto out;
	}
	status = readl(csr + 4);
	if (readl(csr + 48) != 0x52535431 && ((status & 0x77) || !(status & 8))) { ret = -EBUSY; goto out; }
	opened = true;
out:
	mutex_unlock(&lock);
	return ret ? ret : nonseekable_open(inode, file);
}

static int rf_release(struct inode *inode, struct file *file)
{
	u32 status;
	mutex_lock(&lock);
	status = readl(csr + 4);
	if ((status & 64) && (!(status & 16) || (status & 6)))
		abort_epoch();
	opened = false;
	mutex_unlock(&lock);
	return 0;
}

static long rf_ioctl(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct rf_reg reg;
	int ret = 0;
	if (cmd != RF_READ && cmd != RF_WRITE) return -ENOTTY;
	if (copy_from_user(&reg, (void __user *)arg, sizeof(reg))) return -EFAULT;
	if (reg.offset > 56 || reg.offset % 4) return -EINVAL;
	mutex_lock(&lock);
	if (cmd == RF_READ) {
		reg.value = readl(csr + reg.offset);
		if (copy_to_user((void __user *)arg, &reg, sizeof(reg))) ret = -EFAULT;
	} else if (reg.offset == 56) {
        /* Mode is selected only before the first descriptor in a fresh epoch. */
        u32 status = readl(csr + 4);
        if (failed || pinned || reg.value > 1 || readl(csr + 52) != 0x4c445031 ||
            (status & 0x177) || !(status & 8)) { ret = -EINVAL; goto out; }
        writel(reg.value, csr + 56);
        if (readl(csr + 56) != reg.value || (readl(csr + 4) & 6)) ret = -EIO;
    } else if (reg.offset < 8 || reg.offset > 24 ||
		   (reg.offset == 20 && reg.value > 1) ||
		   (reg.offset == 16 && (!reg.value || reg.value > 130000)) ||
		   (reg.offset == 24 && (!reg.value || reg.value > 4))) {
		ret = -EINVAL;
	} else if (reg.offset == 24 && reg.value == 4) {
        u32 status;
        /* Exclusive mutex fences all DMA submissions. Never reopen pinned DMA. */
        if (pinned || readl(csr + 48) != 0x52535431) { ret = -EIO; goto out; }
        status = readl(csr + 4);
        if (!(status & 64) || !(status & (16 | 6))) { ret = -EBUSY; goto out; }
        if (stop_dma()) { ret = -EIO; goto out; }
        writel(4, csr + 24);
        ret = readl_poll_timeout(csr + 4, status,
                                !(status & 0x177) && (status & 8), 100, 1000000);
        if (!ret) failed = false;
        else failed = true;
    } else if (reg.offset == 24 && reg.value == 3) {
		abort_epoch();
	} else if (failed) {
		ret = -EIO;
	} else {
		writel(reg.value, csr + reg.offset);
		readl(csr + 4); /* Order commands before subsequent DMA. */
	}
out:
	mutex_unlock(&lock);
	return ret;
}

static ssize_t rf_write(struct file *file, const char __user *data,
			 size_t count, loff_t *pos)
{
	struct dma_async_tx_descriptor *tx;
	dma_cookie_t cookie;
 u64 started;
	ssize_t ret;
    u32 expected, words;
	if (!count || count > BANK_BYTES || count % 16) return -EINVAL;
	mutex_lock(&lock);
	if (failed) { ret = -EIO; goto out; }
	words = readl(csr + 16);
    expected = (readl(csr + 52) == 0x4c445031 && readl(csr + 56) == 1) ?
               ALIGN(words * 20, 16) : words * 32;
    if ((readl(csr + 4) & 7) != 1 || !words || words > 130000 || expected != count) {
		ret = -EINVAL; goto fail;
	}
	started=ktime_get_ns();
	if (copy_from_user(buffer, data, count)) { ret = -EFAULT; goto fail; }
	copy_ns+=ktime_get_ns()-started;started=ktime_get_ns();
	reinit_completion(&done);
	result = DMA_TRANS_ABORTED;
	dma_wmb();
	tx = endgame_fifo_memcpy(channel, fifo_dma, buffer_dma, count,
		DMA_PREP_INTERRUPT | DMA_CTRL_ACK);
	if (!tx) { ret = -ENOMEM; goto fail; }
	tx->callback_result = completed;
	cookie = dmaengine_submit(tx);
	if (dma_submit_error(cookie)) { ret = -EIO; goto fail; }
	dma_async_issue_pending(channel);
	if (!wait_for_completion_timeout(&done, msecs_to_jiffies(2000))) {
		ret = -ETIMEDOUT; goto fail;
	}
	if (result != DMA_TRANS_NOERROR || readl(csr + 4) & 6) {
		ret = -EIO; goto fail;
	}
	dma_ns+=ktime_get_ns()-started;upload_bytes+=count;upload_calls++;
	/* FPGA memory-seal ACK remains the caller's separate completion fence. */
	ret = count;
	goto out;
fail:
	abort_epoch();
out:
	mutex_unlock(&lock);
	return ret;
}

static const struct file_operations rf_fops = {
	.owner = THIS_MODULE, .open = rf_open, .release = rf_release,
	.unlocked_ioctl = rf_ioctl,
#ifdef CONFIG_COMPAT
	.compat_ioctl = compat_ptr_ioctl,
#endif
	.write = rf_write,
};
static struct miscdevice rf_misc = {
	.minor = MISC_DYNAMIC_MINOR, .name = "endgame-rf-dma",
	.fops = &rf_fops, .mode = 0600,
};

static int __init rf_init(void)
{
	dma_cap_mask_t mask;
	int ret = -EBUSY;
	if (!request_mem_region(CSR_BASE, 4096, "endgame-rf-dma")) return ret;
	if (!request_mem_region(FIFO_BASE, 4096, "endgame-rf-dma")) goto csr_region;
	csr = ioremap(CSR_BASE, 4096);
	if (!csr) { ret = -ENOMEM; goto fifo_region; }
	/* No FPGA register access until an explicit open on the qualified image. */
	dma_cap_zero(mask); dma_cap_set(DMA_MEMCPY, mask);
	channel = dma_request_channel(mask, select_channel, NULL);
	if (!channel) { ret = -ENODEV; goto unmap; }
	dma_dev = dmaengine_get_dma_device(channel);
	buffer = dma_alloc_coherent(dma_dev, BANK_BYTES, &buffer_dma, GFP_KERNEL);
	if (!buffer) { ret = -ENOMEM; goto release; }
	/*
	 * DMA_FROM_DEVICE is required here: Linux's DMA/IOMMU API defines direction
	 * relative to the DMA master (dma_dev), so DMA_FROM_DEVICE maps the target
	 * FIFO MMIO page with IOMMU_WRITE permission for DMA writes into DAR.
	 * Using DMA_TO_DEVICE maps it IOMMU_READ-only and triggers SMMUv3 F_PERMISSION.
	 */
	fifo_dma = dma_map_resource(dma_dev, FIFO_BASE, 4096, DMA_FROM_DEVICE, 0);
	if (dma_mapping_error(dma_dev, fifo_dma)) { ret = -EIO; goto free; }
	if (fifo_dma & 4095) { ret = -EINVAL; goto resource; }
	init_completion(&done);
	ret = misc_register(&rf_misc);
	if (!ret) return 0;
resource:
	dma_unmap_resource(dma_dev, fifo_dma, 4096, DMA_FROM_DEVICE, 0);
free:
	dma_free_coherent(dma_dev, BANK_BYTES, buffer, buffer_dma);
release:
	dma_release_channel(channel);
unmap:
	iounmap(csr);
fifo_region:
	release_mem_region(FIFO_BASE, 4096);
csr_region:
	release_mem_region(CSR_BASE, 4096);
	return ret;
}

static void __exit rf_exit(void)
{
	/* No open files or active submissions can survive module refcount zero. */
	misc_deregister(&rf_misc);
	dmaengine_synchronize(channel);
	dma_unmap_resource(dma_dev, fifo_dma, 4096, DMA_FROM_DEVICE, 0);
	dma_free_coherent(dma_dev, BANK_BYTES, buffer, buffer_dma);
	dma_release_channel(channel);
	iounmap(csr);
	release_mem_region(FIFO_BASE, 4096);
	release_mem_region(CSR_BASE, 4096);
}
module_init(rf_init);
module_exit(rf_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Bounded exclusive RFS1 HPS DMA uploader");
