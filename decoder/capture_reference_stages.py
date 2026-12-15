"""Run with portable reference Python; instrument in memory, never patch vendor files."""
import sys,json,hashlib,threading
from pathlib import Path
import numpy as np

ROOT=Path(__file__).resolve().parents[1]
PACKAGE=ROOT/'tmp/ld-decode-run/package'
sys.path.insert(0,str(PACKAGE))
from lddecode import core
from lddecode.main import main

OUT=ROOT/'tmp/reference-stage-capture'
OUT.mkdir(exist_ok=True)
original=core.LDdecode.decodefield
lock=threading.Lock()
records=[]


def capture(self,start,mtf_level,*args,**kwargs):
    result=original(self,start,mtf_level,*args,**kwargs)
    field=result[0]
    if field is not None:
        with lock:
            index=len(records)
            data=field.data['video']
            name=f'field-{index:03d}.npz'
            np.savez_compressed(OUT/name,**{k:data[k] for k in data.dtype.names})
            records.append(dict(file=name,start=int(start),readloc=int(field.readloc),valid=bool(field.valid),
                requested_mtf=float(mtf_level),effective_mtf_exponent=float((mtf_level*self.rf.mtf_mult+self.rf.mtf_offset)*self.rf.DecoderParams['MTF_basemult']),
                ire0=float(self.rf.DecoderParams['ire0']),hz_ire=float(self.rf.DecoderParams['hz_ire']),
                delays={k:float(v) for k,v in self.rf.delays.items() if np.isscalar(v)},samples=len(data)))
            (OUT/'fields.json').write_text(json.dumps(records,indent=2)+'\n')
    return result


if __name__=='__main__':
    core.LDdecode.decodefield=capture
    sys.argv=[str(PACKAGE/'lddecode/main.py'),str(ROOT/'tmp/lightyears-check/lightyears-60s.lds'),str(OUT/'reference'),
              '--NTSC','--noEFM','--disable_analog_audio','--start_fileloc','221500000','--length','2','-t','1']
    (OUT/'invocation.json').write_text(json.dumps(dict(argv=sys.argv,source_sha256=hashlib.sha256((PACKAGE/'lddecode/core.py').read_bytes()).hexdigest()),indent=2)+'\n')
    main()
