// SPDX-License-Identifier: GPL-2.0-only
/* Polling, copied blocks only. Unloadable only when no FD is open and hardware
 * confirms DMA quiescence; any quiesce failure permanently pins the module. */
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
#include <linux/delay.h>
#include <linux/version.h>
#include "analog_dma_core.h"
#include "analog_dma_uapi.h"
/* Opt-in until actual cached-ring replay is qualified. Never changes at runtime. */
static bool cached_ring;
module_param(cached_ring, bool, 0444);
MODULE_PARM_DESC(cached_ring, "Use explicit-sync cacheable DMA storage (experimental)");
struct an_device {
 struct device *dev;void __iomem *regs;struct resource *region;
 struct miscdevice misc;struct mutex lock;struct an_core core;
 void *cpu;u8 *scratch;dma_addr_t dma;bool opened,online,pinned;
};
static u32 an_rd(void *ctx,unsigned w){struct an_device *d=ctx;return readl(d->regs+4*w);}
static void an_wr(void *ctx,unsigned w,u32 v){struct an_device *d=ctx;writel(v,d->regs+4*w);readl(d->regs+4);}
static void an_pin_forever(struct an_device *d){
 if(!d->pinned){__module_get(THIS_MODULE);d->pinned=true;}
}
static int an_wait_quiesced(struct an_device *d,unsigned int timeout_ms){
 unsigned int i;
 u32 status,front;
 an_stop(&d->core);
 for(i=0;i<=timeout_ms;++i){
  status=an_read(&d->core,1);
  front=an_read(&d->core,12);
  if((status&4u) && !(status&256u) && !(front&2u))
   return 0;
  if(i<timeout_ms)
   usleep_range(1000,2000);
 }
 return -EBUSY;
}
static int an_open_file(struct inode *inode,struct file *file){
 struct an_device *d=container_of(file->private_data,struct an_device,misc);int ret=0;
 mutex_lock(&d->lock);
 if(!d->online || d->opened)ret=-EBUSY;
 else {d->opened=true;file->private_data=d;}
 mutex_unlock(&d->lock);return ret?ret:nonseekable_open(inode,file);
}
static int an_close_file(struct inode *inode,struct file *file){
 struct an_device *d=file->private_data;mutex_lock(&d->lock);
 if(d->online && an_wait_quiesced(d,500)){
  an_pin_forever(d);
  dev_err(d->dev,"analog DMA failed to quiesce on close; module pinned until reboot\n");
 }
 d->opened=false;mutex_unlock(&d->lock);return 0;
}
static long an_ioctl_file(struct file *file,unsigned cmd,unsigned long arg){
 struct an_device *d=file->private_data;struct analog_dma_start start;
 struct analog_dma_status status={0};void __user *user=(void __user *)arg;int ret=0;
 if((cmd==ANALOG_DMA_START || cmd==ANALOG_DMA_START_TIMED || cmd==AUDIO_DMA_START_EFM) && copy_from_user(&start,user,sizeof(start)))return -EFAULT;
 mutex_lock(&d->lock);
 if(!d->online){ret=-ENODEV;goto out;}
 switch(cmd){
 case ANALOG_DMA_START:ret=an_start(&d->core,(u32)d->dma,start.session,start.epoch,start.rf_origin);break;
 case ANALOG_DMA_START_TIMED:ret=an_start_format(&d->core,(u32)d->dma,start.session,start.epoch,start.rf_origin,0x31485341);break;
 case AUDIO_DMA_START_EFM:ret=an_start_format(&d->core,(u32)d->dma,start.session,start.epoch,start.rf_origin,0x31485345);break;
 case ANALOG_DMA_FORMAT:{u32 format=an_format(&d->core);if(!format){ret=-ENODEV;break;}if(copy_to_user(user,&format,sizeof(format)))ret=-EFAULT;break;}
 case ANALOG_DMA_READY:ret=an_ready(&d->core);break;
 case ANALOG_DMA_STOP:an_stop(&d->core);break;
 case ANALOG_DMA_STATUS:
 status.status=an_rd(d,1);status.frontend=an_rd(d,12);status.source=an_rd(d,14);
 status.produced=an_rd(d,5);status.consumed=d->core.consumed;status.session=an_session(&d->core);
 if(copy_to_user(user,&status,sizeof(status)))ret=-EFAULT;
 break;
 default:ret=-ENOTTY;
 }
 out:mutex_unlock(&d->lock);return ret;
}
static ssize_t an_read_file(struct file *file,char __user *out,size_t size,loff_t *pos){
 struct an_device *d=file->private_data;struct an_core *c=&d->core;u8 *p;int ret,last;
 if(size!=AN_BYTES)return -EINVAL;
 mutex_lock(&d->lock);
 if(!d->online){ret=-ENODEV;goto done;}
 ret=an_available(c);if(ret!=1)goto done;
 dma_rmb();p=(u8 *)d->cpu+(c->consumed%AN_SLOTS)*AN_BYTES;
 if (cached_ring)
  dma_sync_single_range_for_cpu(d->dev,d->dma,(c->consumed%AN_SLOTS)*AN_BYTES,AN_BYTES,DMA_FROM_DEVICE);
 /* Coherent ARM64 DMA storage is uncached. Parse a bounded cached snapshot
  * rather than issuing thousands of individual uncached byte loads for ASH1.
  * The FPGA cannot reuse this slot until an_commit returns ownership. */
 memcpy(d->scratch,p,AN_BYTES);
 /* No further CPU access to this slot, including header/copy failures.
  * Return cache ownership before publishing its release counter. */
 if (cached_ring)
  dma_sync_single_range_for_device(d->dev,d->dma,(c->consumed%AN_SLOTS)*AN_BYTES,AN_BYTES,DMA_FROM_DEVICE);
 last=an_header(c,d->scratch);if(last<0){ret=last;goto done;}
 if(copy_to_user(out,d->scratch,AN_BYTES)){ret=-EFAULT;goto done;}
 /* Complete CPU reads before returning ownership to the FPGA. */
 mb();ret=an_commit(c,last);if(!ret)ret=AN_BYTES;
 done:mutex_unlock(&d->lock);return ret;
}
static const struct file_operations an_fops={
 .owner=THIS_MODULE,.open=an_open_file,.release=an_close_file,
 .unlocked_ioctl=an_ioctl_file,
#ifdef CONFIG_COMPAT
 .compat_ioctl=compat_ptr_ioctl,
#endif
 .read=an_read_file,
};
static int an_probe(struct platform_device *pdev)
{
	struct an_device *d;
	struct resource *res;
	int ret;

	res = platform_get_resource(pdev, IORESOURCE_MEM, 0);
	if (!res || resource_size(res) < 0x58)
		return -EINVAL;
	d = kzalloc(sizeof(*d), GFP_KERNEL);
	if (!d)
		return -ENOMEM;
	d->scratch = kmalloc(AN_BYTES, GFP_KERNEL);
	if (!d->scratch) { ret = -ENOMEM; goto free_state; }
	d->dev = &pdev->dev;
	mutex_init(&d->lock);
	d->region = request_mem_region(res->start, resource_size(res), "endgame-analog-dma");
	if (!d->region) { ret = -EBUSY; goto free_state; }
	d->regs = ioremap(res->start, resource_size(res));
	if (!d->regs) { ret = -ENOMEM; goto free_region; }
 d->core.ctx=d;d->core.rd=an_rd;d->core.wr=an_wr;
 if(!an_identity(&d->core)){ret=-ENODEV;goto free_regs;}
 if(!(an_read(&d->core,1)&4) || (an_read(&d->core,1)&256) || (an_read(&d->core,12)&2)){ret=-EBUSY;goto free_regs;}
 ret=dma_set_mask_and_coherent(d->dev,DMA_BIT_MASK(32));if(ret)goto free_regs;
 if (cached_ring && (dma_get_cache_alignment()>AN_BYTES || AN_BYTES%dma_get_cache_alignment())){ret=-EINVAL;goto free_regs;}
 d->cpu=cached_ring ? dma_alloc_noncoherent(d->dev,AN_RING,&d->dma,DMA_FROM_DEVICE,GFP_KERNEL)
                    : dma_alloc_coherent(d->dev,AN_RING,&d->dma,GFP_KERNEL);
 if(!d->cpu){ret=-ENOMEM;goto free_regs;}
 if((d->dma&(AN_BYTES-1)) || (u64)d->dma>0xfff00000ULL){ret=-ERANGE;goto free_pool;}
 if (cached_ring)dma_sync_single_for_device(d->dev,d->dma,AN_RING,DMA_FROM_DEVICE);
	d->misc.minor = MISC_DYNAMIC_MINOR;
	d->misc.name = "endgame-analog-dma";
	d->misc.fops = &an_fops;
	d->misc.parent = d->dev;
	d->misc.mode = 0600;
	d->online = true;
	ret = misc_register(&d->misc);
	if (ret)
		goto free_pool;
	/* No devm allocations: detach must never implicitly release live DMA. */
	get_device(d->dev);
	platform_set_drvdata(pdev, d);
	dev_info(d->dev, "experimental polling DMA, ring=%pad bytes=%u cached=%u\n", &d->dma, AN_RING, cached_ring);
	return 0;
free_pool:
 if(cached_ring)dma_free_noncoherent(d->dev,AN_RING,d->cpu,d->dma,DMA_FROM_DEVICE);
 else dma_free_coherent(d->dev,AN_RING,d->cpu,d->dma);
free_regs:
	iounmap(d->regs);
free_region:
	release_mem_region(res->start, resource_size(res));
free_state:
	kfree(d->scratch);
	kfree(d);
	return ret;
}
static void an_detach(struct platform_device *pdev)
{
	struct an_device *d = platform_get_drvdata(pdev);
	struct device *dev = d->dev;
	bool clean;

	misc_deregister(&d->misc);
	mutex_lock(&d->lock);
	clean = !d->opened && !d->pinned && an_identity(&d->core) &&
		(an_wait_quiesced(d, 500) == 0);
	d->online = false;
	mutex_unlock(&d->lock);
	if (clean) {
		if (cached_ring)
			dma_free_noncoherent(dev, AN_RING, d->cpu, d->dma, DMA_FROM_DEVICE);
		else
			dma_free_coherent(dev, AN_RING, d->cpu, d->dma);
		iounmap(d->regs);
		release_mem_region(d->region->start, resource_size(d->region));
		put_device(dev);
		kfree(d->scratch);
		kfree(d);
		dev_info(dev, "analog DMA quiesced and detached cleanly\n");
	} else {
		dev_warn(dev, "detached; DMA resources quarantined until reboot\n");
	}
}
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 11, 0)
static int an_remove(struct platform_device *pdev)
{ an_detach(pdev); return 0; }
#else
static void an_remove(struct platform_device *pdev)
{ an_detach(pdev); }
#endif
static const struct of_device_id an_match[] = {
	{ .compatible = "endgame,analog-rf-dma-1.0" },
	{ .compatible = "endgame,analog-timed-dma-1.0" }, { }
};
MODULE_DEVICE_TABLE(of, an_match);
static struct platform_driver an_driver = {
	.probe = an_probe,
	.remove = an_remove,
	.driver = {
		.name = "endgame-analog-dma",
		.of_match_table = an_match,
		.suppress_bind_attrs = true,
	},
};
static int __init an_driver_init(void)
{ return platform_driver_register(&an_driver); }
static void __exit an_driver_exit(void)
{ platform_driver_unregister(&an_driver); }
module_init(an_driver_init);
module_exit(an_driver_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Endgame analog DMA polling driver (quiesce-verified unload)");
