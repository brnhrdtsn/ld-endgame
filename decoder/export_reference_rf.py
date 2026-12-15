"""Export installed reference transfer functions without modifying that package."""
import argparse,sys,json,hashlib
from pathlib import Path
import numpy as np
p=argparse.ArgumentParser();p.add_argument("--package",type=Path,required=True);p.add_argument("--output",type=Path,required=True);a=p.parse_args()
sys.path.insert(0,str(a.package))
from lddecode.core import RFDecode
r=RFDecode(inputfreq=40,system="NTSC",decode_digital_audio=False,decode_analog_audio=0)
a.output.mkdir(parents=True,exist_ok=True)
np.savez_compressed(a.output/"filters.npz",rf=r.Filters["RFVideo"],mtf=r.Filters["MTF"],hilbert=r.Filters["hilbert"])
meta=dict(blocklen=r.blocklen,blockcut=r.blockcut,blockcut_end=int(r.blockcut_end),
    hashes={str(f):hashlib.sha256(f.read_bytes()).hexdigest() for f in (a.package/"lddecode/core.py",a.package/"lddecode/utils.py")})
(a.output/"filters.json").write_text(json.dumps(meta,indent=2)+"\n");print(json.dumps(meta))
