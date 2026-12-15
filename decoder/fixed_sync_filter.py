"""Exact isolated sync FIR vectors, including stream breaks and real excerpts."""
from pathlib import Path
import hashlib,json
import numpy as np
R=Path(__file__).resolve().parents[1];D=R/'tmp/sync-filter-rtl'
def main():
 D.mkdir(exist_ok=True);m=json.loads((R/'docs/sync-filter-study.json').read_text())['manifest'];q=np.array(m['coefficients_q18'],np.int64)
 assert len(q)==65 and np.array_equal(q,q[::-1]) and q.sum()==262144
 coeff=''.join(f'{int(c)&0x3ffff:018b}\n' for c in q)
 assert (R/'rtl/sync_lowpass.bin').read_text()==coeff, 'Coefficient asset differs from qualified study'
 (D/'sync_lowpass.bin').write_text(coeff)
 rows=[];history=[];support=[];count=0;previous=None
 def emit(x,g,index,reset=False,idle=0):
  nonlocal history,support,count,previous
  if reset:history=[];support=[];count=0;previous=None
  effective=bool(g) and (previous is None or (previous!=2**64-1 and index==previous+1));previous=index
  history=[int(x) if effective else 0]+history[:64];support=[effective]+support[:64]
  window=history+[0]*(65-len(history));value=(sum(int(a)*int(b) for a,b in zip(q,window))+131072)//262144
  present=count>=32 and index>=32;count+=1;good=len(support)==65 and all(support)
  assert -8388608<=value<=8388607
  rows.append(f'{int(reset)} {idle} {int(g)} {x} {index:016x} {int(present)} {int(good)} {value} {max(0,index-32):016x}\n')
 rng=np.random.default_rng(20261028)
 # Reset amid in-flight work, full scale, random idle bubbles, gaps, duplicate,
 # backwards index, index wrap, invalid streaks and high counter carry.
 for epoch in range(6):
  idx=[2**32-100,1000,2**64-500,10000,100000,1000000][epoch]
  for k in range(3000):
   if k in (500,900):idx=(idx+17)&(2**64-1)
   if k==1200:idx-=1
   if k==1500:idx-=100
   x=int(rng.integers(-8388608,8388608))
   if k<300:x=[-8388608,8388607,0][(k//100)%3]
   emit(x,not(700<=k<712 or k==1800),idx,reset=k==0 or k in (1011,2013),idle=int(rng.integers(0,4)) if epoch%2 else 0)
   idx=(idx+1)&(2**64-1)
 cases=[]
 for c in m['cases']:
  packed=np.loadtxt(Path(c['output'])/'deemp.hex',dtype=np.int64,converters={0:lambda x:int(x,16)})
  center={'split-170465528':171018283,'split-179141170':179659646}.get(c['name'],c['base']+len(packed)//2)
  lo=max(0,center-c['base']-4096);segment=packed[lo:lo+8192]
  for k,p in enumerate(segment):
   x=int(p)&0xffffff;x=x-0x1000000 if x&0x800000 else x
   emit(x,bool(p>>24),c['base']+lo+k,reset=k==0)
  cases.append(dict(name=c['name'],start=c['base']+lo,samples=len(segment),source_sha256=hashlib.sha256((Path(c['output'])/'deemp.hex').read_bytes()).hexdigest()))
 (D/'vectors.txt').write_text(''.join(rows));report=dict(transactions=len(rows),cases=cases,coefficient_sha256=hashlib.sha256(coeff.encode()).hexdigest(),vectors_sha256=hashlib.sha256((D/'vectors.txt').read_bytes()).hexdigest())
 (D/'vectors.json').write_text(json.dumps(report,indent=2)+'\n');print(report['transactions'])
if __name__=='__main__':main()
