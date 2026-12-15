"""Generate full-line metadata oracle records for the corrected RTL fixtures."""
import json
import hashlib
from pathlib import Path
from decoder.ntsc_metadata import Metadata


def run():
    dest=Path('tmp/metadata-vectors'); dest.mkdir(parents=True,exist_ok=True)
    report=[]
    for name in ('clean','damaged'):
        fields=[(int(a,16),int(b),bool(int(c))) for a,b,c in
                (r.split() for r in (Path('tmp/line-tbc-vectors')/(name+'.fields')).read_text().splitlines())]
        m=Metadata(); next_field=0; counts=dict(name=name,lines=0,known=0,pairs=0)
        with (Path('tmp/corrected-tbc-vectors')/(name+'.pixels')).open() as source, (dest/(name+'.meta')).open('w') as output:
            for row in source:
                values=row.split(); pixel=int(values[5]); index=int(values[6],16)
                if pixel==0:
                    good=True
                    while next_field<len(fields) and fields[next_field][0]<=index:
                        m.field(*fields[next_field]); next_field+=1
                good &= bool(int(values[1]))
                if pixel==909:
                    d=m.line(index,good,int(values[9]),bool(int(values[8])),bool(int(values[10])))
                    output.write(f'{d.line:016x} {d.field:016x} {d.slot} {d.parity} {int(d.known)} {int(d.good)} {int(d.pair)}\n')
                    counts['lines']+=1; counts['known']+=d.known; counts['pairs']+=d.pair
        counts['descriptor_sha256']=hashlib.sha256((dest/(name+'.meta')).read_bytes()).hexdigest()
        counts['pixel_input_sha256']=hashlib.sha256((Path('tmp/corrected-tbc-vectors')/(name+'.pixels')).read_bytes()).hexdigest()
        report.append(counts)
    (dest/'report.json').write_text(json.dumps(dict(cases=report,hardware_tested=False),indent=2)+'\n')
    print(json.dumps(report,indent=2))


if __name__=='__main__': run()
