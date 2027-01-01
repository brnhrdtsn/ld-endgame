// SPDX-License-Identifier: GPL-2.0-only
/* Continuous RF capture DMA. Kernel-owned cached DMA ring, copied completed
 * blocks, no mmap or user DMA. Unloadable only when hardware is verified idle;
 * any failed/abandoned session permanently pins the module until reboot. */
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
#include <linux/wait.h>
#include <linux/poll.h>
#include <linux/slab.h>
#include <linux/interrupt.h>
#include <linux/version.h>
#include "rf_capture_ring.h"
#include "rf_capture_uapi.h"

struct rc_device {
 struct device *dev;
 struct resource *region;
 void __iomem *regs;
 void *cpu;
 dma_addr_t dma;
 struct rc_ring core;
 struct mutex lock;
 struct mutex read_lock;
 wait_queue_head_t waitq;
 int irq;
 bool irq_disabled;
 struct miscdevice misc;
 bool opened, online, pinned;
};

static rc_u32 rc_read_reg(void *ctx,unsigned offset)
{ struct rc_device *d=ctx;return readl(d->regs+offset); }
static void rc_write_reg(void *ctx,unsigned offset,rc_u32 value)
{ struct rc_device *d=ctx;writel(value,d->regs+offset);readl(d->regs+64); }
static void rc_pin_forever(struct rc_device *d)
{
 if(!d->pinned) {
  __module_get(THIS_MODULE);
  d->pinned=true;
 }
}
static bool rc_is_hw_idle(struct rc_device *d)
{
 unsigned int n;
 u32 status;
 if(d->core.started || d->core.failed) return false;
 for(n=0;n<RC_SLOTS;++n)
  if(d->core.slots[n].state!=RC_FREE) return false;
 if(!rc_identity(&d->core)) return false;
 status=rc_read_reg(d,24);
 return (status&47u)==0u && (status&64u)!=0u;
}
static void rc_cpu_sync(void *ctx,unsigned slot)
{
 struct rc_device *d=ctx;
 dma_sync_single_range_for_cpu(d->dev,d->dma,slot*RC_BYTES,RC_BYTES,DMA_FROM_DEVICE);
}
static void rc_device_sync(void *ctx,unsigned slot)
{
 struct rc_device *d=ctx;
 dma_sync_single_range_for_device(d->dev,d->dma,slot*RC_BYTES,RC_BYTES,DMA_FROM_DEVICE);
}
static irqreturn_t rc_interrupt(int irq,void *data)
{
 struct rc_device *d=data;
 bool wake=false;
 mutex_lock(&d->lock);
 if(d->online && d->core.started && !d->core.failed) {
  rc_u32 before=d->core.completed;
  int ended_before=d->core.ended;
  rc_service(&d->core);
  if(d->core.completed!=before || d->core.ended!=ended_before || d->core.failed)
   wake=true;
 }
 if(d->core.failed) {
  rc_pin_forever(d);
  if(!d->irq_disabled) {
   disable_irq_nosync(d->irq);d->irq_disabled=true;wake=true;
  }
 }
 mutex_unlock(&d->lock);
 if(wake)wake_up_interruptible(&d->waitq);
 return IRQ_HANDLED;
}
static int rc_open_file(struct inode *inode,struct file *file)
{
 struct rc_device *d=container_of(file->private_data,struct rc_device,misc);
 int ret=0;
 mutex_lock(&d->lock);
 if(!d->online || d->opened)ret=-EBUSY;
 else if(d->core.failed)ret=-EIO;
 else {d->opened=true;file->private_data=d;}
 mutex_unlock(&d->lock);return ret?ret:nonseekable_open(inode,file);
}
static int rc_close_file(struct inode *inode,struct file *file)
{
 struct rc_device *d=file->private_data;
 mutex_lock(&d->lock);
 if(d->online && d->core.started) {
  if(!d->core.ended || d->core.consumed!=d->core.completed) {
   rc_fail(&d->core);
   rc_pin_forever(d);
  } else d->core.started=0; /* rc_service already acknowledged SESSION_DONE. */
 }
 if(d->core.failed)rc_pin_forever(d);
 d->opened=false;
 mutex_unlock(&d->lock);
 wake_up_interruptible(&d->waitq);
 return 0;
}
static u64 rc_pair(struct rc_device *d,unsigned offset)
{ return (u64)rc_read_reg(d,offset+4)<<32|rc_read_reg(d,offset); }
static long rc_ioctl_file(struct file *file,unsigned cmd,unsigned long arg)
{
 struct rc_device *d=file->private_data;
 struct rf_capture_start start;
 struct rf_capture_status s={0};
 void __user *user=(void __user *)arg;
 int ret=0;
 if(cmd==RF_CAPTURE_START && copy_from_user(&start,user,sizeof(start)))return -EFAULT;
 mutex_lock(&d->lock);
 if(!d->online){ret=-ENODEV;goto done;}
 switch(cmd) {
 case RF_CAPTURE_START:
  ret=rc_start(&d->core,(u32)d->dma,start.session);
  if(!ret)ret=rc_service(&d->core);
  break;
 case RF_CAPTURE_STOP:
  ret=rc_stop(&d->core);
  wake_up_interruptible(&d->waitq);
  break;
 case RF_CAPTURE_STATUS:
  /* Atomic snapshot in the source/controller clock. The future CSR bridge
   * must fence this write before returning any of the latched words. */
  rc_write_reg(d,72,1);
  s.flags=rc_read_reg(d,76);s.session=rc_pair(d,80);s.origin=rc_pair(d,88);
  s.seen=rc_pair(d,96);s.dropped=rc_pair(d,104);
  s.snapshot_sequence=rc_read_reg(d,120);
  s.submitted=d->core.submitted;s.completed=d->core.completed;
  s.consumed=d->core.consumed;s.failed=d->core.failed;
  if(copy_to_user(user,&s,sizeof(s)))ret=-EFAULT;
  break;
 default:ret=-ENOTTY;
 }
done:
 if(d->core.failed)rc_pin_forever(d);
 mutex_unlock(&d->lock);return ret;
}
static bool rc_readable(struct rc_device *d)
{
 bool ready;
 mutex_lock(&d->lock);
 if(!d->online || d->core.failed || d->core.ended || !d->core.started)
  ready=true;
 else {
  rc_service(&d->core);
  if(d->core.failed)rc_pin_forever(d);
  ready=d->core.failed || d->core.ended || d->core.consumed!=d->core.completed;
 }
 mutex_unlock(&d->lock);
 return ready;
}
static __poll_t rc_poll_file(struct file *file,poll_table *wait)
{
 struct rc_device *d=file->private_data;
 __poll_t mask=0;
 poll_wait(file,&d->waitq,wait);
 mutex_lock(&d->lock);
 if(!d->online || d->core.failed)mask=EPOLLERR|EPOLLHUP|EPOLLIN;
 else if(d->core.started) {
  rc_service(&d->core);
  if(d->core.failed){rc_pin_forever(d);mask=EPOLLERR|EPOLLHUP|EPOLLIN;}
  else if(d->core.consumed!=d->core.completed || d->core.ended)mask=EPOLLIN|EPOLLRDNORM;
 }
 mutex_unlock(&d->lock);
 return mask;
}
static ssize_t rc_read_file(struct file *file,char __user *out,size_t size,loff_t *pos)
{
 struct rc_device *d=file->private_data;
 unsigned slot;
 rc_u32 bytes,tag;
 ssize_t ret;
 if(size!=RC_BYTES)return -EINVAL;
 if(mutex_lock_interruptible(&d->read_lock))return -ERESTARTSYS;
 for(;;) {
  mutex_lock(&d->lock);
  if(!d->online){mutex_unlock(&d->lock);ret=-ENODEV;break;}
  ret=rc_peek(&d->core,&slot,&bytes,&tag);
  if(d->core.failed)rc_pin_forever(d);
  mutex_unlock(&d->lock);
  if(ret==-EAGAIN) {
   if(file->f_flags&O_NONBLOCK)break;
   if(wait_event_interruptible(d->waitq,rc_readable(d))){ret=-ERESTARTSYS;break;}
   continue;
  }
  if(ret<=0)break;
  /* Copy outside d->lock so rc_interrupt can keep servicing/submitting DMA slots. */
  if(bytes && copy_to_user(out,(u8 *)d->cpu+slot*RC_BYTES,bytes)) {
   mutex_lock(&d->lock);
   if(d->online)rc_fail(&d->core);else d->core.failed=1;
   rc_pin_forever(d);
   mutex_unlock(&d->lock);
   wake_up_interruptible(&d->waitq);
   ret=-EFAULT;break;
  }
  mutex_lock(&d->lock);
  if(!d->online){d->core.failed=1;rc_pin_forever(d);mutex_unlock(&d->lock);ret=-ENODEV;break;}
  ret=rc_commit(&d->core,tag);
  if(ret==0 && !d->core.ended && !d->core.failed)rc_service(&d->core);
  if(d->core.failed)rc_pin_forever(d);
  mutex_unlock(&d->lock);
  if(ret<0)break;
  if(bytes){ret=bytes;break;}
  /* A zero-byte completed final descriptor is ownership, not an early EOF. */
 }
 mutex_unlock(&d->read_lock);return ret;
}
static const struct file_operations rc_fops={
 .owner=THIS_MODULE,.open=rc_open_file,.release=rc_close_file,
 .unlocked_ioctl=rc_ioctl_file,
#ifdef CONFIG_COMPAT
 .compat_ioctl=compat_ptr_ioctl,
#endif
 .read=rc_read_file,.poll=rc_poll_file,
};
static int rc_probe(struct platform_device *pdev)
{
 struct rc_device *d;
 struct resource *res=platform_get_resource(pdev,IORESOURCE_MEM,0);
 int ret;
 if(!res || resource_size(res)!=128)return -EINVAL;
 d=kzalloc(sizeof(*d),GFP_KERNEL);if(!d)return -ENOMEM;
 d->dev=&pdev->dev;mutex_init(&d->lock);mutex_init(&d->read_lock);init_waitqueue_head(&d->waitq);
 d->irq=platform_get_irq(pdev,0);if(d->irq<0){ret=d->irq;goto free_state;}
 d->region=request_mem_region(res->start,resource_size(res),"endgame-rf-capture");
 if(!d->region){ret=-EBUSY;goto free_state;}
 d->regs=ioremap(res->start,128);if(!d->regs){ret=-ENOMEM;goto free_region;}
 d->core.ctx=d;d->core.rd=rc_read_reg;d->core.wr=rc_write_reg;
 d->core.sync_cpu=rc_cpu_sync;d->core.sync_device=rc_device_sync;
 if(!rc_identity(&d->core)){ret=-ENODEV;goto free_regs;}
 if((rc_read_reg(d,24)&47u) || !(rc_read_reg(d,24)&64u)){ret=-EBUSY;goto free_regs;}
 ret=dma_set_mask_and_coherent(d->dev,DMA_BIT_MASK(32));if(ret)goto free_regs;
 if(dma_get_cache_alignment()>RC_BYTES || RC_BYTES%dma_get_cache_alignment()) {
  ret=-EINVAL;goto free_regs;
 }
 d->cpu=dma_alloc_noncoherent(d->dev,RC_RING_BYTES,&d->dma,DMA_FROM_DEVICE,GFP_KERNEL);
 if(!d->cpu){ret=-ENOMEM;goto free_regs;}
 if((d->dma&4095) || (u64)d->dma+RC_RING_BYTES>0x100000000ULL) {
  ret=-ERANGE;goto free_pool;
 }
 d->misc.minor=MISC_DYNAMIC_MINOR;d->misc.name="endgame-rf-capture";
 d->misc.fops=&rc_fops;d->misc.parent=d->dev;d->misc.mode=0600;d->online=true;
 ret=request_threaded_irq(d->irq,NULL,rc_interrupt,IRQF_ONESHOT,"endgame-rf-capture",d);
 if(ret)goto free_pool;
 ret=misc_register(&d->misc);if(ret){free_irq(d->irq,d);goto free_pool;}
 get_device(d->dev);platform_set_drvdata(pdev,d);
 dev_info(d->dev,"experimental RF capture DMA ring=%pad bytes=%u\n",
          &d->dma,RC_RING_BYTES);
 return 0;
free_pool:
 dma_free_noncoherent(d->dev,RC_RING_BYTES,d->cpu,d->dma,DMA_FROM_DEVICE);
free_regs:
 iounmap(d->regs);
free_region:
 release_mem_region(res->start,resource_size(res));
free_state:
 kfree(d);return ret;
}
static void rc_detach(struct platform_device *pdev)
{
 struct rc_device *d=platform_get_drvdata(pdev);
 struct device *dev=d->dev;
 bool clean;
 misc_deregister(&d->misc);
 mutex_lock(&d->lock);
 if(d->core.started){rc_fail(&d->core);rc_pin_forever(d);}
 clean=!d->opened && !d->pinned && rc_is_hw_idle(d);
 d->online=false;
 mutex_unlock(&d->lock);
 wake_up_interruptible(&d->waitq);
 free_irq(d->irq,d);
 if(clean) {
  dma_free_noncoherent(dev,RC_RING_BYTES,d->cpu,d->dma,DMA_FROM_DEVICE);
  iounmap(d->regs);
  release_mem_region(d->region->start,resource_size(d->region));
  put_device(dev);
  kfree(d);
  dev_info(dev,"RF capture DMA quiesced and detached cleanly\n");
 } else {
  dev_warn(dev,"RF capture detached; DMA mappings retained until reboot\n");
 }
}
#if LINUX_VERSION_CODE < KERNEL_VERSION(6,11,0)
static int rc_remove(struct platform_device *pdev){rc_detach(pdev);return 0;}
#else
static void rc_remove(struct platform_device *pdev){rc_detach(pdev);}
#endif
static const struct of_device_id rc_match[]={
 {.compatible="endgame,rf-capture-dma-1.0"},{ }
};
MODULE_DEVICE_TABLE(of,rc_match);
static struct platform_driver rc_driver={.probe=rc_probe,.remove=rc_remove,
 .driver={.name="endgame-rf-capture",.of_match_table=rc_match,.suppress_bind_attrs=true}};
static int __init rc_init(void){return platform_driver_register(&rc_driver);}
static void __exit rc_exit(void){platform_driver_unregister(&rc_driver);}
module_init(rc_init);
module_exit(rc_exit);
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Indexed RF capture DMA (quiesce-verified unload)");
