"""Finite-support integer phase-only reference, not cycle-scheduled RTL."""
from collections import deque
import math
import numpy as np
from decoder.fixed_ntsc_comb import coefficients,convolution
from decoder.fixed_burst import ANGLES

def hilbert_coefficients(taps=17):
 if taps not in (17,33,65):raise ValueError('supported tap counts')
 # Offline coefficient generation: combine ideal Hilbert with existing bandpass.
 from scipy.signal import hilbert
 band=coefficients()[0]/131072;kernel=np.zeros(65536);center=len(kernel)//2;kernel[center-16:center+17]=band
 q=-hilbert(kernel).imag[center-taps//2:center+taps//2+1]
 q/= -np.sum(q*np.sin((np.arange(taps)-taps//2)*np.pi/2))
 q=np.rint(q*131072).astype(np.int64);assert np.array_equal(q,-q[::-1]);return q

def polar(real,imag):
 # Q12 inputs; eight guard fractional bits through vectoring.
 x=np.asarray(real,np.int64)*256;y=np.asarray(imag,np.int64)*256;zero=(x==0)&(y==0)
 neg=x<0;x=np.where(neg,-x,x);y=np.where(neg,-y,y);z=np.where(neg,-32768,0).astype(np.int64)
 for shift,angle in enumerate(ANGLES):
  positive=y>=0;xx=np.where(positive,x+(y>>shift),x-(y>>shift));y=np.where(positive,y-(x>>shift),y+(x>>shift));x=xx;z+=np.where(positive,angle,-angle)
 phase=np.where(zero,0,(z+32768)%65536-32768)
 mag=np.where(zero,0,(x*636751+(1<<27))>>28)
 return phase,mag

def fixed(x,good,taps=17):
 x=np.asarray(x,np.int64);good=np.asarray(good,bool)
 if x.ndim!=2 or x.shape!=good.shape or np.any(x<-(1<<23)) or np.any(x>=(1<<23)):raise ValueError('signed24 Q12 lines')
 safe=np.where(good,x,0);b,_=coefficients();k=hilbert_coefficients(taps)
 h=(convolution(safe,b)+65536)>>17;q=(convolution(safe,k)+65536)>>17
 phase,mag=polar(h,q);previous=np.pad(phase[:,:-1],((0,0),(1,0)))
 delta=np.abs((phase-previous-16384+32768)%65536-32768)
 total=convolution(delta,np.ones(9,np.int64));energy=convolution(mag,np.ones(9,np.int64))
 weight=np.clip(4096-(total+9)//18,0,4096);weight=np.where(energy>=9*2*4096,weight,0)
 c=(h*weight+2048)>>12
 # Full contiguous support incl previous analytic sample; zero outside line.
 left=5+max(16,taps//2);right=4+max(16,taps//2);n=x.shape[1]
 cs=np.pad(np.cumsum(good,axis=1),((0,0),(1,0)));ix=np.arange(n);lo=np.maximum(ix-left,0);hi=np.minimum(ix+right+1,n)
 valid=(ix>=left)&(ix+right<n)&((cs[:,hi]-cs[:,lo])==left+right+1)
 return dict(y=safe-c,c=c,valid=valid,weight=weight,phase=phase,magnitude=mag,h=h)

def scalar_polar(real,imag):
 if real==imag==0:return 0,0
 x=int(real)*256;y=int(imag)*256;z=0
 if x<0:x,y,z=-x,-y,-32768
 for i,a in enumerate(ANGLES):
  if y>=0:x,y,z=x+(y>>i),y-(x>>i),z+a
  else:x,y,z=x-(y>>i),y+(x>>i),z-a
 return (z+32768)%65536-32768,(x*636751+(1<<27))>>28

class Stream:
 """One scalar sample per push; gaps are represented by not calling push.
 Reset/new instance starts a line. Emits (pixel,Y,C,good) after finite lookahead.
 No hardware throughput or ready/valid claim. Flush via invalid zeros.
 """
 def __init__(self,taps=17):
  self.b=coefficients()[0].tolist();self.k=hilbert_coefficients(taps).tolist();self.radius=max(16,taps//2);self.delay=4+self.radius;self.n=-1
  self.raw=deque([(0,False)]*(2*self.radius+1),maxlen=2*self.radius+1);self.window=deque([(0,0,0,False)]*9,maxlen=9)
  self.center=deque([0]*(self.delay+1),maxlen=self.delay+1);self.previous=0;self.previous_good=False
 def push(self,sample,good):
  self.n+=1;safe=int(sample) if good else 0;self.raw.append((safe,bool(good)));self.center.append(safe);raw=list(self.raw)
  br=raw[self.radius-16:self.radius+17];qr=raw[self.radius-len(self.k)//2:self.radius+len(self.k)//2+1]
  h=(sum(v[0]*k for v,k in zip(br,self.b))+65536)>>17;q=(sum(v[0]*k for v,k in zip(qr,self.k))+65536)>>17;pg=all(v[1] for v in raw)
  phase,mag=scalar_polar(h,q);delta=abs((phase-self.previous-16384+32768)%65536-32768);dg=pg and self.previous_good;self.previous=phase;self.previous_good=pg;self.window.append((h,delta,mag,dg))
  w=max(0,min(4096,4096-(sum(v[1] for v in self.window)+9)//18))
  if sum(v[2] for v in self.window)<9*8192:w=0
  c=(list(self.window)[4][0]*w+2048)>>12;pixel=self.n-self.delay
  return pixel,self.center[0]-c,c,all(v[3] for v in self.window)
