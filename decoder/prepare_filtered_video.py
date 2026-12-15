"""Stage simulation-only sync wiring; never edit production RTL for this study."""
from pathlib import Path
import json,shutil,subprocess
R=Path(__file__).resolve().parents[1];D=R/'tmp/sync-filter-study'
def main():
 s=subprocess.check_output(['git','show','2540757:rtl/ntsc_video_early.sv'],cwd=R).decode()
 old='.in_strobe(sample_valid),.in_good(sample_good),\n        .in_sample(sample_data),.in_index(sample_index),.pulse_valid'
 new='.in_strobe(filtered_valid),.in_good(filtered_good),\n        .in_sample(filtered_data),.in_index(filtered_index),.pulse_valid'
 assert s.count(old)==2;s=s.replace(old,new)
 anchor='    logic pulse_valid, line_locked;'
 inject='''    logic filtered_valid,filtered_good;
    logic signed[23:0] filtered_data;logic[63:0] filtered_index;
    sync_filter_lookup study(.valid(sample_valid),.good(sample_good),.data(sample_data),.index(sample_index),
      .filtered_valid,.filtered_good,.filtered_data,.filtered_index);
'''
 assert s.count(anchor)==1;s=s.replace(anchor,inject+anchor)
 (D/'ntsc_video_early_filtered.sv').write_text(s)
 tb=subprocess.check_output(['git','show','2540757:sim/tb_video_row_diagnostic.sv'],cwd=R).decode();needle='$readmemh("capture.fm",fm);';assert tb.count(needle)==1
 tb=tb.replace(' integer pixels_fd',' string source;\n integer pixels_fd').replace(needle,'if(!$value$plusargs("source=%s",source))$fatal(1,"source required");$readmemh(source,fm);')
 (D/'tb_video_row_filtered.sv').write_text(tb)
 do=subprocess.check_output(['git','show','2540757:sim/run_video_row_diagnostic.do'],cwd=R).decode().replace('../../rtl/','../../../rtl/').replace('../../sim/','../../../sim/')
 do=do.replace('../../../rtl/ntsc_video_early.sv','../../../sim/sync_filter_lookup.sv ../ntsc_video_early_filtered.sv').replace('../../../sim/tb_video_row_diagnostic.sv','../tb_video_row_filtered.sv')
 do=do.replace('vsim {*}$options work.tb_video_row_diagnostic','vsim {*}$options work.tb_video_row_diagnostic +source=$env(SYNC_STUDY_SOURCE) +sync_n=$env(ROW_DIAGNOSTIC_N) +sync_base=$env(ROW_DIAGNOSTIC_BASE)')
 (D/'run_video.do').write_text(do)
 for c in json.loads((D/'manifest.json').read_text())['cases']:
  if c['name'].startswith('split-'):shutil.copyfile(Path(c['source']).parent/'coefficients.bin',Path(c['output'])/'coefficients.bin')
if __name__=='__main__':main()
