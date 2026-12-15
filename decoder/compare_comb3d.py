"""Controlled ld-chroma-decoder 2D/adaptive3D comparison on existing TBCs."""
import hashlib,json,subprocess
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1];OUT=ROOT/'tmp/comb3d-comparison';TOOLS=ROOT/'tmp/ld-decode-run/tools'

def sha(path):
 h=hashlib.sha256()
 with path.open('rb') as f:
  for b in iter(lambda:f.read(4*1024*1024),b''):h.update(b)
 return h.hexdigest()

def run():
 OUT.mkdir(parents=True,exist_ok=True);records=[]
 specs=[('lightyears',ROOT/'tmp/obs-review/lightyears.tbc',ROOT/'tmp/obs-review/lightyears.tbc.json',333,720),('text',ROOT/'tmp/ld-decode-run/text.tbc',ROOT/'tmp/ld-decode-run/text-vbi.json',30,598)]
 for scene,tbc,meta,frame,expected in specs:
  item=dict(scene=scene,tbc=str(tbc.relative_to(ROOT)),metadata=str(meta.relative_to(ROOT)),tbc_sha256=sha(tbc),metadata_sha256=sha(meta),frame=frame,outputs=[])
  for mode in ['ntsc2d','ntsc3d']:
   stem=OUT/f'{scene}-{mode}';video=stem.with_suffix('.mp4');png=stem.with_suffix('.png')
   c=[str(TOOLS/'ld-chroma-decoder.exe'),'-f',mode,'-t','4','-p','y4m','--chroma-nr','0','--luma-nr','0','--input-json',str(meta),str(tbc),'-']
   if mode=='ntsc3d':c[1:1]=['--adapt-threshold','1.0','--chroma-weight','1.0']
   vf='bwdif=mode=send_field:parity=auto:deint=all,setdar=4/3'
   f=[str(TOOLS/'ffmpeg.exe'),'-hide_banner','-y','-i','pipe:0','-map','0:v','-vf',vf,'-an','-c:v','libx264','-preset','fast','-crf','16','-pix_fmt','yuv420p','-movflags','+faststart',str(video),'-map','0:v','-vf',vf+f',select=eq(n\\,{frame})','-frames:v','1','-pix_fmt','rgb48be',str(png)]
   with stem.with_suffix('.chroma.log').open('wb') as cl,stem.with_suffix('.encode.log').open('wb') as fl:
    cp=subprocess.Popen(c,stdout=subprocess.PIPE,stderr=cl);fp=subprocess.Popen(f,stdin=cp.stdout,stderr=fl);cp.stdout.close();fe=fp.wait();ce=cp.wait()
   assert ce==fe==0,(scene,mode,ce,fe)
   probe=json.loads(subprocess.check_output([str(TOOLS/'ffprobe.exe'),'-v','error','-select_streams','v:0','-show_entries','stream=width,height,nb_frames,r_frame_rate,display_aspect_ratio:format=duration','-of','json',str(video)]))
   assert int(probe['streams'][0]['nb_frames'])==expected
   item['outputs'].append(dict(mode=mode,chroma_command=c,ffmpeg_command=f,chroma_exit=ce,ffmpeg_exit=fe,probe=probe,video=str(video.relative_to(ROOT)),video_sha256=sha(video),png_sha256=sha(png)))
   print(scene,mode,probe,flush=True)
  pair=OUT/f'{scene}-left2d-right3d.mp4'
  cmd=[str(TOOLS/'ffmpeg.exe'),'-v','error','-y','-i',str(OUT/f'{scene}-ntsc2d.mp4'),'-i',str(OUT/f'{scene}-ntsc3d.mp4'),'-filter_complex','[0:v]scale=640:480,setsar=1[a];[1:v]scale=640:480,setsar=1[b];[a][b]hstack','-an','-c:v','libx264','-preset','fast','-crf','16','-pix_fmt','yuv420p','-movflags','+faststart',str(pair)]
  subprocess.run(cmd,check=True);item['side_by_side']=str(pair.relative_to(ROOT));item['side_by_side_sha256']=sha(pair);records.append(item)
 report=dict(status='EXPORT_PASS',adaptive_mode='ntsc3d, threshold1.0/chroma-weight1.0',luma_nr=0,chroma_nr=0,dropout_correction=False,scope='Identical existing TBC, metadata, bwdif, range/aspect and encoding. Only Y/C mode differs. PNG sampled before lossy encoding; video panels are viewing copies. No RF re-decode or FPGA change.',records=records,tool_sha256={p.name:sha(p) for p in [TOOLS/'ld-chroma-decoder.exe',TOOLS/'ffmpeg.exe']})
 (ROOT/'docs/comb3d-comparison.json').write_text(json.dumps(report,indent=2)+'\n')
if __name__=='__main__':run()
