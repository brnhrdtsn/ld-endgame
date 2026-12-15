// SPDX-License-Identifier: GPL-2.0
/* Static, opt-in binding for the RFP1 reverse replay loader. No DMA. */
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/of.h>
#include <linux/ioport.h>
#include <linux/uio_driver.h>

struct replay_uio {
	struct uio_info info;
	atomic_t opened;
};

static int replay_open(struct uio_info *info, struct inode *inode)
{
	struct replay_uio *r = info->priv;

	return atomic_cmpxchg(&r->opened, 0, 1) ? -EBUSY : 0;
}

static int replay_release(struct uio_info *info, struct inode *inode)
{
	struct replay_uio *r = info->priv;

	/* Closing does not reset or recover a partially uploaded epoch. */
	atomic_set(&r->opened, 0);
	return 0;
}

static int replay_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct resource *res;
	struct replay_uio *r;

	res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	if (!res || res->start != 0x20020000 || resource_size(res) != 128 ||
	    PAGE_SIZE != 4096 || platform_get_resource(pdev, IORESOURCE_MEM, 1))
		return -EINVAL;
	/* mmap exposes a page: reserve it all, not just the 128-byte CSR. */
	if (!devm_request_mem_region(dev, res->start, PAGE_SIZE, dev_name(dev)))
		return -EBUSY;
	r = devm_kzalloc(dev, sizeof(*r), GFP_KERNEL);
	if (!r)
		return -ENOMEM;
	atomic_set(&r->opened, 0);
	r->info.name = "endgame-rf-replay";
	r->info.version = "1";
	r->info.irq = UIO_IRQ_NONE;
	r->info.mem[0].name = "rfp1-csr";
	r->info.mem[0].addr = res->start;
	r->info.mem[0].size = PAGE_SIZE;
	r->info.mem[0].memtype = UIO_MEM_PHYS;
	r->info.open = replay_open;
	r->info.release = replay_release;
	r->info.priv = r;
	/* No probe-time register access: bridge readiness is a boot precondition. */
	return devm_uio_register_device(dev, &r->info);
}

static const struct of_device_id replay_match[] = {
	{ .compatible = "endgame,rf-replay-1.0" },
	{ }
};
MODULE_DEVICE_TABLE(of, replay_match);

static struct platform_driver replay_driver = {
	.probe = replay_probe,
	.driver = {
		.name = "endgame-rf-replay",
		.of_match_table = replay_match,
	},
};
module_platform_driver(replay_driver);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Endgame RFP1 bounded RF replay UIO binding");
