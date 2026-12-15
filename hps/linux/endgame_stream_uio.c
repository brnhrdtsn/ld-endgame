// SPDX-License-Identifier: GPL-2.0
/* Static, opt-in binding for the RFS1 continuous stream loader. No DMA. */
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/ioport.h>
#include <linux/uio_driver.h>

struct stream_uio {
	struct uio_info info;
	atomic_t opened;
};

static int rfs_open(struct uio_info *info, struct inode *inode)
{
	struct stream_uio *r = info->priv;

	return atomic_cmpxchg(&r->opened, 0, 1) ? -EBUSY : 0;
}

static int stream_release(struct uio_info *info, struct inode *inode)
{
	struct stream_uio *r = info->priv;

	/* Closing does not reset or recover a partially uploaded epoch. */
	atomic_set(&r->opened, 0);
	return 0;
}

static int stream_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct resource *res, *payload;
	struct stream_uio *r;

	res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	if (!res || res->start != 0x20020000 || resource_size(res) != 64 ||
	    PAGE_SIZE != 4096)
		return -EINVAL;
	payload = platform_get_resource(pdev, IORESOURCE_MEM, 1);
	if (!payload || payload->start != 0x40040000 || resource_size(payload) != PAGE_SIZE ||
	    platform_get_resource(pdev, IORESOURCE_MEM, 2))
		return -EINVAL;
	if (!devm_request_mem_region(dev, payload->start, PAGE_SIZE, dev_name(dev)))
		return -EBUSY;
	/* mmap exposes a page: reserve it all, not just the 64-byte CSR. */
	if (!devm_request_mem_region(dev, res->start, PAGE_SIZE, dev_name(dev)))
		return -EBUSY;
	r = devm_kzalloc(dev, sizeof(*r), GFP_KERNEL);
	if (!r)
		return -ENOMEM;
	atomic_set(&r->opened, 0);
	r->info.name = "endgame-rf-stream";
	r->info.version = "1";
	r->info.irq = UIO_IRQ_NONE;
	r->info.mem[0].name = "rfs1-csr";
	r->info.mem[0].addr = res->start;
	r->info.mem[0].size = PAGE_SIZE;
	r->info.mem[0].memtype = UIO_MEM_PHYS;
	r->info.mem[1].name = "rfs1-payload";
	r->info.mem[1].addr = payload->start;
	r->info.mem[1].size = PAGE_SIZE;
	r->info.mem[1].memtype = UIO_MEM_PHYS;
	r->info.open = rfs_open;
	r->info.release = stream_release;
	r->info.priv = r;
	/* No probe-time register access: bridge readiness is a boot precondition. */
	return devm_uio_register_device(dev, &r->info);
}

static const struct of_device_id stream_match[] = {
	{ .compatible = "endgame,rf-stream-1.0" },
	{ }
};
MODULE_DEVICE_TABLE(of, stream_match);

static struct platform_driver stream_driver = {
	.probe = stream_probe,
	.driver = {
		.name = "endgame-rf-stream",
		.of_match_table = stream_match,
	},
};
module_platform_driver(stream_driver);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Endgame RFS1 bounded RF stream UIO binding");
