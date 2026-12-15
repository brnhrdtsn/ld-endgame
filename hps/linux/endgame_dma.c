// SPDX-License-Identifier: GPL-2.0-only
/* Experimental polling driver. Successful probe pins its resources until reboot.
 * No module_exit: unload, dynamic overlays and FPGA reconfiguration unsupported.
 * This deliberate lifetime restriction prevents process exit from unmapping DMA.
 */
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/io.h>
#include <linux/ioport.h>
#include <linux/dma-mapping.h>
#include <linux/miscdevice.h>
#include <linux/fs.h>
#include <linux/uaccess.h>
#include <linux/compat.h>
#include <linux/mutex.h>
#include <linux/slab.h>
#include <linux/version.h>
#include "endgame_uapi.h"
#include "endgame_core.h"

struct eg_device {
	struct device *dev;
	void __iomem *regs;
	struct resource *region;
	struct miscdevice misc;
	struct mutex lock;
	struct eg_core core;
	void *cpu[EG_SLOTS];
	dma_addr_t dma[EG_SLOTS];
	u32 address[EG_SLOTS];
	size_t read_offset;
	bool opened, online;
};
static u32 eg_read_reg(void *ctx, unsigned int offset)
{
	struct eg_device *d = ctx;
	return readl(d->regs + offset);
}
static void eg_write_reg(void *ctx, unsigned int offset, u32 value)
{
	struct eg_device *d = ctx;
	writel(value, d->regs + offset);
	/* Flush posted CSR writes before subsequent ownership decisions. */
	readl(d->regs + 0x18);
}
static int eg_open_file(struct inode *inode, struct file *file)
{
	struct eg_device *d = container_of(file->private_data, struct eg_device, misc);
	struct eg_io io = { d, eg_read_reg, eg_write_reg };
	int ret = 0;
	mutex_lock(&d->lock);
	if (!d->online || d->opened || (d->core.started && !d->core.done)) {
		ret = -EBUSY;
	} else {
		eg_init(&d->core, io, d->address);
		d->read_offset = 0;
		d->opened = true;
		file->private_data = d;
	}
	mutex_unlock(&d->lock);
	return ret ? ret : nonseekable_open(inode, file);
}
static int eg_close_file(struct inode *inode, struct file *file)
{
	struct eg_device *d = file->private_data;
	mutex_lock(&d->lock);
	if (d->online)
		eg_abort(&d->core);
	d->opened = false;
	mutex_unlock(&d->lock);
	return 0;
}
static long eg_ioctl_file(struct file *file, unsigned int cmd, unsigned long arg)
{
	struct eg_device *d = file->private_data;
	struct eg_core *c = &d->core;
	struct eg_message m = {0};
	void __user *user = (void __user *)arg;
	int ret = 0, event;
	bool output = false;
	if (cmd == EG_SUBMIT || cmd == EG_START || cmd == EG_RELEASE) {
		if (copy_from_user(&m, user, sizeof(m)))
			return -EFAULT;
		if (m.kind || m.words || m.error || m.reserved ||
		    (cmd == EG_START ? (m.slot || m.token) : m.value))
			return -EINVAL;
	}
	mutex_lock(&d->lock);
	if (!d->online) {
		ret = -ENODEV;
		goto out;
	}
	switch (cmd) {
	case EG_INFO:
		m.kind = 1; /* ABI version */
		m.slot = EG_SLOTS;
		m.words = EG_BYTES / 8;
		output = true;
		break;
	case EG_SUBMIT:
		ret = eg_submit(c, m.slot, m.token);
		break;
	case EG_START:
		/* Coherent memory still needs ordered device ownership. */
		dma_wmb();
		ret = eg_start(c, m.value);
		break;
	case EG_STOP:
		eg_stop(c);
		break;
	case EG_EVENT:
		event = eg_event(c);
		if (event <= 0) {
			ret = event ? event : -EAGAIN;
			if (event < 0)
				eg_abort(c);
			break;
		}
		m.kind = event;
		if (event == EG_COMPLETION) {
			dma_rmb();
			m.slot = c->held;
			m.token = c->token[c->held];
			m.words = c->held_words;
			m.error = c->held_error;
		} else {
			m.value = c->cancelled;
		}
		output = true;
		break;
	case EG_RELEASE:
		/* A successful nonempty completion must be completely read first. */
		if (c->held >= 0 && d->read_offset != (size_t)c->held_words * 8) {
			ret = -EBUSY;
			break;
		}
		ret = eg_release(c, m.slot, m.token);
		if (!ret)
			d->read_offset = 0;
		break;
	case EG_ABORT:
		eg_abort(c);
		break;
	default:
		ret = -ENOTTY;
	}
	if (!ret && output && copy_to_user(user, &m, sizeof(m)))
		ret = -EFAULT; /* Event stays held; retry is safe. */
out:
	mutex_unlock(&d->lock);
	return ret;
}
static ssize_t eg_read_file(struct file *file, char __user *out,
			    size_t size, loff_t *position)
{
	struct eg_device *d = file->private_data;
	struct eg_core *c = &d->core;
	ssize_t ret;
	mutex_lock(&d->lock);
	if (!d->online || c->aborted || c->held < 0 || c->held_error) {
		ret = -EIO;
		goto out;
	}
	size = min(size, (size_t)c->held_words * 8 - d->read_offset);
	dma_rmb();
	if (copy_to_user(out, (char *)d->cpu[c->held] + d->read_offset, size)) {
		ret = -EFAULT;
		goto out;
	}
	d->read_offset += size;
	ret = size;
out:
	mutex_unlock(&d->lock);
	return ret;
}
static const struct file_operations eg_fops = {
	.owner = THIS_MODULE,
	.open = eg_open_file,
	.release = eg_close_file,
	.unlocked_ioctl = eg_ioctl_file,
#ifdef CONFIG_COMPAT
	.compat_ioctl = compat_ptr_ioctl,
#endif
	.read = eg_read_file,
};
static int eg_probe(struct platform_device *pdev)
{
	struct eg_device *d;
	struct resource *res;
	int ret, i;
	u32 status;
	res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	if (!res || resource_size(res) < 0x28)
		return -EINVAL;
	d = kzalloc(sizeof(*d), GFP_KERNEL);
	if (!d)
		return -ENOMEM;
	d->dev = &pdev->dev;
	mutex_init(&d->lock);
	d->region = request_mem_region(res->start, resource_size(res), "endgame-dma");
	if (!d->region) { ret = -EBUSY; goto free_state; }
	d->regs = ioremap(res->start, resource_size(res));
	if (!d->regs) { ret = -ENOMEM; goto free_region; }
	status = eg_read_reg(d, 0x18);
	if (status != EG_CAN_START) { ret = -EBUSY; goto free_regs; }
	ret = dma_set_mask_and_coherent(d->dev, DMA_BIT_MASK(32));
	if (ret)
		goto free_regs;
	for (i = 0; i < EG_SLOTS; i++) {
		d->cpu[i] = dma_alloc_coherent(d->dev, EG_BYTES, &d->dma[i], GFP_KERNEL);
		if (!d->cpu[i]) { ret = -ENOMEM; goto free_pool; }
		if ((d->dma[i] & 31) || (u64)d->dma[i] + EG_BYTES > (1ULL << 32)) {
			ret = -ERANGE;
			goto free_pool;
		}
		d->address[i] = (u32)d->dma[i];
	}
	d->misc.minor = MISC_DYNAMIC_MINOR;
	d->misc.name = "endgame-dma";
	d->misc.fops = &eg_fops;
	d->misc.parent = d->dev;
	d->misc.mode = 0600;
	d->online = true;
	ret = misc_register(&d->misc);
	if (ret)
		goto free_pool;
	/* No devm allocations: detach must never implicitly release live DMA. */
	get_device(d->dev);
	platform_set_drvdata(pdev, d);
	dev_info(d->dev, "experimental polling DMA, 8 MiB retained until reboot\n");
	return 0;
free_pool:
	for (i = 0; i < EG_SLOTS; i++)
		if (d->cpu[i])
			dma_free_coherent(d->dev, EG_BYTES, d->cpu[i], d->dma[i]);
free_regs:
	iounmap(d->regs);
free_region:
	release_mem_region(res->start, resource_size(res));
free_state:
	kfree(d);
	return ret;
}
static void eg_detach(struct platform_device *pdev)
{
	struct eg_device *d = platform_get_drvdata(pdev);
	misc_deregister(&d->misc);
	mutex_lock(&d->lock);
	/* Detach is not evidence of bus quiescence. Retain ALL resources. */
	if (d->opened)
		eg_abort(&d->core);
	d->online = false;
	mutex_unlock(&d->lock);
	dev_warn(d->dev, "detached; DMA resources quarantined until reboot\n");
}
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 11, 0)
static int eg_remove(struct platform_device *pdev)
{ eg_detach(pdev); return 0; }
#else
static void eg_remove(struct platform_device *pdev)
{ eg_detach(pdev); }
#endif
static const struct of_device_id eg_match[] = {
	{ .compatible = "endgame,rf-recording-dma-1.0" }, { }
};
MODULE_DEVICE_TABLE(of, eg_match);
static struct platform_driver eg_driver = {
	.probe = eg_probe,
	.remove = eg_remove,
	.driver = {
		.name = "endgame-dma",
		.of_match_table = eg_match,
		.suppress_bind_attrs = true,
	},
};
static int __init eg_driver_init(void)
{ return platform_driver_register(&eg_driver); }
module_init(eg_driver_init);
/* Intentionally no module_exit: even an idle pool remains permanently mapped. */
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Experimental endgame RF DMA polling driver (reboot to unload)");
