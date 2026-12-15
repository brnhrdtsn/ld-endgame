"""Exact-stage reconstruction plus fixed-coordinate diagnostic ablations."""
from pathlib import Path
import json,hashlib
import numpy as np
from scipy.signal import firwin
from decoder.fixed_burst import measure,wrap
R=Path(__file__).resolve().parents[1];ROOT=R/'tmp/weak-burst-stages';FS=40e6;FSC=315e6/88

def signed(x,b):return x-(1<<b) if x&(1<<(b-1)) else x

def coeffs(path):return np.array([signed(int(x,2),18) for x in path.read_text().splitlines()],dtype=np.int64)

def tbc_coeffs(path):
 words=[int(x,2) for x in path.read_text().splitlines()];return np.array([[signed((words[p*3+g]>>(18*k))&0x3ffff,18) for g in range(3) for k in range(32)] for p in range(256)],dtype=np.int64)

def fir(x,q):return np.clip((np.convolve(x,q,'same')+65536)>>17,-8388608,8388607)

def deemp(x,initial_y,initial_x):
 y=np.empty(len(x),np.int64);last=int(initial_y);prev=int(initial_x)
 for i,v in enumerate(x):
  last=max(-8388608,min(8388607,(52086*int(v)-42226*prev+121212*last+65536)>>17));y[i]=last;prev=int(v)
 return y

def metrics(v):
 m=measure(v);ac=float(np.sum((v-v.mean())**2));m['amplitude_ire']=float(np.sqrt(m['power'])/(10*4096));m['sine_fraction']=m['power']/(10*ac) if ac else 0;return m

report=[]
for name,target in [('low',173063510),('926',173889604),('353',173665321),('899',173089797),('926early',172951257),('971',172928214)]:
 d=ROOT/name;stages={k:[] for k in 'IPDRLE'}
 for line in (d/'stages.txt').read_text().splitlines():
  key,*vals=line.split();stages[key].append(list(map(int,vals)))
 stages={k:np.array(sorted(v),dtype=np.int64) for k,v in stages.items()}
 start=int(stages['R'][0,0]);end=int(stages['R'][-1,0]);idx=np.arange(start,end+1)
 for key in stages:assert np.array_equal(stages[key][:,0],idx),key
 assert np.array_equal(stages['I'][:,1]**2+stages['I'][:,2]**2,stages['I'][:,3])
 delta=stages['P'][1:,4];level=((delta-3397386)*843294+524288)>>20
 assert np.array_equal(((level+(1<<23))%(1<<24))-(1<<23),stages['D'][:-1,1])
 assert np.array_equal((stages['P'][:-1,2]!=0)&(stages['P'][1:,2]!=0)&(delta>0),stages['D'][:-1,2].astype(bool))
 raw=stages['D'][:,1];repaired=stages['R'][:,1];lp=stages['L'][:,1];em=stages['E'][:,1]
 assert np.all(stages['R'][:,2]) and np.all(stages['L'][:,2]) and np.all(stages['E'][:,2])
 q=coeffs(d/'fm_lowpass.bin');table=tbc_coeffs(d/'coefficients.bin');model_lp=fir(repaired,q);assert np.array_equal(model_lp[64:-64],lp[64:-64])
 model_em=deemp(lp[1:],em[0],lp[0]);assert np.array_equal(model_em,em[1:])
 yc=np.loadtxt(d/'yc1.txt',dtype=np.int64);windows=[]
 for line in np.unique(yc[:,0]):
  v=yc[yc[:,0]==line];v=v[np.argsort(v[:,1])]
  if len(v)==50 and v[0,5]-47>=start+128 and v[-1,5]+48<=end-128:
   positions=v[:,5]-start;phases=v[:,6];indices=positions[:,None]+np.arange(-47,49)
   actual=v[:,2]+v[:,3];calc=(np.sum(em[indices]*table[phases],axis=1)+65536)>>17;assert np.array_equal(actual,calc),(name,int(line),np.max(abs(actual-calc)))
   windows.append((int(line),v,indices,phases))
 # Counterfactual remove only repair substitution; validity is deliberately ignored here.
 raw_lp=fir(raw,q);raw_em=np.r_[em[0],deemp(raw_lp[1:],em[0],raw_lp[0])]
 omega=2*np.pi*FSC/FS;h=(52086-42226*np.exp(-1j*omega))/(131072-121212*np.exp(-1j*omega));hlp=np.sum(q*np.exp(-1j*omega*(np.arange(len(q))-len(q)//2)))/131072
 bq=np.rint(firwin(81,[FSC-200000,FSC+200000],pass_zero=False,fs=FS)*131072).astype(np.int64)
 early_repair=np.rint(fir(repaired,bq)*abs(h*hlp)).astype(np.int64);early_raw=np.rint(fir(raw,bq)*abs(h*hlp)).astype(np.int64)
 target_v=next(v for line,v,_,_ in windows if line==target)
 # Diagnostic ablation changes repaired spans near the mapped
 # burst window, including the repair's expansion over originally good samples.
 local_mask=(idx>=int(target_v[0,5])-300)&(idx<=int(target_v[-1,5])+300)&(stages['R'][:,4]!=0)
 local=repaired.copy();local[local_mask]=raw[local_mask];local_lp=fir(local,q);local_em=np.r_[em[0],deemp(local_lp[1:],em[0],local_lp[0])]
 reliable=stages['D'][:,2].astype(bool)
 minimal=np.rint(np.interp(idx,idx[reliable],raw[reliable])).astype(np.int64)
 minimal_lp=fir(minimal,q);minimal_em=np.r_[em[0],deemp(minimal_lp[1:],em[0],minimal_lp[0])]
 early_minimal=np.rint(fir(minimal,bq)*abs(h*hlp)).astype(np.int64)
 early_rejected_contribution=np.rint(fir(raw-minimal,bq)*abs(h*hlp)).astype(np.int64)
 paths={'minimal_repair_same_video_filters':minimal_em,'early_burst_minimal_repair':early_minimal,'early_rejected_sample_contribution':early_rejected_contribution,'local_repair_substitution_removed':local_em,'actual':em,'no_repair_same_video_filters':raw_em,'early_burst_from_repaired_fm':early_repair,'early_burst_from_raw_fm':early_raw}
 rows=[]
 for line,v,indices,phases in windows:
  entry=dict(line=line,pixel84_rf=int(v[15,5]),pixel103_rf=int(v[34,5]),paths={})
  for label,data in paths.items():
   samples=(np.sum(data[indices]*table[phases],axis=1)+65536)>>17;m=metrics(samples[15:35]);
   if label.startswith('early'):m['phase']=wrap(m['phase']+round(np.angle(h*hlp)*65536/(2*np.pi)))
   entry['paths'][label]=m
  if abs(line-target)<6000:rows.append(entry)
 # Same RF coordinates for pre-TBC stage levels; don't interpret pre-deemphasis amplitude as final IRE calibration.
 target_window=next(v for line,v,_,_ in windows if line==target);lo=int(target_window[0,5])-64;hi=int(target_window[-1,5])+64
 bad=stages['D'][(stages['D'][:,0]>=lo)&(stages['D'][:,0]<=hi)&(stages['D'][:,2]==0)]
 reasons=[]
 for v in bad:
  i=int(v[0]-start);power0=int(stages['I'][i,3]);power1=int(stages['I'][i+1,3]);delta=int(stages['P'][i+1,4]);reasons.append(dict(index=int(v[0]),raw_level=int(v[1]),replacement=int(repaired[i]),power0=power0,power1=power1,power_threshold=1507052,delta=delta,low_power=min(power0,power1)<1507052,nonpositive_delta=delta<=0,supported=bool(v[3])))
 repair_idx=stages['R'][local_mask,0];spans=[]
 for value in repair_idx:
  value=int(value)
  if not spans or value!=spans[-1][1]+1:spans.append([value,value])
  else:spans[-1][1]=value
 central_lo=int(target_v[15,5]);central_hi=int(target_v[34,5]);overlap=sum(max(0,min(b,central_hi)-max(a,central_lo)+1) for a,b in spans)
 target_row=next(v for v in rows if v['line']==target)
 assert target_row['paths']['local_repair_substitution_removed']==target_row['paths']['no_repair_same_video_filters']
 report.append(dict(repair_spans=spans,central_window_rf_samples=central_hi-central_lo+1,central_window_replaced=overlap,name=name,target=target,exact_fm_intervals=len(idx)-1,trace_sha256=hashlib.sha256((d/'stages.txt').read_bytes()).hexdigest(),exact_lowpass_samples=len(lp)-128,exact_deemphasis_samples=len(em)-1,exact_tbc_samples=len(windows)*50,nearby_repaired_intervals=reasons,rows=rows,early_branch_amplitude_scale=float(abs(h*hlp)),early_phase_compensation_degrees=float(np.angle(h*hlp)*180/np.pi)))
(ROOT/'analysis.json').write_text(json.dumps(report,indent=2)+'\n')
(R/'docs/weak-burst-stage-study.json').write_text(json.dumps(dict(status='EXACT_STAGE_MODEL_AND_OFFLINE_ABLATION_PASS',cases=report,early_filter=dict(taps=81,sample_rate=FS,centre_hz=FSC,edges_hz=[FSC-200000,FSC+200000],q17=bq.tolist()),limits='Fixed actual TBC coordinates; Raw counterfactual consumes power-rejected samples; minimal-repair branch replaces only those samples by nearest-good interpolation. No independent sync, noise/acquisition, full-video or RTL integration qualification. No hardware change.'),indent=2)+'\n')
print(json.dumps(report,indent=2))
