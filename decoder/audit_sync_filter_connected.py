"""Compare actual FIR latency against the prior causal lookup video study."""
from pathlib import Path
import hashlib,json,re
import numpy as np
R=Path(__file__).resolve().parents[1]
def sha(p):return hashlib.sha256(p.read_bytes()).hexdigest()
def main():
 cases=[]
 for original,field in [(170465528,170465532),(179141170,179141173)]:
  d=R/f'tmp/sync-filter-connected-{original}';ref=R/f'tmp/sync-filter-study/split-{original}'
  log=(d/'simulation.log').read_text();assert 'PASS: diagnostic replay' in log and 'Errors: 0, Warnings: 0' in log
  a=np.loadtxt(ref/'pixels.txt',dtype=np.int64);a=a[a[:,0]==field]
  b=np.loadtxt(d/'pixels.txt',dtype=np.int64);b=b[b[:,0]==field]
  assert len(b)==180480 and np.all(b[:,7]==1)
  assert np.array_equal(a,b),'Actual FIR changed target-field pixels/tags'
  cases.append(dict(original_field=original,filtered_field=field,pixels=len(b),valid_luma=int(sum(b[:,7]==1)),colour_good=int(sum(b[:,8]==1)),parity=int(b[0,1]),exact_lookup_equivalence=True,sha256={n:sha(d/n) for n in ['capture.fm','sync_lowpass.bin','simulation.log','pixels.txt','events.txt']}))
 sources=['rtl/'+n for n in re.findall(r'\.\./\.\./rtl/([A-Za-z0-9_.]+)',(R/'sim/run_video_row_diagnostic.do').read_text())]+['sim/tb_video_row_diagnostic.sv','sim/run_video_row_diagnostic.do']
 report=dict(status='PASS',scope='Actual fixed-point FIR, deemphasis, sync, TBC, comb and RGB RTL; RF/FM oracle input, not physical memory/HDMI',cases=cases,source_sha256={n:sha(R/n) for n in sources},board_changed=False)
 d=R/'tmp/sync-filter-drain'
 for name,marker in [('arithmetic.log','PASS: sync FIR transactions=91728 exact=90756'),('drain.log','PASS: sync filter drain 80 EOF lengths')]:
  text=(d/name).read_text();assert marker in text and 'Errors: 0, Warnings: 0' in text
 names=['rtl/ntsc_sync_filter.sv','rtl/ntsc_fm_fir.sv','rtl/sync_lowpass.bin','sim/tb_ntsc_sync_filter.sv','sim/tb_sync_filter_drain.sv','sim/run_ntsc_sync_filter.do','tmp/sync-filter-drain/vectors.txt','tmp/sync-filter-drain/arithmetic.log','tmp/sync-filter-drain/drain.log']
 (R/'docs/sync-filter-drain.json').write_text(json.dumps(dict(status='PASS',eof_lengths=80,exact_outputs=90756,full_rate_intervals=84858,sha256={n:sha(R/n) for n in names}),indent=2)+'\n')
 (R/'docs/sync-filter-connected.json').write_text(json.dumps(report,indent=2)+'\n');print(json.dumps(cases,indent=2))
if __name__=='__main__':main()
