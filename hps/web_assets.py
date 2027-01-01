"""Embedded single-page HTML/CSS/JS assets for the ld-endgame web dashboard."""

PAGE = """<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>ld-endgame</title><style>
*{box-sizing:border-box}
:root{color-scheme:dark;--bg:#111820;--panel:#1a2531;--line:#354554;--text:#edf3f6;--muted:#bbcad4;--accent:#98e2d2}
body{background:var(--bg);color:var(--text);font:1rem/1.5 "Segoe UI",Roboto,system-ui,sans-serif;margin:0}
main{max-width:68rem;margin:auto;padding:clamp(1rem,4vw,3rem)}
h1{font-size:clamp(2rem,6vw,3.25rem);letter-spacing:-.045em;line-height:1.05;margin:0 0 1.5rem}
h2{font-size:1.25rem;line-height:1.25;margin:0 0 1rem}
.layout,.side{display:grid;grid-template-columns:minmax(0,1fr);gap:1rem;align-items:start}
section{min-width:0;padding:clamp(1rem,2.5vw,1.5rem);background:var(--panel);border:1px solid var(--line);border-radius:12px}
#playback{border-top:3px solid var(--accent)}
dl,p{margin:0}dl{display:grid;grid-template-columns:auto minmax(0,1fr);gap:.4rem 1rem}
dt,.hint,summary{color:var(--muted)}dd{margin:0;overflow-wrap:anywhere}#state{font-weight:650}
details,.setting{border-top:1px solid var(--line);margin-top:1rem;padding-top:1rem}
summary{cursor:pointer;padding:.45rem 0}details dl{margin-top:.5rem}
label{display:block;font-weight:600;margin-bottom:.4rem}
.control{display:flex;flex-wrap:wrap;align-items:center;gap:.5rem}
.inline-row{display:flex;flex-wrap:wrap;align-items:center;gap:.6rem}
#bwdif-fallbacks{font-variant-numeric:tabular-nums}
button,select,input[type=text]{font:inherit;min-height:44px;max-width:100%;padding:.5rem .75rem;border:1px solid #627687;border-radius:6px}
select,input[type=text]{background:#101a24;color:var(--text);min-width:0}
button{background:var(--accent);color:#122721;font-weight:650;border-color:transparent;cursor:pointer}
.btn-compact{min-height:30px;padding:.15rem .65rem;font-size:.875rem;background:#243444;color:var(--text);border-color:#627687}
.btn-link{display:inline-flex;align-items:center;min-height:30px;padding:.15rem .65rem;font-size:.875rem;font-weight:600;background:#243444;color:var(--accent);border:1px solid #627687;border-radius:6px;text-decoration:none}
.btn-link:hover{background:#2d4053}
.health-actions{display:flex;flex-wrap:wrap;align-items:center;gap:.45rem;margin-top:.65rem;padding-top:.65rem;border-top:1px solid var(--line)}
button:disabled,select:disabled{opacity:.62;cursor:default}
:focus-visible{outline:3px solid var(--accent);outline-offset:3px}
.check{display:flex;align-items:center;gap:.6rem;min-height:44px;cursor:pointer}
input[type=checkbox]{width:1.2rem;height:1.2rem;accent-color:var(--accent)}
.hint,.feedback,#notice{font-size:.9rem;margin-top:.55rem;overflow-wrap:anywhere}
.feedback{color:var(--accent)}.feedback:empty{display:none}
#cpu-grid{display:grid;gap:.6rem}.cpu-row{display:grid;grid-template-columns:3.4rem minmax(0,1fr) 3rem;align-items:center;gap:.6rem}
.cpu-row meter{width:100%;height:1rem}.cpu-row output{text-align:right;font-variant-numeric:tabular-nums}
.preset-head{display:flex;align-items:center;justify-content:space-between;gap:.5rem;margin-bottom:.5rem}
.preset-head label{margin:0}
.preset-tag{font-size:.8rem;font-weight:600;padding:.15rem .55rem;border-radius:999px;background:#243444;color:var(--accent);border:1px solid #3d5569}
.preset-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:.5rem}
.preset-btn{min-height:40px;padding:.4rem .6rem;font-size:.9rem;font-weight:600;background:#101a24;color:var(--text);border:1px solid #52687a;border-radius:8px;transition:background .15s,border-color .15s}
.preset-btn.active{background:rgba(152,226,210,.18);color:var(--accent);border-color:var(--accent)}
.health-grid{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:.55rem}
.health-card{padding:.55rem .65rem;background:#131d27;border:1px solid #2b3c4b;border-radius:8px;min-width:0}
.health-lbl{font-size:.76rem;color:var(--muted);line-height:1.2}
.health-val{font-size:.96rem;font-weight:650;font-variant-numeric:tabular-nums;margin-top:.15rem;overflow-wrap:anywhere}
.health-sub{font-size:.75rem;color:var(--accent);margin-top:.1rem;overflow-wrap:anywhere}
.health-sub.warn{color:#f2b866}.health-sub.muted{color:var(--muted)}
.spark-wrap{margin-top:.75rem;padding-top:.7rem;border-top:1px solid var(--line)}
.spark-head{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:.4rem;font-size:.78rem;color:var(--muted);margin-bottom:.35rem}
.spark-legend{display:flex;align-items:center;gap:.7rem}
.dot{display:inline-block;width:.5rem;height:.5rem;border-radius:50%;margin-right:.3rem;vertical-align:middle}
.dot-noise{background:#98e2d2}.dot-rho{background:#f2b866}
#health-spark{display:block;width:100%;height:56px;background:#101a24;border:1px solid #2b3c4b;border-radius:6px}
.vu-grid{display:grid;gap:.55rem}
.vu-row{display:grid;grid-template-columns:2.4rem minmax(0,1fr) 3.8rem;align-items:center;gap:.55rem;font-size:.86rem}
.vu-track{position:relative;height:12px;background:#101a24;border:1px solid #2b3c4b;border-radius:999px;overflow:hidden}
.vu-bar{position:absolute;top:0;left:0;bottom:0;width:0%;background:linear-gradient(90deg,#3bb79a 0%,#98e2d2 68%,#f2b866 86%,#ef6c6c 100%);transition:width .16s linear}
.vu-peak{position:absolute;top:0;bottom:0;width:2px;background:#edf3f6;left:0%;transition:left .16s linear}
.vu-cx{position:absolute;top:0;right:0;bottom:0;width:0%;background:#f2b866;transition:width .16s linear}
.vu-val{text-align:right;font-variant-numeric:tabular-nums;color:var(--muted);font-size:.82rem}
.range-row{display:flex;align-items:center;gap:.6rem;margin-top:.35rem}
.range-row input[type=range]{flex:1 1 auto;accent-color:var(--accent);min-height:36px}
.range-row output{min-width:4.4rem;text-align:right;font-variant-numeric:tabular-nums;font-weight:600;font-size:.9rem}
.audio-meta{display:flex;flex-wrap:wrap;gap:.45rem;margin-top:.65rem;font-size:.8rem;color:var(--muted)}
.audio-pill{padding:.12rem .5rem;border-radius:999px;background:#131d27;border:1px solid #2b3c4b;color:var(--text)}
.audio-pill.ok{border-color:#3b7a6c;color:var(--accent)}
.audio-pill.warn{border-color:#8a6630;color:#f2b866}
.audio-pill.crit{border-color:#9e3c3c;color:#ff8484;background:#261315}
.adc-bar-wrap{margin-top:.7rem;padding:.6rem .75rem;background:#0c131a;border:1px solid #2b3c4b;border-radius:10px}
.adc-bar-head{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:.4rem;font-size:.8rem;color:var(--muted);margin-bottom:.4rem}
.adc-bar-head span:last-child{color:var(--text);font-variant-numeric:tabular-nums;font-weight:600}
.adc-track{position:relative;height:12px;background:#070c11;border:1px solid #253646;border-radius:999px;overflow:hidden}
.adc-sweet{position:absolute;top:0;bottom:0;left:7.5%;right:7.5%;border-left:1px dashed rgba(152,226,210,.35);border-right:1px dashed rgba(152,226,210,.35);pointer-events:none}
.adc-span{position:absolute;top:1px;bottom:1px;left:50%;width:0%;border-radius:999px;background:#4ee094;transition:left .15s,width .15s,background .15s}
.adc-span.warn{background:#f2b866}.adc-span.crit{background:#ef6c6c}
.reboot-box{margin-top:.75rem;padding:.7rem .8rem;background:#261e13;border:1px solid #8a6630;border-radius:8px}
.reboot-box p{color:#f2b866;font-size:.88rem;margin:0 0 .55rem}
.btn-warn{background:#f2b866;color:#231707}
.diag-full{grid-column:1/-1}
#rf-diag-details{border-top:none;margin-top:0;padding-top:0}
.diag-head{display:flex;flex-wrap:wrap;align-items:center;justify-content:space-between;gap:.6rem;list-style:none}
.diag-head::-webkit-details-marker{display:none}
.diag-head h2{margin:0}
.diag-head h2::before{content:"▸";display:inline-block;margin-right:.45rem;color:var(--accent);font-size:.92em;transition:transform .15s}
#rf-diag-details[open] .diag-head h2::before{transform:rotate(90deg)}
.diag-controls{display:flex;flex-wrap:wrap;align-items:center;gap:.45rem}
.diag-grid{display:grid;grid-template-columns:minmax(0,1fr);gap:.85rem;margin-top:.9rem}
.scope-box{padding:.7rem;background:#0c131a;border:1px solid #2b3c4b;border-radius:10px;min-width:0}
.scope-title{display:flex;align-items:center;justify-content:space-between;gap:.4rem;font-size:.84rem;font-weight:650;color:var(--text);margin-bottom:.45rem}
.scope-title span:last-child{font-weight:500;color:var(--muted);font-variant-numeric:tabular-nums;font-size:.78rem}
.scope-cv{display:block;width:100%;height:185px;background:#070c11;border:1px solid #1e2d3b;border-radius:6px}
.scope-cv-sq{display:block;width:100%;max-width:250px;aspect-ratio:1/1;margin:0 auto;background:#070c11;border:1px solid #1e2d3b;border-radius:6px}
.scope-pills{display:flex;flex-wrap:wrap;gap:.35rem;margin-top:.5rem;font-size:.76rem}
@media(min-width:56rem){.diag-grid{grid-template-columns:minmax(0,1.25fr) minmax(0,1.25fr) minmax(0,.9fr)}}
@media(min-width:48rem){.layout{grid-template-columns:minmax(0,1.25fr) minmax(0,1fr)}}
@media(max-width:30rem){.control select,.control input[type=text]{flex:1 1 10rem}.setting select{width:100%}}
</style><main><h1>ld-endgame</h1><div class="layout">
<section id="playback"><h2>Playback status</h2>
<dl><dt>Playback</dt><dd id="state">Connecting…</dd>
<dt>RF input</dt><dd id="rf-source">Unknown</dd>
<dt>Selected audio</dt><dd id="selected">Unknown</dd>
<dt>Disc VBI</dt><dd id="vbi">Unknown</dd>
<dt>Deinterlacer</dt><dd id="deint">Unknown</dd>
<dt>BWDIF fallbacks</dt><dd class="inline-row"><span id="bwdif-fallbacks">—</span><button id="reset-bwdif" type="button" class="btn-compact" disabled>Reset</button></dd></dl>
<p id="notice"></p><details><summary>Decoder details</summary><dl><dt>Digital audio</dt><dd id="digital">Unknown</dd>
<dt>Analog audio</dt><dd id="analog">Unknown</dd>
<dt>AC-3 audio</dt><dd id="ac3">Unknown</dd>
<dt>DTS audio</dt><dd id="dts">Unknown</dd></dl></details></section>
<div class="side"><section id="health-section" hidden><h2>Signal health</h2>
<div class="health-grid">
<div class="health-card"><div class="health-lbl">Blanking noise</div><div id="h-noise" class="health-val">—</div><div id="h-noise-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card"><div class="health-lbl">RF dispersion</div><div id="h-rfeq" class="health-val">—</div><div id="h-rfeq-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card"><div class="health-lbl">Y/C alignment</div><div id="h-yc" class="health-val">—</div><div id="h-yc-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card"><div class="health-lbl">RF audio cancel</div><div id="h-rfsic" class="health-val">—</div><div id="h-rfsic-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card" id="h-do-card" hidden><div class="health-lbl">RF dropouts</div><div id="h-do" class="health-val">—</div><div id="h-do-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card" id="h-doc-card" hidden><div class="health-lbl">DOC rescued</div><div id="h-doc" class="health-val">—</div><div id="h-doc-sub" class="health-sub muted">Waiting</div></div>
<div class="health-card" id="h-ped-card" hidden><div class="health-lbl">Black floor · AVI</div><div id="h-ped" class="health-val">—</div><div id="h-ped-sub" class="health-sub muted">Waiting</div></div>
</div>
<div class="spark-wrap"><div class="spark-head"><span class="spark-legend"><span><i class="dot dot-noise"></i>Noise (IRE)</span><span><i class="dot dot-rho"></i>|RF tilt| (dB)</span></span><span id="h-range">60s window</span></div>
<svg id="health-spark" viewBox="0 0 240 52" preserveAspectRatio="none" role="img" aria-label="60-second signal health history">
<line x1="0" y1="10" x2="240" y2="10" stroke="#243444" stroke-width="1"/>
<line x1="0" y1="26" x2="240" y2="26" stroke="#243444" stroke-width="1"/>
<line x1="0" y1="42" x2="240" y2="42" stroke="#243444" stroke-width="1"/>
<polygon id="spark-noise-area" points="" fill="rgba(152,226,210,0.14)"/>
<polyline id="spark-rho" points="" fill="none" stroke="#f2b866" stroke-width="1.5" stroke-dasharray="3 2"/>
<polyline id="spark-noise" points="" fill="none" stroke="#98e2d2" stroke-width="1.8"/>
<circle id="spark-rho-dot" cx="-10" cy="-10" r="2.2" fill="#f2b866"/>
<circle id="spark-noise-dot" cx="-10" cy="-10" r="2.5" fill="#98e2d2"/>
</svg></div>
<div class="health-actions" id="health-report-bar" hidden>
<a id="dl-health-json" class="btn-link" href="/api/disc-health/report.json" download="ld-endgame-disc-health.json">JSON report</a>
<a id="dl-health-csv" class="btn-link" href="/api/disc-health/report.csv" download="ld-endgame-disc-health.csv">CSV log</a>
<button type="button" id="reset-health" class="btn-compact" disabled>Reset log</button>
<span id="health-log-meta" class="hint" style="margin:0"></span>
</div></section>
<section id="audio-health-section" hidden><h2>Audio health &amp; levels</h2>
<div class="vu-grid" id="vu-meters">
<div class="vu-row"><span>L</span><div class="vu-track"><div id="vu-l-bar" class="vu-bar"></div><div id="vu-l-pk" class="vu-peak"></div></div><span id="vu-l-val" class="vu-val">—</span></div>
<div class="vu-row"><span>R</span><div class="vu-track"><div id="vu-r-bar" class="vu-bar"></div><div id="vu-r-pk" class="vu-peak"></div></div><span id="vu-r-val" class="vu-val">—</span></div>
<div class="vu-row" id="vu-cx-row" hidden><span>CX</span><div class="vu-track"><div id="vu-cx-bar" class="vu-cx"></div></div><span id="vu-cx-val" class="vu-val">0.0 dB</span></div>
</div>
<div class="audio-meta"><span id="ah-codec" class="audio-pill">Waiting</span><span id="ah-lock" class="audio-pill">—</span><span id="ah-err" class="audio-pill">0 err</span></div></section>
<section><h2>HPS CPU usage</h2><div id="cpu-grid">Waiting for a reading</div></section></div>
<div class="side"><section id="osd-section" hidden><h2>On-screen display</h2>
<div id="osd-setting" hidden><label class="check"><input type="checkbox" id="video-osd" disabled>Show HDMI status overlay</label>
<p id="osd-status" class="feedback" role="status"></p></div>
<div class="setting" id="cc-setting" hidden><label id="cc-label" for="video-cc">Closed captions (Line 21 CEA-608)</label>
<select id="video-cc" disabled><option value="off">Off</option><option value="cc1">CC1 (Primary)</option>
<option value="cc2">CC2 (Secondary)</option><option value="cc3">CC3 (Field 2)</option><option value="cc4">CC4 (Field 2)</option></select>
<p id="cc-status" class="feedback" role="status"></p></div></section>
<section id="dnr-section" hidden><h2>Picture cleanup</h2>
<div id="preset-wrap"><div class="preset-head"><label>Quick preset</label><span id="preset-active" class="preset-tag">Custom</span></div>
<div class="preset-grid" role="group" aria-label="Picture presets">
<button type="button" id="preset-default" class="preset-btn" data-preset="default" aria-pressed="false" disabled>Default</button>
<button type="button" id="preset-noisy_clv" class="preset-btn" data-preset="noisy_clv" aria-pressed="false" disabled>Noisy CLV</button>
<button type="button" id="preset-animation" class="preset-btn" data-preset="animation" aria-pressed="false" disabled>Animation</button>
<button type="button" id="preset-raw" class="preset-btn" data-preset="raw" aria-pressed="false" disabled>Pure Raw</button>
</div><p id="preset-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="dnr-y">Luma NR (Y)</label>
<select id="dnr-y" disabled><option value="0">Off</option><option value="1">Low</option>
<option value="2">Medium</option><option value="3">High</option></select></div>
<div class="setting"><label for="dnr-c">Chroma NR (C-NR)</label>
<select id="dnr-c" disabled><option value="0">Off</option><option value="1">Low</option>
<option value="2">Medium</option><option value="3">High</option></select></div>
<div class="setting" id="cti-setting" hidden><label for="dnr-cti">Chroma Edge (CTI)</label>
<select id="dnr-cti" disabled><option value="0">Off</option><option value="1">Low</option>
<option value="2">Medium</option><option value="3">High</option></select>
<p id="cti-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="dnr-dehalo">De-Halo (edge ringing)</label>
<select id="dnr-dehalo" disabled><option value="0">Off</option><option value="1">Low</option>
<option value="2">Medium</option><option value="3">High</option></select></div>
<div class="setting" id="doc-setting" hidden><label for="dnr-doc">Dropout concealment (3D + Spatial ELA)</label>
<select id="dnr-doc" disabled><option value="0">Off (Bypass)</option><option value="1">Normal (3D + Spatial ELA, Default)</option><option value="2">Heavy Rot (Wide 3D + Shallow ELA)</option></select>
<p id="doc-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="dnr-rf-mtf">RF MTF profile</label>
<select id="dnr-rf-mtf" disabled><option value="0">Balanced (Default)</option><option value="1">Outer CLV</option></select></div>
<div class="setting" id="rf-eq-setting" hidden><label for="dnr-rf-eq">RF dispersion EQ (burst 3-tone)</label>
<select id="dnr-rf-eq" disabled><option value="off">Off (Bypass)</option><option value="auto">Auto (7-tap blind EQ)</option></select>
<p id="rf-eq-status" class="feedback" role="status"></p></div>
<div class="setting" id="fm-wb-setting" hidden><label for="dnr-fm-wb">Post-FM luma bandwidth</label>
<select id="dnr-fm-wb" disabled><option value="0">Standard (4.6 MHz)</option><option value="1">Wideband (5.4 MHz · 430 TVL)</option></select>
<p id="fm-wb-status" class="feedback" role="status"></p></div>
<div class="setting" id="phase2-setting" hidden><label>Advanced PQ (v1.1)</label>
<label class="check"><input type="checkbox" id="p2-rfsic" disabled>RF audio sideband canceller</label>
<label class="check"><input type="checkbox" id="p2-yc-align" disabled>Auto Y/C sub-pixel align</label>
<label class="check"><input type="checkbox" id="p2-asym-iq" disabled>Wide-I / Narrow-Q chroma</label>
<label class="check"><input type="checkbox" id="p2-cfl" disabled>Chroma-from-Luma edge sharpen</label>
<label class="check"><input type="checkbox" id="p2-b5-wiener" disabled>Adaptive FM Luma DNR</label>
<p id="phase2-status" class="feedback" role="status"></p></div>
<div class="setting" id="ire0-setting"><label for="dnr-ire0">Black level (NTSC setup)</label>
<select id="dnr-ire0" disabled><option value="auto">Auto (Pedestal detect)</option><option value="0">7.5 IRE (US NTSC, Default)</option><option value="1">0 IRE (Japan NTSC-J)</option></select>
<p id="ire0-status" class="feedback" role="status"></p></div>
<p id="dnr-status" class="feedback" role="status"></p></section>
<section id="correction-section" hidden><h2>RF picture correction</h2>
<label class="check"><input type="checkbox" id="rf-correction" disabled>Reduce edge halos</label>
<p id="correction-status" class="feedback" role="status"></p></section>
<section id="core-section" hidden><div class="preset-head"><h2 style="margin:0">FPGA core</h2><span id="core-active-tag" class="preset-tag">NTSC 720p HD</span></div>
<label for="core-select" style="margin-top:.75rem">Selected FPGA core</label>
<select id="core-select" disabled><option value="ntsc">NTSC 720p HD (Default)</option></select>
<p id="core-summary" class="hint"></p>
<div id="core-switch-wrap" class="setting" hidden style="margin-top:.6rem">
<button type="button" id="core-switch-btn" disabled>Switch core (~3 s)</button>
<p id="core-switch-msg" class="hint" style="margin:.45rem 0 0"></p></div>
<div id="core-reboot-wrap" class="reboot-box" hidden><p id="core-reboot-msg">Cold reboot required to load selected FPGA core safely before DMA drivers bind.</p>
<button type="button" id="core-reboot-btn" class="btn-warn" disabled>Reboot &amp; load core</button></div>
<div id="core-auto-wrap" class="setting" hidden style="margin-top:.75rem">
<label class="check"><input type="checkbox" id="core-auto-std" disabled>Auto-detect NTSC / PAL LaserDisc</label>
<p id="core-auto-status" class="hint" style="margin:.35rem 0 0"></p></div>
<p id="core-status" class="feedback" role="status"></p></section>
<section id="video-section" hidden><h2>HDMI output</h2>
<div id="rate-setting" hidden><label for="video-rate">Frame rate</label><select id="video-rate" disabled>
<option value="0">23.976p · Film IVTC</option><option value="1">59.94p · Field rate</option></select>
<p id="video-status" class="feedback" role="status"></p></div>
<div class="setting" id="zoom-setting" hidden>
<div id="pal-output-wrap" hidden style="margin-bottom:.65rem"><label for="pal-output">PAL HDMI resolution (live switch)</label>
<select id="pal-output" disabled><option value="720p">720p50 HD (1280×720p · Lanczos-2 · 74.25 MHz)</option>
<option value="576p">576p50 Direct SD (720×576p · IVTC + BWDIF · 27.00 MHz)</option>
<option value="576i">576i50 Native Interlaced (1440×576i · 1:1 Field Passthrough)</option></select></div>
<div id="zoom-720-wrap"><label for="video-zoom">Aspect / Zoom (10-bit Lanczos-2)</label>
<select id="video-zoom" disabled><option value="0">4:3 Normal (Pillarboxed)</option>
<option value="1">16:9 Letterbox Zoom (Widescreen)</option>
<option value="2">16:9 Squeeze LD (Anamorphic)</option></select>
<div id="zoom-pan-wrap" hidden><label for="zoom-vshift" style="margin-top:.65rem">Vertical subtitle pan</label>
<div class="range-row"><input type="range" id="zoom-vshift" min="-60" max="60" step="2" value="0" disabled>
<output id="zoom-vshift-val">0 ln</output><button type="button" id="zoom-vshift-reset" class="btn-compact" disabled>Center</button></div></div></div>
<div id="pal-sd-wrap" hidden>
<label for="pal-sd-hmode">Horizontal sampling</label>
<select id="pal-sd-hmode" disabled><option value="0">Rec.601 13.5 MHz (Lanczos-2 · 704 active px)</option>
<option value="1">1:1 Raw 4fsc (Center 720 px · Zero Resampling)</option></select>
<label for="pal-sd-aspect" style="margin-top:.65rem">HDMI aspect signaling</label>
<select id="pal-sd-aspect" disabled><option value="0">4:3 Standard (VIC 17 / VIC 21)</option>
<option value="2">16:9 Anamorphic / WSS (VIC 18 / VIC 22)</option></select></div>
<div id="direct480-wrap" hidden>
<label for="d480-scan">SD scan mode (27.000 MHz CEA-861D)</label>
<select id="d480-scan" disabled><option value="0">480p Progressive (720×480p · IVTC + BWDIF)</option>
<option value="1">480i Native Interlaced (1440×480i · 1:1 Field Passthrough)</option></select>
<label for="d480-hmode" style="margin-top:.65rem">Horizontal sampling</label>
<select id="d480-hmode" disabled><option value="0">Rec.601 13.5 MHz (35:33 Lanczos-2 · Standard)</option>
<option value="1">1:1 Raw 4fsc (Center 720 px · Zero Resampling)</option></select>
<label for="d480-aspect" style="margin-top:.65rem">HDMI aspect signaling</label>
<select id="d480-aspect" disabled><option value="0">4:3 Standard (VIC 2 / VIC 6)</option>
<option value="2">16:9 Squeeze LD (Anamorphic · VIC 3 / VIC 7)</option></select></div>
<p id="zoom-status" class="feedback" role="status"></p>
<div id="wss-wrap" hidden style="margin-top:.5rem"><label class="check"><input type="checkbox" id="video-auto-squeeze" disabled><span id="wss-check-label">Auto-detect 16:9 Squeeze LD (Line 20 WSS)</span></label>
<p id="wss-status" class="feedback" role="status"></p></div></div>
<div class="setting" id="edge-mask-setting" hidden><label for="video-edge-mask">Overscan edge mask (clean blanking crop)</label>
<select id="video-edge-mask" disabled><option value="0">Off (Full raster)</option><option value="1">Subtle (6V / 8H px)</option>
<option value="2">Standard (12V / 16H px)</option><option value="3">Wide (18V / 24H px)</option></select>
<p id="edge-mask-status" class="feedback" role="status"></p></div></section></div>
<div class="side"><section><h2>Audio settings</h2><form id="form"><label for="preference">Preferred audio source</label>
<div class="control"><select id="preference" disabled><option value="auto">Auto (AC-3 / DTS / Digital / Analog)</option><option value="digital">Digital (auto DTS/Analog)</option><option value="analog">Analog</option><option value="ac3">AC-3 (Dolby Digital)</option><option value="dts">DTS (5.1 Digital)</option></select>
<button id="save" disabled>Save source</button></div>
<p class="hint">Applies during live ADC playback or when the next RF replay starts.</p>
<p id="source-feedback" class="feedback" role="status"></p></form>
<div class="setting"><label for="ac3-output">AC-3 HDMI output</label>
<select id="ac3-output" disabled><option value="stereo">2.0 Stereo PCM (44.1 kHz, TV-safe)</option>
<option value="bitstream">5.1 Bitstream (48 kHz IEC 61937, AVR)</option></select>
<p id="ac3-output-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="dts-output">DTS HDMI output</label>
<select id="dts-output" disabled><option value="stereo">2.0 Stereo PCM (44.1 kHz, TV-safe)</option>
<option value="bitstream">5.1 Bitstream (44.1 kHz IEC 61937, AVR)</option></select>
<p id="dts-output-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="analog-cx">Analog CX noise reduction</label>
<select id="analog-cx" disabled><option value="auto">Auto (VBI flag, default)</option>
<option value="on">On (14 dB CX expander)</option><option value="off">Off</option></select>
<p id="analog-cx-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="analog-channel">Analog audio channel</label>
<select id="analog-channel" disabled><option value="stereo">Stereo (Ch 1 + Ch 2)</option>
<option value="left">Left only (Ch 1 / Dual-Mono)</option>
<option value="right">Right only (Ch 2 / Commentary)</option></select>
<p id="analog-channel-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="lip-sync">Audio lip-sync delay</label>
<div class="range-row"><input type="range" id="lip-sync" min="-40" max="150" step="5" value="0" disabled>
<output id="lip-sync-val">0 ms</output><button type="button" id="lip-sync-reset" class="btn-compact" disabled>0 ms</button></div>
<p id="lip-sync-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="resampler">Digital audio resampler</label>
<select id="resampler" disabled><option value="best">Best sinc (default)</option>
<option value="medium">Medium sinc</option><option value="cubic">Cubic</option></select>
<p id="resampler-status" class="feedback" role="status"></p></div>
<div class="setting"><label for="analog-resampler">Analog audio resampler</label>
<select id="analog-resampler" disabled><option value="best">Best sinc (64 taps, default)</option>
<option value="medium">Medium sinc (32 taps)</option><option value="cubic">Cubic</option></select>
<p id="analog-resampler-status" class="feedback" role="status"></p></div>
<p class="hint">Resamplers save automatically. Changing the active live ADC resampler restarts that decoder.</p></section>
<section id="ethadc-section" hidden><h2>ETHADC stream</h2>
<form id="ethadc-form"><label class="check"><input type="checkbox" id="ethadc-enable">Enable live RF streaming</label>
<label for="ethadc-ip">Receiver IPv4 address</label>
<div class="control"><input id="ethadc-ip" type="text" spellcheck="false" autocomplete="off" placeholder="192.168.1.100">
<button id="ethadc-save" disabled>Apply</button></div></form>
<p id="ethadc-status" class="feedback" role="status"></p><p class="hint">Live ADC RF uses UDP port 5000.</p></section></div>
<section id="rf-diag-section" class="diag-full">
<details id="rf-diag-details"><summary class="diag-head"><h2>RF Diagnostics Workbench (Spectrum · Waveform · Vectorscope)</h2><span id="rf-diag-badge" class="preset-tag">Paused</span></summary>
<div class="diag-controls" style="margin-top:.75rem">
<button type="button" id="rf-diag-snap" class="btn-compact">Single Snapshot</button>
<button type="button" id="rf-diag-live" class="btn-compact">Start Live (2 Hz)</button>
<button type="button" id="rf-diag-ref" class="btn-compact" disabled>Hold Ref</button>
<button type="button" id="rf-diag-png" class="btn-compact" disabled>Save Scope PNG</button>
<span id="rf-diag-status" class="hint" style="margin:0">Paused — zero CPU &amp; zero RF capture overhead when closed.</span>
</div>
<div class="adc-bar-wrap" id="rf-adc-wrap" hidden>
<div class="adc-bar-head"><span>Domesday 10-bit ADC Headroom (0–1023)</span><span id="rf-adc-meta">—</span></div>
<div class="adc-track"><div class="adc-sweet" title="Recommended 55–85% full-scale RF swing"></div><div id="rf-adc-span" class="adc-span"></div></div>
<div id="rf-diag-advisor" class="scope-pills"></div>
</div>
<div class="diag-grid">
<div class="scope-box"><div class="scope-title"><span>RF Spectrum (0–18 MHz)</span><span id="sc-spec-meta">—</span></div>
<canvas id="cv-spectrum" class="scope-cv" width="420" height="185"></canvas>
<div class="scope-pills" id="sc-spec-pills"></div></div>
<div class="scope-box"><div class="scope-title"><span>Horizontal Line Waveform (IRE)</span><span id="sc-wave-meta">—</span></div>
<canvas id="cv-waveform" class="scope-cv" width="420" height="185"></canvas>
<div class="scope-pills" id="sc-wave-pills"></div></div>
<div class="scope-box"><div class="scope-title"><span>Chroma Vectorscope</span><span id="sc-vec-meta">—</span></div>
<canvas id="cv-vector" class="scope-cv-sq" width="240" height="240"></canvas>
<div class="scope-pills" id="sc-vec-pills"></div></div>
</div></details></section></div></main>
<script src="/app.js"></script></html>"""
JS = """let token, sourceDirty=false, savingSource=false, refreshVersion=0;
const el=id=>document.getElementById(id);
let ethadcDirty=false, ethadcBusy=false, ethadcVersion=0, ethadcError='';
const streamState={running:'Sending RF',start:'Starting', 'auto-restart':'Retrying',failed:'Sender failed',dead:'Stopped'};
function displayStream(s){
  el('ethadc-section').hidden=false;
  if(!ethadcDirty){el('ethadc-enable').checked=s.enabled;el('ethadc-ip').value=s.receiver;}
  el('ethadc-save').disabled=ethadcBusy||!token;
  const state=streamState[s.state]||s.state;
  el('ethadc-status').textContent=ethadcError||(s.enabled?state+' to '+s.receiver+':5000':(s.state==='dead'?'Off':state));
}
el('ethadc-form').addEventListener('input',()=>{ethadcDirty=true;ethadcError='';});
async function pollStream(){
  const version=ethadcVersion;
  try{if(!ethadcBusy){const r=await fetch('/api/ethadc',{cache:'no-store'});
    if(r.status===404)return;
    if(!r.ok)throw Error();
    const s=await r.json();if(version===ethadcVersion&&!ethadcBusy)displayStream(s);}}
  catch(e){if(version===ethadcVersion)el('ethadc-status').textContent='Sender status unavailable';}
  setTimeout(pollStream,2500);
}
el('ethadc-form').addEventListener('submit',async e=>{
  e.preventDefault();ethadcBusy=true;ethadcVersion++;ethadcError='';
  const fields=[el('ethadc-enable'),el('ethadc-ip'),el('ethadc-save')];
  fields.forEach(f=>f.disabled=true);
  try{const r=await fetch('/api/ethadc',{method:'POST',headers:{'Content-Type':'application/json','X-Endgame-Token':token},
    body:JSON.stringify({enabled:el('ethadc-enable').checked,receiver:el('ethadc-ip').value.trim()})});
    const s=await r.json();if(!r.ok)throw Error(s.error||'Could not apply stream settings');
    ethadcDirty=false;displayStream(s);}
  catch(e){ethadcError=e.message;el('ethadc-status').textContent=ethadcError;}
  finally{ethadcBusy=false;fields.forEach(f=>f.disabled=false);el('ethadc-save').disabled=!token;}
});
let correctionBusy=false, correctionRevision=0;
function showCorrection(state){
  el('correction-section').hidden=!state;
  const box=el('rf-correction');
  box.disabled=!state||!token||correctionBusy;
  if(!state)return;
  box.checked=Boolean(state.requested);
  el('correction-status').textContent=state.requested!==state.applied?'Switching at the next field boundary…':state.applied?'On':'Off';
}
el('rf-correction').addEventListener('change',async()=>{
  const box=el('rf-correction');
  correctionRevision++;correctionBusy=true;box.disabled=true;
  try{
    const r=await fetch('/api/rf-correction',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({enabled:box.checked})});
    if(!r.ok)throw Error();
    showCorrection(await r.json());
  }catch(e){box.checked=!box.checked;el('correction-status').textContent='Could not apply RF correction.';}
  finally{correctionRevision++;correctionBusy=false;box.disabled=!token;}
});
let dnrBusy=false, dnrRevision=0, lastIre0Auto=false, lastHealth=null;
let lastDnr=null, lastCti=null, lastDoc=null, lastRfEq=null, lastFmWb=null, lastPhase2=null;
let presetBusy=false;
const PRESETS={
  default:{label:'Default',dnr_y:1,dnr_c:2,dehalo:3,cti:2,doc_mode:1,rf_mtf:0,rf_eq:'auto',fm_wb:1,rfsic:1,yc_align:1,asym_iq:1,cfl:1,b5_wiener:1},
  noisy_clv:{label:'Noisy CLV',dnr_y:2,dnr_c:3,dehalo:3,cti:2,doc_mode:2,rf_mtf:1,rf_eq:'auto',fm_wb:0,rfsic:1,yc_align:1,asym_iq:1,cfl:1,b5_wiener:1},
  animation:{label:'Animation',dnr_y:1,dnr_c:2,dehalo:2,cti:3,doc_mode:1,rf_mtf:0,rf_eq:'auto',fm_wb:1,rfsic:1,yc_align:1,asym_iq:1,cfl:1,b5_wiener:1},
  raw:{label:'Pure Raw',dnr_y:0,dnr_c:0,dehalo:0,cti:0,doc_mode:0,rf_mtf:0,rf_eq:'off',fm_wb:1,rfsic:0,yc_align:0,asym_iq:0,cfl:0,b5_wiener:0}
};
const presetIds=['preset-default','preset-noisy_clv','preset-animation','preset-raw'];
function updatePresetHighlight(){
  const enabled=Boolean(lastDnr)&&Boolean(token)&&!presetBusy&&!dnrBusy&&!ctiBusy&&!docBusy&&!rfEqBusy&&!fmWbBusy&&!p2Busy;
  let matched=null;
  if(lastDnr){
    for(const [k,p] of Object.entries(PRESETS)){
      if(lastDnr.y_requested!==p.dnr_y||lastDnr.c_requested!==p.dnr_c||(lastDnr.dehalo_requested||0)!==p.dehalo||(lastDnr.rf_mtf_requested||0)!==p.rf_mtf)continue;
      if(lastCti&&lastCti.requested!==p.cti)continue;
      if(lastDoc&&lastDoc.requested!==p.doc_mode)continue;
      if(lastRfEq&&(lastRfEq.mode||'off')!==p.rf_eq)continue;
      if(lastFmWb&&lastFmWb.requested!==p.fm_wb)continue;
      if(lastPhase2&&((!isPalCore(activeCore)&&lastPhase2.rfsic!==p.rfsic)||lastPhase2.yc_align!==p.yc_align||lastPhase2.asym_iq!==p.asym_iq||lastPhase2.cfl!==p.cfl||lastPhase2.b5_wiener!==p.b5_wiener))continue;
      matched=k;break;
    }
  }
  for(const id of presetIds){
    const btn=el(id), key=btn.dataset.preset, on=key===matched;
    btn.disabled=!enabled;
    btn.classList.toggle('active',on);
    btn.setAttribute('aria-pressed',on?'true':'false');
  }
  el('preset-active').textContent=matched?PRESETS[matched].label:'Custom';
}
async function applyPreset(name){
  presetBusy=true;dnrRevision++;ctiRevision++;docRevision++;rfEqRevision++;fmWbRevision++;p2Revision++;
  updatePresetHighlight();
  el('preset-status').textContent='Applying '+PRESETS[name].label+'…';
  let res=null;
  try{
    const r=await fetch('/api/video-preset',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({preset:name})});
    if(!r.ok)throw Error();
    res=await r.json();
    el('preset-status').textContent=PRESETS[name].label+' preset applied.';
  }catch(e){el('preset-status').textContent='Could not apply picture preset.';}
  finally{
    presetBusy=false;dnrRevision++;ctiRevision++;docRevision++;rfEqRevision++;fmWbRevision++;p2Revision++;
    if(res){
      if(res.video_dnr)lastDnr=res.video_dnr;
      if(res.video_cti)lastCti=res.video_cti;
      if(res.video_doc)lastDoc=res.video_doc;
      if(res.video_rf_eq)lastRfEq=res.video_rf_eq;
      if(res.video_fm_wb)lastFmWb=res.video_fm_wb;
      if(res.video_phase2)lastPhase2=res.video_phase2;
    }
    showDnr(lastDnr);showCti(lastCti);showDoc(lastDoc);showRfEq(lastRfEq);showFmWb(lastFmWb);showPhase2(lastPhase2);
  }
}
for(const id of presetIds)el(id).addEventListener('click',()=>applyPreset(el(id).dataset.preset));
function updateIre0Status(){
  const st=el('ire0-status');
  if(!st||!lastDnr)return;
  const ireApp=lastDnr.ire0_applied||0;
  const floor=(lastHealth&&lastHealth.ped_valid)?`floor ${lastHealth.ped_min_ire.toFixed(2)} IRE`:'waiting for dark frame';
  if(lastIre0Auto){
    st.textContent=`Auto → ${ireApp?'0 IRE (Japan NTSC-J)':'7.5 IRE (US NTSC)'} · ${floor}`;
  }else{
    st.textContent=`${ireApp?'0 IRE (Japan NTSC-J)':'7.5 IRE (US NTSC)'}`+(lastHealth&&lastHealth.ped_valid?` · ${floor}`:'');
  }
}
function showDnr(state, ire0Auto){
  lastDnr=state;
  if(ire0Auto!==undefined)lastIre0Auto=Boolean(ire0Auto);
  el('dnr-section').hidden=!state;
  const sy=el('dnr-y'), sc=el('dnr-c'), sd=el('dnr-dehalo'), sm=el('dnr-rf-mtf'), si=el('dnr-ire0');
  sy.disabled=!state||!token||dnrBusy||presetBusy;
  sc.disabled=!state||!token||dnrBusy||presetBusy;
  sd.disabled=!state||!token||dnrBusy||presetBusy;
  sm.disabled=!state||!token||dnrBusy||presetBusy;
  si.disabled=!state||!token||dnrBusy||presetBusy||isPalCore(activeCore);
  if(!state){updatePresetHighlight();return;}
  sy.value=String(state.y_requested);
  sc.value=String(state.c_requested);
  sd.value=String(state.dehalo_requested||0);
  sm.value=String(state.rf_mtf_requested||0);
  si.value=isPalCore(activeCore)?'1':(lastIre0Auto?'auto':String(state.ire0_requested||0));
  const dhReq=state.dehalo_requested||0, dhApp=state.dehalo_applied||0;
  const mtfReq=state.rf_mtf_requested||0, mtfApp=state.rf_mtf_applied||0;
  const ireReq=state.ire0_requested||0, ireApp=state.ire0_applied||0;
  const pending=state.y_requested!==state.y_applied||state.c_requested!==state.c_applied||dhReq!==dhApp||mtfReq!==mtfApp||ireReq!==ireApp;
  const active=state.y_applied!==0||state.c_applied!==0||dhApp!==0||mtfApp!==0||ireApp!==0;
  el('dnr-status').textContent=pending?'Switching at the next field boundary…':active?'Active':'Off';
  updateIre0Status();
  updatePresetHighlight();
}
async function applyDnr(){
  const sy=el('dnr-y'), sc=el('dnr-c'), sd=el('dnr-dehalo'), sm=el('dnr-rf-mtf'), si=el('dnr-ire0');
  dnrRevision++;dnrBusy=true;el('preset-status').textContent='';sy.disabled=true;sc.disabled=true;sd.disabled=true;sm.disabled=true;si.disabled=true;
  try{
    const wantAuto=si.value==='auto';
    const payload={y_mode:Number(sy.value),c_mode:Number(sc.value),dehalo_mode:Number(sd.value),rf_mtf_mode:Number(sm.value)};
    if(!wantAuto)payload.ire0_mode=Number(si.value);
    if(wantAuto && !lastIre0Auto){
      const ra=await fetch('/api/video-ire0-auto',{method:'POST',
        headers:{'Content-Type':'application/json','X-Endgame-Token':token},
        body:JSON.stringify({enabled:true})});
      if(!ra.ok)throw Error();
      lastIre0Auto=true;
    }
    const r=await fetch('/api/video-dnr',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify(payload)});
    if(!r.ok)throw Error();
    showDnr(await r.json(),wantAuto);
  }catch(e){el('dnr-status').textContent='Could not apply picture cleanup.';}
  finally{dnrRevision++;dnrBusy=false;sy.disabled=!token;sc.disabled=!token;sd.disabled=!token;sm.disabled=!token;si.disabled=!token;updatePresetHighlight();}
}
el('dnr-y').addEventListener('change',applyDnr);
el('dnr-c').addEventListener('change',applyDnr);
el('dnr-dehalo').addEventListener('change',applyDnr);
el('dnr-rf-mtf').addEventListener('change',applyDnr);
el('dnr-ire0').addEventListener('change',applyDnr);
let ctiBusy=false, ctiRevision=0;
function showCti(state){
  lastCti=state;
  el('cti-setting').hidden=!state;
  const sel=el('dnr-cti');
  sel.disabled=!state||!token||ctiBusy||presetBusy;
  if(!state){updatePresetHighlight();return;}
  sel.value=String(state.requested);
  if(lastPhase2&&lastPhase2.cfl){
    const cflLbl=['Max (independent)','Low','Medium','High'][state.requested]||'Active';
    el('cti-status').textContent=state.requested!==state.applied?'Switching at the next field boundary…':'CfL '+cflLbl;
  }else{
    el('cti-status').textContent=state.requested!==state.applied?'Switching at the next field boundary…':state.applied!==0?'Active':'Off';
  }
  updatePresetHighlight();
}
el('dnr-cti').addEventListener('change',async()=>{
  const sel=el('dnr-cti');
  ctiRevision++;ctiBusy=true;el('preset-status').textContent='';sel.disabled=true;
  try{
    const r=await fetch('/api/video-cti',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({cti_mode:Number(sel.value)})});
    if(!r.ok)throw Error();
    showCti(await r.json());
  }catch(e){el('cti-status').textContent='Could not apply chroma edge setting.';}
  finally{ctiRevision++;ctiBusy=false;sel.disabled=!token;updatePresetHighlight();}
});
let docBusy=false, docRevision=0;
function showDoc(state){
  lastDoc=state;
  el('doc-setting').hidden=!state;
  const sel=el('dnr-doc');
  sel.disabled=!state||!token||docBusy||presetBusy;
  if(!state){updatePresetHighlight();return;}
  sel.value=String(state.requested);
  const lbl=['Off (Bypass)','Normal (3D + Spatial ELA)','Heavy Rot (Wide 3D + Shallow ELA)'];
  el('doc-status').textContent=state.requested!==state.applied?'Switching at the next field boundary…':(lbl[state.applied]||'Active');
  updatePresetHighlight();
}
el('dnr-doc').addEventListener('change',async()=>{
  const sel=el('dnr-doc');
  docRevision++;docBusy=true;el('preset-status').textContent='';sel.disabled=true;
  try{
    const r=await fetch('/api/video-doc',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({doc_mode:Number(sel.value)})});
    if(!r.ok)throw Error();
    showDoc(await r.json());
  }catch(e){el('doc-status').textContent='Could not apply dropout concealment mode.';}
  finally{docRevision++;docBusy=false;sel.disabled=!token;updatePresetHighlight();}
});
let rfEqBusy=false, rfEqRevision=0;
function showRfEq(state){
  lastRfEq=state;
  el('rf-eq-setting').hidden=!state;
  const sel=el('dnr-rf-eq');
  sel.disabled=!state||!token||rfEqBusy||presetBusy;
  if(!state){updatePresetHighlight();return;}
  sel.value=state.mode||'off';
  const tel=state.valid?` · ${state.rho_db.toFixed(1)} dB / ${state.dphi_deg.toFixed(1)}°`:' · Waiting for color burst';
  if(state.mode==='auto'){
    el('rf-eq-status').textContent=(state.applied?'Auto locked':'Auto active')+tel;
  }else{
    el('rf-eq-status').textContent='Bypass'+tel;
  }
  updatePresetHighlight();
}
el('dnr-rf-eq').addEventListener('change',async()=>{
  const sel=el('dnr-rf-eq');
  rfEqRevision++;rfEqBusy=true;el('preset-status').textContent='';sel.disabled=true;
  try{
    const r=await fetch('/api/video-rf-eq',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({mode:sel.value})});
    if(!r.ok)throw Error();
    showRfEq(await r.json());
  }catch(e){el('rf-eq-status').textContent='Could not apply RF dispersion EQ.';}
  finally{rfEqRevision++;rfEqBusy=false;sel.disabled=!token;updatePresetHighlight();}
});
let fmWbBusy=false, fmWbRevision=0;
function showFmWb(state){
  lastFmWb=state;
  el('fm-wb-setting').hidden=!state;
  const sel=el('dnr-fm-wb');
  sel.disabled=!state||!token||fmWbBusy||presetBusy;
  if(!state){updatePresetHighlight();return;}
  const isPal=isPalCore(activeCore);
  if(sel.options&&sel.options.length===2){
    sel.options[0].textContent=isPal?'Standard (5.0 MHz · PAL)':'Standard (4.6 MHz)';
    sel.options[1].textContent=isPal?'Wideband (5.8 MHz · PAL)':'Wideband (5.4 MHz · 430 TVL)';
  }
  sel.value=String(state.requested);
  el('fm-wb-status').textContent=state.requested!==state.applied?'Switching…':state.applied?(isPal?'5.8 MHz Wideband active':'5.4 MHz Wideband active'):(isPal?'5.0 MHz Standard':'4.6 MHz Standard');
  updatePresetHighlight();
}
el('dnr-fm-wb').addEventListener('change',async()=>{
  const sel=el('dnr-fm-wb');
  fmWbRevision++;fmWbBusy=true;el('preset-status').textContent='';sel.disabled=true;
  try{
    const r=await fetch('/api/video-fm-wb',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({fm_wb_mode:Number(sel.value)})});
    if(!r.ok)throw Error();
    showFmWb(await r.json());
  }catch(e){el('fm-wb-status').textContent='Could not apply FM bandwidth setting.';}
  finally{fmWbRevision++;fmWbBusy=false;sel.disabled=!token;updatePresetHighlight();}
});
let p2Busy=false, p2Revision=0;
const p2Ids=['p2-rfsic','p2-yc-align','p2-asym-iq','p2-cfl','p2-b5-wiener'];
function showPhase2(state){
  lastPhase2=state;
  const isPal=isPalCore(activeCore);
  el('phase2-setting').hidden=!state;
  for(const id of p2Ids)el(id).disabled=!state||!token||p2Busy||presetBusy||(id==='p2-rfsic'&&isPal);
  if(!state){updatePresetHighlight();return;}
  el('p2-rfsic').checked=isPal?false:Boolean(state.rfsic);
  el('p2-yc-align').checked=Boolean(state.yc_align);
  el('p2-asym-iq').checked=Boolean(state.asym_iq);
  el('p2-cfl').checked=Boolean(state.cfl);
  el('p2-b5-wiener').checked=Boolean(state.b5_wiener);
  const ycSign=state.yc_shift_px>=0?'+':'';
  const ycStr=`Y/C ${ycSign}${state.yc_shift_px.toFixed(2)} px${state.yc_locked?' (locked)':''}`;
  const b5Str=`Noise floor ${state.b5_noise_ire.toFixed(2)} IRE (s=${state.b5_slope})`;
  const carr=(state.carr_l_ok?'L':'')+(state.carr_l_ok&&state.carr_r_ok?'+':'')+(state.carr_r_ok?'R':'');
  const sicStr=isPal?'RF-SIC N/A (PAL)':(state.rfsic?(state.lms_locked?`RF-SIC locked (${carr||'—'})`:state.rfsic_active?`RF-SIC training (${carr||'—'})`:'RF-SIC waiting'):'RF-SIC off');
  el('phase2-status').textContent=`${ycStr} · ${b5Str} · ${sicStr}`;
  if(lastCti&&!ctiBusy&&!presetBusy)showCti(lastCti);
  updatePresetHighlight();
}
async function applyPhase2(){
  p2Revision++;p2Busy=true;el('preset-status').textContent='';for(const id of p2Ids)el(id).disabled=true;
  try{
    const r=await fetch('/api/video-phase2',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({
        rfsic:isPalCore(activeCore)?(lastPhase2?lastPhase2.rfsic:0):(el('p2-rfsic').checked?1:0),
        yc_align:el('p2-yc-align').checked?1:0,
        asym_iq:el('p2-asym-iq').checked?1:0,
        cfl:el('p2-cfl').checked?1:0,
        b5_wiener:el('p2-b5-wiener').checked?1:0
      })});
    if(!r.ok)throw Error();
    showPhase2(await r.json());
  }catch(e){el('phase2-status').textContent='Could not apply Advanced PQ settings.';}
  finally{p2Revision++;p2Busy=false;const isPal=isPalCore(activeCore);for(const id of p2Ids)el(id).disabled=!token||(id==='p2-rfsic'&&isPal);updatePresetHighlight();}
}
for(const id of p2Ids)el(id).addEventListener('change',applyPhase2);
const healthHist=[];
function drawSparkline(){
  const W=240, H=52, pad=5, n=healthHist.length;
  const peakNoise=Math.max(0,...healthHist.map(h=>h.noise??0));
  const peakRho=Math.max(0,...healthHist.map(h=>h.rho??0));
  const maxNoise=Math.max(2.0,Math.ceil(peakNoise*1.3*2)/2);
  const maxRho=Math.max(18.0,Math.ceil(peakRho*1.2/2)*2);
  const xAt=i=>n<=1?W-pad:pad+(i/(n-1))*(W-2*pad);
  const yAt=(v,mx)=>H-pad-(Math.min(Math.max(v,0),mx)/mx)*(H-2*pad);
  const nPts=[], rPts=[];
  for(let i=0;i<n;i++){
    const x=xAt(i);
    if(healthHist[i].noise!==null)nPts.push([x,yAt(healthHist[i].noise,maxNoise)]);
    if(healthHist[i].rho!==null)rPts.push([x,yAt(healthHist[i].rho,maxRho)]);
  }
  const fmt=pts=>pts.map(p=>p[0].toFixed(1)+','+p[1].toFixed(1)).join(' ');
  const nPoly=el('spark-noise'), nArea=el('spark-noise-area'), nDot=el('spark-noise-dot');
  const rPoly=el('spark-rho'), rDot=el('spark-rho-dot');
  if(nPts.length>=2){
    nPoly.setAttribute('points',fmt(nPts));
    nArea.setAttribute('points',`${nPts[0][0].toFixed(1)},${(H-pad).toFixed(1)} ${fmt(nPts)} ${nPts[nPts.length-1][0].toFixed(1)},${(H-pad).toFixed(1)}`);
  }else if(nPts.length===1){
    const y=nPts[0][1].toFixed(1);
    nPoly.setAttribute('points',`${pad},${y} ${W-pad},${y}`);
    nArea.setAttribute('points',`${pad},${H-pad} ${pad},${y} ${W-pad},${y} ${W-pad},${H-pad}`);
  }else{nPoly.setAttribute('points','');nArea.setAttribute('points','');}
  if(nPts.length){const last=nPts[nPts.length-1];nDot.setAttribute('cx',last[0].toFixed(1));nDot.setAttribute('cy',last[1].toFixed(1));}
  else{nDot.setAttribute('cx','-10');nDot.setAttribute('cy','-10');}
  if(rPts.length>=2){rPoly.setAttribute('points',fmt(rPts));}
  else if(rPts.length===1){const y=rPts[0][1].toFixed(1);rPoly.setAttribute('points',`${pad},${y} ${W-pad},${y}`);}
  else{rPoly.setAttribute('points','');}
  if(rPts.length){const last=rPts[rPts.length-1];rDot.setAttribute('cx',last[0].toFixed(1));rDot.setAttribute('cy',last[1].toFixed(1));}
  else{rDot.setAttribute('cx','-10');rDot.setAttribute('cy','-10');}
  el('h-range').textContent=`0–${maxNoise.toFixed(1)} IRE · 0–${maxRho.toFixed(0)} dB`;
}
function showSignalHealth(s){
  const eq=s.video_rf_eq, p2=s.video_phase2, vh=s.video_health, dh=s.disc_health, vd=s.video_doc;
  lastHealth=vh||null;
  el('health-section').hidden=!eq&&!p2&&!vh&&!vd;
  if(!eq&&!p2&&!vh&&!vd)return;
  const nVal=el('h-noise'), nSub=el('h-noise-sub');
  if(p2){
    const yOn=Boolean(s.video_dnr&&s.video_dnr.y_requested!==0);
    nVal.textContent=`${p2.b5_noise_ire.toFixed(2)} IRE`;
    nSub.textContent=!yOn?'Measured · Luma NR off':p2.b5_wiener?`Adaptive DNR · slope ${p2.b5_slope}`:'Fixed-floor Luma DNR';
    nSub.className='health-sub'+(p2.b5_noise_ire>2.5?' warn':(yOn&&p2.b5_wiener)?'':' muted');
  }else{nVal.textContent='—';nSub.textContent='Unavailable';nSub.className='health-sub muted';}
  const eVal=el('h-rfeq'), eSub=el('h-rfeq-sub');
  if(eq&&eq.valid){
    eVal.textContent=`${eq.rho_db.toFixed(1)} dB · ${eq.dphi_deg.toFixed(1)}°`;
    eSub.textContent=eq.mode==='auto'?(eq.applied?`Auto locked (${Math.round(eq.coherence*100)}% coh)`:'Auto tracking'):'Bypass';
    eSub.className='health-sub'+(eq.mode==='auto'?(eq.applied?'':' warn'):' muted');
  }else if(eq){
    eVal.textContent='No burst';
    eSub.textContent=eq.mode==='auto'?'Waiting for color burst':'Bypass';
    eSub.className='health-sub muted';
  }else{eVal.textContent='—';eSub.textContent='Unavailable';eSub.className='health-sub muted';}
  const yVal=el('h-yc'), ySub=el('h-yc-sub');
  if(p2){
    const sg=p2.yc_shift_px>=0?'+':'';
    yVal.textContent=`${sg}${p2.yc_shift_px.toFixed(2)} px`;
    ySub.textContent=!p2.yc_align?'Bypass':p2.yc_locked?'Locked':'Tracking';
    ySub.className='health-sub'+(!p2.yc_align?' muted':p2.yc_locked?'':' warn');
  }else{yVal.textContent='—';ySub.textContent='Unavailable';ySub.className='health-sub muted';}
  const rVal=el('h-rfsic'), rSub=el('h-rfsic-sub');
  if(isPalCore(activeCore)){
    rVal.textContent='N/A (PAL)';rSub.textContent='NTSC-only · PAL >67 dB stopband';rSub.className='health-sub muted';
  }else if(p2){
    const carr=(p2.carr_l_ok?'L':'')+(p2.carr_l_ok&&p2.carr_r_ok?'+':'')+(p2.carr_r_ok?'R':'');
    if(!p2.rfsic){rVal.textContent='Off';rSub.textContent='Bypass';rSub.className='health-sub muted';}
    else if(p2.lms_locked){rVal.textContent=`Locked (${carr||'—'})`;rSub.textContent=`L ${p2.wl_mag_ire.toFixed(1)} · R ${p2.wr_mag_ire.toFixed(1)} IRE`;rSub.className='health-sub';}
    else if(p2.rfsic_active){rVal.textContent=`Training (${carr||'—'})`;rSub.textContent='Converging';rSub.className='health-sub warn';}
    else{rVal.textContent='Waiting';rSub.textContent='No FM carriers';rSub.className='health-sub muted';}
  }else{rVal.textContent='—';rSub.textContent='Unavailable';rSub.className='health-sub muted';}
  healthHist.push({noise:p2?p2.b5_noise_ire:null,rho:(eq&&eq.valid)?Math.abs(eq.rho_db):null});
  if(healthHist.length>30)healthHist.shift();
  drawSparkline();
  const doCard=el('h-do-card'), pedCard=el('h-ped-card'), repBar=el('health-report-bar');
  if(vh||dh){
    doCard.hidden=false;
    const dVal=el('h-do'), dSub=el('h-do-sub');
    if(dh&&dh.samples>0){
      dVal.textContent=`${dh.dropouts_per_sec.toFixed(1)}/s · ${dh.total_dropouts} total`;
      const sev=vh?vh.do_sev:dh.dropout_severity;
      dSub.textContent=`${dh.grade} · peak ${dh.peak_dropouts_per_sec.toFixed(1)}/s · sev ${sev}/15`;
      dSub.className='health-sub'+(dh.dropouts_per_sec>10||sev>=4?' warn':'');
    }else if(vh){
      dVal.textContent=`${vh.do_runs} runs`;
      dSub.textContent=`Severity ${vh.do_sev}/15`;
      dSub.className='health-sub muted';
    }
  }else{doCard.hidden=true;}
  const docCard=el('h-doc-card');
  if(vd){
    docCard.hidden=false;
    const rVal=el('h-doc'), rSub=el('h-doc-sub');
    const modeName=['Off','Normal','Heavy Rot'][vd.applied]||'Normal';
    if(vd.applied===0){
      rVal.textContent='Bypass (Off)';
      rSub.textContent='3D + Spatial ELA disabled';
      rSub.className='health-sub muted';
    }else if(dh&&dh.samples>0){
      const tp=Number(dh.doc_temp_px_per_sec||0), sp=Number(dh.doc_spat_px_per_sec||0);
      rVal.textContent=`${Math.round(tp)} T · ${Math.round(sp)} S px/s`;
      const pct=(dh.doc_temp_pct!==null&&dh.doc_temp_pct!==undefined)?`${dh.doc_temp_pct.toFixed(0)}% 3D`:'0 rescued';
      const tot=(dh.doc_total_temp_px||0)+(dh.doc_total_spat_px||0);
      rSub.textContent=`${modeName} · ${pct} · ${tot} px total`;
      rSub.className='health-sub'+(sp>500?' warn':tot>0?'':' muted');
    }else{
      rVal.textContent=`${vd.temp_units*16} T · ${vd.spat_units*16} S px`;
      rSub.textContent=`${modeName} · Collecting…`;
      rSub.className='health-sub muted';
    }
  }else{docCard.hidden=true;}
  if(vh){
    pedCard.hidden=false;
    const pVal=el('h-ped'), pSub=el('h-ped-sub');
    pVal.textContent=(vh.ped_valid?`${vh.ped_min_ire.toFixed(2)} IRE`:'No dark ref')+` · ${vh.avi_label}`;
    const ireApp=vh.auto_ire0?vh.auto_ire0.applied_ire0:(lastDnr?lastDnr.ire0_applied:0);
    pSub.textContent=isPalCore(activeCore)?'0 IRE (PAL standard)':(vh.ire0_auto?`Auto → ${ireApp?'0 IRE NTSC-J':'7.5 IRE US'}`:`Manual ${ireApp?'0 IRE NTSC-J':'7.5 IRE US'}`);
    pSub.className='health-sub'+(vh.ped_valid?'':' muted');
    updateIre0Status();
  }else{pedCard.hidden=true;}
  if(dh){
    repBar.hidden=false;
    el('reset-health').disabled=!token;
    el('health-log-meta').textContent=dh.samples?`${Math.round(dh.duration_s)}s · ${dh.chapters_logged} ch · ${dh.grade}`:'Collecting…';
  }else{repBar.hidden=true;}
}
el('reset-health').addEventListener('click',async()=>{
  const btn=el('reset-health');btn.disabled=true;
  try{
    const r=await fetch('/api/disc-health/reset',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},body:'{}'});
    if(r.ok)await refresh();
  }catch(e){}
  finally{btn.disabled=!token;}
});
let changingRate=false;
function showVideo(rate){const wrap=el('rate-setting');wrap.hidden=!rate;if(!rate){el('video-rate').disabled=true;return;}el('video-rate').disabled=changingRate||!token;
el('video-rate').value=String(rate.requested);
el('video-status').textContent=rate.requested===rate.applied?'Active':'Waiting for the RF source to stop.';}
el('video-rate').addEventListener('change',async()=>{
changingRate=true;el('video-rate').disabled=true;
try{const r=await fetch('/api/video-rate',{method:'POST',headers:{'Content-Type':'application/json','X-Endgame-Token':token},
body:JSON.stringify({field_rate:Number(el('video-rate').value)})});if(!r.ok)throw Error();showVideo(await r.json());}
catch(e){el('video-status').textContent='Could not set the HDMI frame rate.';}
finally{changingRate=false;el('video-rate').disabled=!token;}});
function showCpu(values){
  const grid=el('cpu-grid');
  const rows=Object.entries(values||{}).map(([core,percent])=>{
    const row=document.createElement('div');row.className='cpu-row';
    const label=document.createElement('span');label.textContent='CPU '+core;
    const bar=document.createElement('meter');bar.max=100;bar.value=percent??0;
    bar.setAttribute('aria-label',label.textContent);bar.style.visibility=percent===null?'hidden':'visible';
    const value=document.createElement('output');value.textContent=percent===null?'—':percent+'%';
    row.append(label,bar,value);return row;
  });
  grid.replaceChildren(...(rows.length?rows:['CPU readings unavailable']));
}
const resamplerNames={best:'Best sinc',medium:'Medium sinc',cubic:'Cubic'};
function resamplerControl(id,setting,activeSetting,source){
  const select=el(id),status=el(id+'-status');
  let revision=0,busy=false,error='';
  select.addEventListener('change',async()=>{
    ++revision;busy=true;error='';select.disabled=true;
    try{
      const r=await fetch('/api/resampler',{method:'POST',headers:{'Content-Type':'application/json','X-Endgame-Token':token},
        body:JSON.stringify({[setting]:select.value})});
      if(!r.ok)throw Error();
    }catch(e){error='Could not save the '+source+' resampler.';}
    finally{busy=false;select.disabled=false;}
    await refresh();
  });
  return {revision:()=>revision,show(s,version){
    if(busy || revision!==version)return;
    select.disabled=Boolean(s.ethadc_cubic);select.value=s.ethadc_cubic?'cubic':s[setting];
    const active=s[activeSetting];
    const saved=resamplerNames[s[setting]];
    if(s.ethadc_cubic){
      status.textContent=(active&&active!=='cubic'?resamplerNames[active]+' is still active. ':'')+
        'ETHADC selects Cubic. Your saved choice is '+saved+'.';
      return;
    }
    status.textContent=error || (active===s[setting]?saved+' is active.':
      (active?resamplerNames[active]+' is active. ':'')+saved+' saved for the next '+
      (source==='analog'?'live ADC analog':'digital')+' decoder start.');
  }};
}
const controls=[resamplerControl('resampler','resampler','active_resampler','digital'),
                resamplerControl('analog-resampler','analog_resampler','active_analog_resampler','analog')];
let ac3OutBusy=false, ac3OutRevision=0, ac3OutError='';
el('ac3-output').addEventListener('change',async()=>{
  const sel=el('ac3-output');
  ac3OutRevision++;ac3OutBusy=true;ac3OutError='';sel.disabled=true;
  try{
    const r=await fetch('/api/ac3-output',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({ac3_output:sel.value})});
    if(!r.ok)throw Error();
  }catch(e){ac3OutError='Could not save AC-3 output mode.';}
  finally{ac3OutBusy=false;sel.disabled=!token;}
  await refresh();
});
function showAc3Output(s,rev){
  if(ac3OutBusy||rev!==ac3OutRevision)return;
  const sel=el('ac3-output'), st=el('ac3-output-status');
  const hw=s.audio_mode;
  sel.disabled=!token;
  sel.options[1].disabled=!hw;
  sel.value=s.ac3_output||'stereo';
  if(ac3OutError){st.textContent=ac3OutError;return;}
  if(!hw){st.textContent='2.0 Stereo PCM (5.1 bitstream requires 48 kHz HDMI fabric).';return;}
  const modeStr=hw.applied===3?'48 kHz IEC 61937 AC-3 active':hw.applied===2?'44.1 kHz IEC 61937 DTS active':hw.busy?'Switching HDMI audio mode…':'44.1 kHz LPCM active';
  st.textContent=(s.ac3_output==='bitstream'?'5.1 Bitstream selected':'2.0 Stereo PCM selected')+' · '+modeStr+'.';
}
let dtsOutBusy=false, dtsOutRevision=0, dtsOutError='';
el('dts-output').addEventListener('change',async()=>{
  const sel=el('dts-output');
  dtsOutRevision++;dtsOutBusy=true;dtsOutError='';sel.disabled=true;
  try{
    const r=await fetch('/api/dts-output',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({dts_output:sel.value})});
    if(!r.ok)throw Error();
  }catch(e){dtsOutError='Could not save DTS output mode.';}
  finally{dtsOutBusy=false;sel.disabled=!token;}
  await refresh();
});
function showDtsOutput(s,rev){
  if(dtsOutBusy||rev!==dtsOutRevision)return;
  const sel=el('dts-output'), st=el('dts-output-status');
  const hw=s.audio_mode;
  sel.disabled=!token;
  sel.options[1].disabled=!hw;
  sel.value=s.dts_output||'stereo';
  if(dtsOutError){st.textContent=dtsOutError;return;}
  if(!hw){st.textContent='2.0 Stereo PCM (5.1 bitstream requires IEC 61937 HDMI fabric).';return;}
  const modeStr=hw.applied===2?'44.1 kHz IEC 61937 DTS active':hw.applied===3?'48 kHz IEC 61937 AC-3 active':hw.busy?'Switching HDMI audio mode…':'44.1 kHz LPCM active';
  st.textContent=(s.dts_output==='bitstream'?'5.1 Bitstream selected':'2.0 Stereo PCM selected')+' · '+modeStr+'.';
}
let cxBusy=false, cxRevision=0, cxError='';
el('analog-cx').addEventListener('change',async()=>{
  const sel=el('analog-cx');
  cxRevision++;cxBusy=true;cxError='';sel.disabled=true;
  try{
    const r=await fetch('/api/analog-cx',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({analog_cx:sel.value})});
    if(!r.ok)throw Error();
  }catch(e){cxError='Could not save Analog CX setting.';}
  finally{cxBusy=false;sel.disabled=!token;}
  await refresh();
});
function showAnalogCx(s,rev){
  if(cxBusy||rev!==cxRevision)return;
  const sel=el('analog-cx'), st=el('analog-cx-status');
  sel.disabled=!token;
  sel.value=s.analog_cx||'auto';
  if(cxError){st.textContent=cxError;return;}
  const vbiCx=s.vbi&&s.vbi.cx!==null?(s.vbi.cx?'VBI CX On':'VBI CX Off'):'No VBI CX flag';
  st.textContent=sel.value==='auto'?'Auto · '+vbiCx+'.':sel.value==='on'?'Forced On (14 dB CX expander).':'Off.';
}
let chBusy=false, chRevision=0, chError='';
el('analog-channel').addEventListener('change',async()=>{
  const sel=el('analog-channel');
  chRevision++;chBusy=true;chError='';sel.disabled=true;
  try{
    const r=await fetch('/api/analog-channel',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({analog_channel:sel.value})});
    if(!r.ok)throw Error();
  }catch(e){chError='Could not save analog channel routing.';}
  finally{chBusy=false;sel.disabled=!token;}
  await refresh();
});
function showAnalogChannel(s,rev){
  if(chBusy||rev!==chRevision)return;
  const sel=el('analog-channel'), st=el('analog-channel-status');
  sel.disabled=!token;
  sel.value=s.analog_channel||'stereo';
  if(chError){st.textContent=chError;return;}
  st.textContent=sel.value==='left'?'Left channel (Ch 1) mirrored to both speakers (live).':sel.value==='right'?'Right channel (Ch 2) mirrored to both speakers (live).':'Stereo (Ch 1 + Ch 2).';
}
let lsBusy=false, lsRevision=0, lsError='', lsDragging=false;
async function applyLipSync(ms){
  lsRevision++;lsBusy=true;lsError='';
  el('lip-sync-status').textContent='Applying '+(ms>=0?'+':'')+ms+' ms…';
  try{
    const r=await fetch('/api/lip-sync',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({lip_sync_ms:ms})});
    if(!r.ok)throw Error();
  }catch(e){lsError='Could not save lip-sync delay.';}
  finally{lsBusy=false;}
  await refresh();
}
el('lip-sync').addEventListener('input',()=>{
  lsDragging=true;
  const v=Number(el('lip-sync').value);
  el('lip-sync-val').textContent=(v>0?'+':'')+v+' ms';
});
el('lip-sync').addEventListener('change',()=>{lsDragging=false;applyLipSync(Number(el('lip-sync').value));});
el('lip-sync-reset').addEventListener('click',()=>{el('lip-sync').value='0';el('lip-sync-val').textContent='0 ms';applyLipSync(0);});
function showLipSync(s,rev){
  if(lsBusy||lsDragging||rev!==lsRevision)return;
  const rng=el('lip-sync'), rst=el('lip-sync-reset'), st=el('lip-sync-status');
  const ms=Number(s.lip_sync_ms||0);
  rng.disabled=!token;rst.disabled=!token||ms===0;
  rng.value=String(ms);el('lip-sync-val').textContent=(ms>0?'+':'')+ms+' ms';
  if(lsError){st.textContent=lsError;return;}
  st.textContent=ms===0?'Default A/V sync (0 ms).':'Audio shifted '+(ms>0?'+'+ms+' ms later':ms+' ms earlier')+' (live).';
}
let zoomBusy=false, zoomRevision=0, zoomError='', zoomDragging=false;
let activeCore='ntsc', coreBusy=false, coreRevision=0, coreError='', rebootWaitingTarget='', coreDraft='', coreLiveSupported=false, coreLiveFastPoll=null;
function isPalCore(n){return n==='pal'||n==='pal_direct576'||(typeof n==='string'&&n.startsWith('pal_'));}
function applyCoreLabels(){
  const isPal=isPalCore(activeCore);
  const pref=el('preference');
  if(pref&&pref.options&&pref.options.length>=1){
    pref.options[0].textContent=isPal?'Auto (DTS / Digital / Analog)':'Auto (AC-3 / DTS / Digital / Analog)';
  }
  const wLbl=el('wss-check-label');
  if(wLbl)wLbl.textContent=isPal?'Auto-detect 16:9 Anamorphic (Line 23 WSS)':'Auto-detect 16:9 Squeeze LD (Line 20 WSS)';
  const ireSt=el('ire0-status');
  if(isPal&&ireSt){ireSt.textContent='PAL uses fixed 0 IRE black level (no 7.5 IRE setup).';}
}
function showCore(c){
  const sec=el('core-section');
  if(!c||!Array.isArray(c.installed)||(c.installed.length<=1&&!c.pending_reboot&&c.active==='ntsc'&&!rebootWaitingTarget&&!c.switching)){sec.hidden=true;activeCore=(c&&c.active)||'ntsc';applyCoreLabels();return;}
  sec.hidden=false;
  const prevActive=activeCore;
  activeCore=c.active||'ntsc';
  applyCoreLabels();
  if(rebootWaitingTarget&&c.active===rebootWaitingTarget){rebootWaitingTarget='';coreError='';}
  if(c.switching&&!coreLiveFastPoll){coreLiveFastPoll=setInterval(refresh,500);}
  else if(!c.switching&&coreLiveFastPoll){clearInterval(coreLiveFastPoll);coreLiveFastPoll=null;}
  if(prevActive!==activeCore&&!c.switching){coreDraft='';}
  el('core-active-tag').textContent=c.switching?('Switching → '+(c.switching_target||'')+'…'):(c.active_label||c.active);
  const sel=el('core-select'), list=Array.isArray(c.cores)?c.cores:[];
  const sig=list.map(x=>x.name+':'+(x.label||x.name)).join('|');
  if(sel.dataset.sig!==sig){
    sel.dataset.sig=sig;
    sel.innerHTML='';
    for(const item of list){
      const o=document.createElement('option');
      o.value=item.name;o.textContent=item.label||item.name;
      sel.appendChild(o);
    }
  }
  const liveOk=Boolean(c.live_switch_supported);
  coreLiveSupported=liveOk;
  const desiredVal=coreDraft||(c.switching&&c.switching_target)||c.selected||c.active;
  sel.value=list.some(x=>x.name===desiredVal)?desiredVal:activeCore;
  sel.disabled=!token||coreBusy||Boolean(c.switching)||Boolean(rebootWaitingTarget);
  const chosen=list.find(x=>x.name===sel.value);
  el('core-summary').textContent=(chosen&&chosen.summary)||'';
  const wantDiff=sel.value&&sel.value!==activeCore;
  const sWrap=el('core-switch-wrap'), sBtn=el('core-switch-btn'), sMsg=el('core-switch-msg');
  const rWrap=el('core-reboot-wrap'), rBtn=el('core-reboot-btn');
  const needReboot=Boolean(rebootWaitingTarget)||Boolean(c.reboot_required)||(!liveOk&&Boolean(c.pending_reboot));
  sWrap.hidden=!(liveOk&&!needReboot&&(wantDiff||Boolean(c.switching)));
  sBtn.disabled=!token||coreBusy||Boolean(c.switching)||!wantDiff;
  sBtn.textContent=c.switching?'Switching live…':'Switch core (~3 s)';
  sMsg.textContent=c.switching?(c.switching_step||'Reconfiguring FPGA fabric…'):(wantDiff?('Live switch to '+(chosen&&chosen.label||sel.value)+' without rebooting (~3 s).'):'');
  rWrap.hidden=!needReboot;
  rBtn.disabled=!token||coreBusy||Boolean(c.switching)||Boolean(rebootWaitingTarget);
  if(rebootWaitingTarget){
    el('core-reboot-msg').textContent='Rebooting DE25-Nano (~20 s)… waiting for '+rebootWaitingTarget+' core to come online.';
  }else if(needReboot){
    el('core-reboot-msg').textContent=c.switch_error?(c.switch_error+' Cold reboot required.'):('Armed '+(c.selected_label||c.selected)+' for next cold boot. Active core remains '+(c.active_label||c.active)+' until reboot.');
  }
  const aWrap=el('core-auto-wrap'), aChk=el('core-auto-std'), aSt=el('core-auto-status');
  aWrap.hidden=!(c.dual_standard_installed&&liveOk);
  if(!aWrap.hidden){
    aChk.checked=Boolean(c.auto_detect_standard);
    aChk.disabled=!token||coreBusy||Boolean(c.switching)||Boolean(rebootWaitingTarget);
    const prefN=c.preferred_ntsc_core==='direct480'?'Direct 480p/480i':'NTSC 720p HD';
    let aTxt='NTSC target: '+prefN+'. ';
    if(!c.auto_detect_standard){aTxt+='Auto-detection paused.';}
    else if(c.last_detected_standard){
      const p=c.last_probe;
      aTxt+='Detected: '+c.last_detected_standard.toUpperCase()+(p&&p.f_p5_mhz?(' ('+p.f_p5_mhz.toFixed(2)+' MHz sync)'):'')+'.';
    }else{aTxt+='Watching for NTSC / PAL disc changes.';}
    if(c.last_auto_message){aTxt+=' '+c.last_auto_message+'.';}
    aSt.textContent=aTxt;
  }
  const stErr=coreError||c.switch_error||'';
  el('core-status').textContent=stErr||(c.switching?(c.switching_step||'Switching FPGA core…'):(rebootWaitingTarget?'Reconnecting automatically…':(wantDiff?'':'Active FPGA core: '+(c.active_label||c.active)+'.')));
}
el('core-select').addEventListener('change',async()=>{
  const want=el('core-select').value;
  coreDraft=want;coreError='';
  // If live switch is available, wait for the confirmation button so mobile taps never interrupt playback;
  // otherwise arm immediately for cold boot as before.
  if(!coreLiveSupported){
    coreRevision++;coreBusy=true;
    el('core-select').disabled=true;el('core-status').textContent='Verifying SHA-256 & arming FPGA core…';
    try{
      const r=await fetch('/api/fpga-core',{method:'POST',
        headers:{'Content-Type':'application/json','X-Endgame-Token':token},
        body:JSON.stringify({core:want})});
      const body=await r.json().catch(()=>({}));
      if(!r.ok)throw Error(body.error||'Could not select FPGA core.');
      coreDraft='';showCore(body);
    }catch(e){coreError=e.message||'Could not select FPGA core.';el('core-status').textContent=coreError;}
    finally{coreRevision++;coreBusy=false;el('core-select').disabled=!token||Boolean(rebootWaitingTarget);}
    return;
  }
  refresh();
});
el('core-switch-btn').addEventListener('click',async()=>{
  const want=el('core-select').value;
  if(!want||want===activeCore)return;
  coreRevision++;coreBusy=true;coreError='';
  el('core-switch-btn').disabled=true;el('core-select').disabled=true;
  el('core-status').textContent='Starting live FPGA switch to '+want+'…';
  try{
    const r=await fetch('/api/fpga-core',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({core:want,apply:'live'})});
    const body=await r.json().catch(()=>({}));
    if(!r.ok)throw Error(body.error||'Could not start live FPGA switch.');
    coreDraft='';showCore(body);
    setTimeout(refresh,400);
  }catch(e){coreError=e.message||'Could not switch FPGA core.';el('core-status').textContent=coreError;refresh();}
  finally{coreRevision++;coreBusy=false;}
});
el('core-auto-std').addEventListener('change',async()=>{
  const want=el('core-auto-std').checked;
  coreRevision++;coreBusy=true;coreError='';el('core-auto-std').disabled=true;
  try{
    const r=await fetch('/api/fpga-auto-standard',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({auto_detect_standard:want})});
    const body=await r.json().catch(()=>({}));
    if(!r.ok)throw Error(body.error||'Could not update auto-detect setting.');
    showCore(body);
  }catch(e){coreError=e.message||'Could not update auto-detect setting.';el('core-status').textContent=coreError;}
  finally{coreRevision++;coreBusy=false;el('core-auto-std').disabled=!token;}
});
el('core-reboot-btn').addEventListener('click',async()=>{
  if(!confirm('Reboot DE25-Nano now to load the selected FPGA core?'))return;
  coreRevision++;coreBusy=true;coreError='';
  el('core-reboot-btn').disabled=true;el('core-select').disabled=true;
  try{
    const r=await fetch('/api/reboot',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:'{}'});
    const body=await r.json().catch(()=>({}));
    if(!r.ok)throw Error(body.error||'Reboot declined.');
    rebootWaitingTarget=body.selected||el('core-select').value;
    el('core-reboot-msg').textContent='Rebooting DE25-Nano (~20 s)… page will reconnect automatically.';
    el('core-status').textContent='Device is rebooting into '+(body.selected_label||rebootWaitingTarget)+'…';
  }catch(e){coreError=e.message||'Could not start reboot.';el('core-status').textContent=coreError;el('core-reboot-btn').disabled=!token;}
  finally{coreRevision++;coreBusy=false;}
});
async function applyDirect480(){
  zoomRevision++;zoomBusy=true;zoomError='';
  const scan=Number(el('d480-scan').value), hmode=Number(el('d480-hmode').value), aspect=Number(el('d480-aspect').value);
  for(const id of ['d480-scan','d480-hmode','d480-aspect'])el(id).disabled=true;
  el('zoom-status').textContent='Applying at next VBLANK…';
  try{
    const r=await fetch('/api/direct480',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({scan,hmode,aspect})});
    if(!r.ok)throw Error();
    showZoom(await r.json());
  }catch(e){zoomError='Could not apply Direct 480 output settings.';el('zoom-status').textContent=zoomError;}
  finally{zoomRevision++;zoomBusy=false;for(const id of ['d480-scan','d480-hmode','d480-aspect'])el(id).disabled=!token;}
}
for(const id of ['d480-scan','d480-hmode','d480-aspect'])el(id).addEventListener('change',applyDirect480);
async function applyPalOutput(fields){
  zoomRevision++;zoomBusy=true;zoomError='';
  for(const id of ['pal-output','pal-sd-hmode','pal-sd-aspect'])el(id).disabled=true;
  el('zoom-status').textContent='Switching PAL HDMI output…';
  try{
    const r=await fetch('/api/pal-output',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify(fields)});
    if(!r.ok)throw Error();
    showZoom(await r.json());
  }catch(e){zoomError='Could not switch PAL HDMI output.';el('zoom-status').textContent=zoomError;}
  finally{zoomRevision++;zoomBusy=false;for(const id of ['pal-output','pal-sd-hmode','pal-sd-aspect'])el(id).disabled=!token;}
}
el('pal-output').addEventListener('change',()=>applyPalOutput({output:el('pal-output').value}));
el('pal-sd-hmode').addEventListener('change',()=>applyPalOutput({output:el('pal-output').value,hmode:Number(el('pal-sd-hmode').value)}));
el('pal-sd-aspect').addEventListener('change',()=>applyPalOutput({output:el('pal-output').value,aspect:Number(el('pal-sd-aspect').value)}));
async function applyZoom(mode,vshift){
  zoomRevision++;zoomBusy=true;zoomError='';
  const isPal=isPalCore(activeCore), vMax=isPal?72:120, vDef=isPal?36:60, vStep=isPal?2:1;
  const vstart=Math.max(0,Math.min(vMax,vDef+Math.round(vshift/vStep)));
  el('zoom-status').textContent='Applying at next frame…';
  try{
    const r=await fetch('/api/video-zoom',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({mode,vstart})});
    if(!r.ok)throw Error();
    showZoom(await r.json());
  }catch(e){zoomError='Could not apply display zoom.';el('zoom-status').textContent=zoomError;}
  finally{zoomRevision++;zoomBusy=false;el('video-zoom').disabled=!token;el('zoom-vshift').disabled=!token;el('zoom-vshift-reset').disabled=!token;}
}
el('video-zoom').addEventListener('change',()=>{
  const mode=Number(el('video-zoom').value);
  el('zoom-pan-wrap').hidden=(mode!==1);
  applyZoom(mode,Number(el('zoom-vshift').value));
});
el('zoom-vshift').addEventListener('input',()=>{
  zoomDragging=true;
  const sh=Number(el('zoom-vshift').value);
  el('zoom-vshift-val').textContent=(sh>0?'+':'')+sh+' ln';
});
el('zoom-vshift').addEventListener('change',()=>{zoomDragging=false;applyZoom(Number(el('video-zoom').value),Number(el('zoom-vshift').value));});
el('zoom-vshift-reset').addEventListener('click',()=>{el('zoom-vshift').value='0';el('zoom-vshift-val').textContent='0 ln';applyZoom(Number(el('video-zoom').value),0);});
function showZoom(z){
  const wrap=el('zoom-setting');
  if(!z){wrap.hidden=true;return;}
  wrap.hidden=false;
  const st=el('zoom-status'), isD480=(activeCore==='direct480'), isPal=isPalCore(activeCore);
  const palSdReq=isPal&&z.vstart_requested>=96, palSdApp=isPal&&z.vstart_applied>=96;
  const isSdUi=isD480||palSdReq;
  el('pal-output-wrap').hidden=!isPal;
  el('zoom-720-wrap').hidden=isSdUi;
  el('direct480-wrap').hidden=!isD480;
  el('pal-sd-wrap').hidden=!palSdReq;
  const emOpts=el('video-edge-mask').options;
  if(emOpts&&emOpts.length===4){
    emOpts[1].textContent=isSdUi?'Subtle (4V / 6H px)':'Subtle (6V / 8H px)';
    emOpts[2].textContent=isSdUi?'Standard (8V / 12H px)':'Standard (12V / 16H px)';
    emOpts[3].textContent=isSdUi?'Wide (12V / 18H px)':'Wide (18V / 24H px)';
  }
  if(isD480){
    const scReq=z.vstart_requested&1, hmReq=(z.vstart_requested>>1)&1, asReq=(z.mode_requested===2)?2:0;
    const scApp=z.vstart_applied&1,   hmApp=(z.vstart_applied>>1)&1,   asApp=(z.mode_applied===2)?2:0;
    el('d480-scan').value=String(scReq);
    el('d480-hmode').value=String(hmReq);
    el('d480-aspect').value=String(asReq);
    for(const id of ['d480-scan','d480-hmode','d480-aspect'])el(id).disabled=!token||zoomBusy;
    if(zoomError){st.textContent=zoomError;return;}
    const pend=z.mode_requested!==z.mode_applied||(z.vstart_requested&3)!==(z.vstart_applied&3);
    const vic=scApp?(asApp===2?'1440×480i · 16:9 VIC 7':'1440×480i · 4:3 VIC 6'):(asApp===2?'720×480p · 16:9 VIC 3':'720×480p · 4:3 VIC 2');
    const hmTxt=hmApp?'1:1 Raw 4fsc':'Rec.601 13.5 MHz';
    st.textContent=pend?'Switching at next VBLANK…':(vic+' · '+hmTxt+' @ 27.000 MHz');
    return;
  }
  if(isPal){
    const outReq=palSdReq?((z.vstart_requested&1)?'576i':'576p'):'720p';
    el('pal-output').value=outReq;
    el('pal-output').disabled=!token||zoomBusy;
    if(palSdReq){
      const hmReq=(z.vstart_requested>>1)&1, asReq=(z.mode_requested===2)?2:0;
      const scApp=z.vstart_applied&1, hmApp=(z.vstart_applied>>1)&1, asApp=(z.mode_applied===2)?2:0;
      el('pal-sd-hmode').value=String(hmReq);
      el('pal-sd-aspect').value=String(asReq);
      el('pal-sd-hmode').disabled=!token||zoomBusy;
      el('pal-sd-aspect').disabled=!token||zoomBusy;
      if(zoomError){st.textContent=zoomError;return;}
      const pend=z.mode_requested!==z.mode_applied||z.vstart_requested!==z.vstart_applied||!palSdApp;
      const vic=scApp?(asApp===2?'1440×576i50 · 16:9 VIC 22':'1440×576i50 · 4:3 VIC 21'):(asApp===2?'720×576p50 · 16:9 VIC 18':'720×576p50 · 4:3 VIC 17');
      const hmTxt=hmApp?'1:1 Raw 4fsc':'Rec.601 13.5 MHz';
      st.textContent=pend?'Switching at next VBLANK…':(vic+' · '+hmTxt+' @ 27.000 MHz');
      return;
    }
  }
  const sel=el('video-zoom'), rng=el('zoom-vshift'), rst=el('zoom-vshift-reset');
  const vMax=Number(z.vstart_max??(isPal?72:120)), vDef=Number(z.vstart_default??(isPal?36:60)), vStep=Number(z.vstart_step_lines??(isPal?2:1));
  rng.min=String(-(vDef*vStep));rng.max=String((vMax-vDef)*vStep);rng.step='2';
  sel.disabled=!token||zoomBusy;rng.disabled=!token||zoomBusy;
  sel.value=String(z.mode_requested);
  const sh=(z.vstart_requested-vDef)*vStep;
  if(!zoomDragging){rng.value=String(sh);el('zoom-vshift-val').textContent=(sh>0?'+':'')+sh+' ln';}
  el('zoom-pan-wrap').hidden=(z.mode_requested!==1);
  rst.disabled=!token||zoomBusy||sh===0;
  if(zoomError){st.textContent=zoomError;return;}
  const names=isPal?['4:3 Normal (960×720p50)','16:9 Letterbox Zoom (1280×720p50)','16:9 Anamorphic / WSS (1280×720p50)']:['4:3 Normal (960×720)','16:9 Letterbox Zoom (1280×720)','16:9 Squeeze LD (1280×720)'];
  const pend=z.mode_requested!==z.mode_applied||z.vstart_requested!==z.vstart_applied;
  st.textContent=pend?'Switching at next frame…':(names[z.mode_applied]||'4:3')+(z.mode_applied===1&&sh!==0?' · pan '+(sh>0?'+':'')+sh+' ln':'');
}
function dbToPct(db){return Math.max(0,Math.min(100,((db+60)/60)*100));}
function showAudioTelemetry(t){
  const sec=el('audio-health-section');
  if(!t){sec.hidden=true;return;}
  sec.hidden=false;
  const hasM=Boolean(t.has_meters);
  el('vu-meters').style.opacity=hasM?'1':'0.45';
  const lRms=hasM?dbToPct(t.rms_l_dbfs):0, rRms=hasM?dbToPct(t.rms_r_dbfs):0;
  const lPk=hasM?dbToPct(t.peak_l_dbfs):0, rPk=hasM?dbToPct(t.peak_r_dbfs):0;
  el('vu-l-bar').style.width=lRms.toFixed(1)+'%';el('vu-l-pk').style.left=lPk.toFixed(1)+'%';
  el('vu-r-bar').style.width=rRms.toFixed(1)+'%';el('vu-r-pk').style.left=rPk.toFixed(1)+'%';
  el('vu-l-val').textContent=hasM?(t.peak_l_dbfs<=-90?'−∞':t.peak_l_dbfs.toFixed(0)+' dB'):'Bitstream';
  el('vu-r-val').textContent=hasM?(t.peak_r_dbfs<=-90?'−∞':t.peak_r_dbfs.toFixed(0)+' dB'):'Bitstream';
  const cxRow=el('vu-cx-row');
  if(t.source==='analog'&&t.cx_enabled){
    cxRow.hidden=false;
    const gr=Math.max(0,Math.min(14,-Number(t.cx_gain_db||0)));
    el('vu-cx-bar').style.width=((gr/14)*100).toFixed(1)+'%';
    el('vu-cx-val').textContent=Number(t.cx_gain_db||0).toFixed(1)+' dB';
  }else{cxRow.hidden=true;}
  el('ah-codec').textContent=(t.codec||t.source)+' · '+(t.rate===48000?'48k':'44.1k');
  const lk=el('ah-lock');lk.textContent=t.locked?'Locked':'Acquiring';lk.className='audio-pill '+(t.locked?'ok':'warn');
  const errEl=el('ah-err');
  const extra=t.extra_label?(' · '+t.extra_errors+' '+t.extra_label):'';
  errEl.textContent=t.errors+' err'+extra;
  errEl.className='audio-pill '+(t.errors>0?'warn':'');
}
async function pollAudioMeters(){
  try{const r=await fetch('/api/audio-telemetry',{cache:'no-store'});if(r.ok){showAudioTelemetry(await r.json());}}catch(e){}
  setTimeout(pollAudioMeters,250);
}
let deintBusy=false, deintRevision=0;
let osdBusy=false, osdRevision=0, osdError='';
let ccBusy=false, ccRevision=0, ccError='';
let edgeMaskBusy=false, edgeMaskRevision=0, edgeMaskError='';
let wssBusy=false, wssRevision=0, wssError='';
function showOsd(state){
  const wrap=el('osd-setting'), box=el('video-osd'), st=el('osd-status');
  if(!state){wrap.hidden=true;return;}
  wrap.hidden=false;box.disabled=!token||osdBusy;box.checked=Boolean(state.requested);
  if(osdError){st.textContent=osdError;return;}
  st.textContent=state.requested===state.applied?(state.applied?'On (CLV/CAV, IVTC/BWDIF, audio & DNR on HDMI).':'Off.'):'Applying at next frame…';
}
el('video-osd').addEventListener('change',async()=>{
  const box=el('video-osd'), want=box.checked;
  osdRevision++;osdBusy=true;osdError='';box.disabled=true;
  el('osd-status').textContent=want?'Enabling OSD…':'Disabling OSD…';
  try{
    const r=await fetch('/api/video-osd',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({enabled:want})});
    if(!r.ok)throw Error();
    showOsd(await r.json());
  }catch(e){osdError='Could not change on-screen display.';}
  finally{osdRevision++;osdBusy=false;box.disabled=!token;}
  await refresh();
});
const CC_OPTS=[['off','Off'],['cc1','CC1 (Primary)'],['cc2','CC2 (Secondary)'],['cc3','CC3 (Field 2)'],['cc4','CC4 (Field 2)']];
const TTX_OPTS=[['off','Off'],['auto','Auto (Subtitle Page)'],['888','Page 888 (UK / EU Standard)'],['889','Page 889'],['777','Page 777 (DE / AT / CH)'],['150','Page 150 (ARD / ZDF)'],['199','Page 199 (Nordic)'],['699','Page 699']];
function syncCcOptions(isTtx){
  const sel=el('video-cc'), lbl=el('cc-label'), std=isTtx?'teletext':'cea608';
  if(lbl)lbl.textContent=isTtx?'Teletext subtitles (PAL WST / Page 888)':'Closed captions (Line 21 CEA-608)';
  if(sel.dataset.std===std)return;
  sel.dataset.std=std;
  sel.innerHTML='';
  for(const [val,txt] of (isTtx?TTX_OPTS:CC_OPTS)){
    const o=document.createElement('option');o.value=val;o.textContent=txt;sel.appendChild(o);
  }
}
function showCc(state){
  const wrap=el('cc-setting'), sel=el('video-cc'), st=el('cc-status');
  if(!state){wrap.hidden=true;return;}
  wrap.hidden=false;
  const isTtx=(state.standard==='teletext')||isPalCore(activeCore);
  syncCcOptions(isTtx);
  sel.disabled=!token||ccBusy;sel.value=state.mode||'off';
  if(ccError){st.textContent=ccError;return;}
  if(isTtx){
    if(state.mode==='off'){
      st.textContent=state.present?'PAL WST Teletext detected (currently off).':'Off.';
    }else if(state.enabled_requested!==state.enabled_applied){
      st.textContent='Enabling Teletext '+(state.mode==='auto'?'Auto':'P'+state.mode)+' at next frame…';
    }else{
      const pg=state.active_page?('P'+state.active_page):(state.mode==='auto'?'Auto':'P'+state.mode);
      const prev=(state.lines&&state.lines.length)?(' · '+state.lines[state.lines.length-1]):'';
      const found=(state.subtitle_pages&&state.subtitle_pages.length)?(' (sub: '+state.subtitle_pages.map(p=>'P'+p).join(', ')+')'):'';
      st.textContent=state.present?(pg+' active'+found+prev):(pg+' enabled · waiting for PAL Teletext');
    }
    return;
  }
  if(state.mode==='off'){
    st.textContent=state.present?'Line 21 CC signal detected (currently off).':'Off.';
  }else if(state.enabled_requested!==state.enabled_applied){
    st.textContent='Enabling '+state.mode.toUpperCase()+' at next frame…';
  }else{
    const prev=(state.lines&&state.lines.length)?(' · '+state.lines[state.lines.length-1]):'';
    st.textContent=state.present?(state.mode.toUpperCase()+' active'+prev):(state.mode.toUpperCase()+' enabled · waiting for Line 21 CC');
  }
}
el('video-cc').addEventListener('change',async()=>{
  const sel=el('video-cc'), mode=sel.value, isTtx=sel.dataset.std==='teletext'||isPalCore(activeCore);
  ccRevision++;ccBusy=true;ccError='';sel.disabled=true;
  el('cc-status').textContent=mode==='off'?(isTtx?'Disabling Teletext…':'Disabling captions…'):(isTtx?('Enabling Teletext '+(mode==='auto'?'Auto':'P'+mode)+'…'):('Enabling '+mode.toUpperCase()+'…'));
  try{
    const r=await fetch('/api/video-cc',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({mode})});
    if(!r.ok)throw Error();
    showCc(await r.json());
  }catch(e){ccError=isTtx?'Could not change Teletext subtitles.':'Could not change closed captions.';}
  finally{ccRevision++;ccBusy=false;sel.disabled=!token;}
  await refresh();
});
function showEdgeMask(state){
  const wrap=el('edge-mask-setting'), sel=el('video-edge-mask'), st=el('edge-mask-status');
  if(!state){wrap.hidden=true;return;}
  wrap.hidden=false;
  sel.disabled=!token||edgeMaskBusy;sel.value=String(state.requested);
  if(edgeMaskError){st.textContent=edgeMaskError;return;}
  const names=['Off (full raster)','Subtle (6V / 8H px)','Standard (12V / 16H px)','Wide (18V / 24H px)'];
  st.textContent=state.requested===state.applied?(names[state.applied]||'Off'):'Applying at next frame…';
}
el('video-edge-mask').addEventListener('change',async()=>{
  const sel=el('video-edge-mask'), mode=Number(sel.value);
  edgeMaskRevision++;edgeMaskBusy=true;edgeMaskError='';sel.disabled=true;
  el('edge-mask-status').textContent='Applying at next frame…';
  try{
    const r=await fetch('/api/video-edge-mask',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({mode})});
    if(!r.ok)throw Error();
    showEdgeMask(await r.json());
  }catch(e){edgeMaskError='Could not change overscan edge mask.';}
  finally{edgeMaskRevision++;edgeMaskBusy=false;sel.disabled=!token;}
  await refresh();
});
function showWss(state){
  const wrap=el('wss-wrap'), box=el('video-auto-squeeze'), st=el('wss-status');
  if(!state){wrap.hidden=true;return;}
  wrap.hidden=false;box.disabled=!token||wssBusy;box.checked=Boolean(state.auto_squeeze);
  if(wssError){st.textContent=wssError;return;}
  const isPal=(state.standard==='pal_line23')||isPalCore(activeCore);
  const ln=isPal?'Line 23 WSS':'Line 20 WSS';
  if(state.valid){
    st.textContent=ln+': '+state.summary+(state.auto_engaged?' (auto-engaged)':'');
  }else{
    st.textContent=state.auto_squeeze?('Monitoring '+ln+' for '+(isPal?'16:9 anamorphic PAL.':'16:9 Squeeze LD.')):'Auto-detect off.';
  }
}
el('video-auto-squeeze').addEventListener('change',async()=>{
  const box=el('video-auto-squeeze'), want=box.checked;
  wssRevision++;wssBusy=true;wssError='';box.disabled=true;
  try{
    const r=await fetch('/api/video-auto-squeeze',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:JSON.stringify({enabled:want})});
    if(!r.ok)throw Error();
    showWss(await r.json());
  }catch(e){wssError='Could not change Auto-Squeeze setting.';}
  finally{wssRevision++;wssBusy=false;box.disabled=!token;}
  await refresh();
});
function showDeint(state){
  const modeEl=el('deint'), cntEl=el('bwdif-fallbacks'), btn=el('reset-bwdif');
  btn.disabled=!state||!token||deintBusy;
  if(!state){modeEl.textContent='Unavailable';cntEl.textContent='—';return;}
  if(!state.active){modeEl.textContent='Idle';}
  else if(state.mode==='480i'){modeEl.textContent='480i Native Interlaced (1:1)';}
  else if(state.mode==='576i'){modeEl.textContent='576i Native Interlaced (1:1)';}
  else if(state.mode==='ivtc'){modeEl.textContent=isPalCore(activeCore)?'IVTC (2:2 film · 25p)':'IVTC (2:3 film)';}
  else{modeEl.textContent=state.cadence_locked?'BWDIF (combing guard)':'BWDIF';}
  cntEl.textContent=String(state.bwdif_fallbacks)+(state.bwdif_fallbacks>=65535?' (max)':'');
}
el('reset-bwdif').addEventListener('click',async()=>{
  const btn=el('reset-bwdif');
  deintRevision++;deintBusy=true;btn.disabled=true;
  try{
    const r=await fetch('/api/video-deint/reset',{method:'POST',
      headers:{'Content-Type':'application/json','X-Endgame-Token':token},
      body:'{}'});
    if(!r.ok)throw Error();
    showDeint(await r.json());
  }catch(e){el('notice').textContent='Could not reset BWDIF fallback counter.';}
  finally{deintRevision++;deintBusy=false;btn.disabled=!token;}
});
async function refresh(){const request=++refreshVersion,versions=controls.map(c=>c.revision()),revision=correctionRevision,dnrRev=dnrRevision,ctiRev=ctiRevision,docRev=docRevision,rfEqRev=rfEqRevision,fmWbRev=fmWbRevision,p2Rev=p2Revision,ac3Rev=ac3OutRevision,dtsRev=dtsOutRevision,cxRev=cxRevision,chRev=chRevision,lsRev=lsRevision,zRev=zoomRevision,cRev=coreRevision,deintRev=deintRevision,osdRev=osdRevision,ccRev=ccRevision,emRev=edgeMaskRevision,wssRev=wssRevision;try{const r=await fetch('/api/status',{cache:'no-store'});if(!r.ok)throw Error();
const s=await r.json();if(request!==refreshVersion)return;token=s.token;showCpu(s.cpu_percent);
if(!coreBusy&&cRev===coreRevision)showCore(s.fpga_core);
controls.forEach((c,i)=>c.show(s,versions[i]));
showAc3Output(s,ac3Rev);
showDtsOutput(s,dtsRev);
showAnalogCx(s,cxRev);
showAnalogChannel(s,chRev);
showLipSync(s,lsRev);
el('video-section').hidden=!s.video_rate&&!s.video_zoom&&!s.video_edge_mask;
if(!changingRate)showVideo(s.video_rate);
if(!zoomBusy&&!zoomDragging&&zRev===zoomRevision)showZoom(s.video_zoom);
if(!wssBusy&&wssRev===wssRevision)showWss(s.video_wss);
if(!edgeMaskBusy&&emRev===edgeMaskRevision)showEdgeMask(s.video_edge_mask);
showAudioTelemetry(s.audio_telemetry);
if(!correctionBusy&&revision===correctionRevision)showCorrection(s.rf_correction);
if(!presetBusy&&!dnrBusy&&dnrRev===dnrRevision)showDnr(s.video_dnr,s.ire0_auto);
if(!presetBusy&&!ctiBusy&&ctiRev===ctiRevision)showCti(s.video_cti);
if(!presetBusy&&!docBusy&&docRev===docRevision)showDoc(s.video_doc);
if(!presetBusy&&!rfEqBusy&&rfEqRev===rfEqRevision)showRfEq(s.video_rf_eq);
if(!presetBusy&&!fmWbBusy&&fmWbRev===fmWbRevision)showFmWb(s.video_fm_wb);
if(!presetBusy&&!p2Busy&&p2Rev===p2Revision)showPhase2(s.video_phase2);
showSignalHealth(s);
if(!deintBusy&&deintRev===deintRevision)showDeint(s.video_deint);
el('osd-section').hidden=!s.video_osd&&!s.video_cc;
if(!osdBusy&&osdRev===osdRevision)showOsd(s.video_osd);
if(!ccBusy&&ccRev===ccRevision)showCc(s.video_cc);
if(!sourceDirty)el('preference').value=s.preference;
el('preference').disabled=savingSource;el('save').disabled=savingSource||!sourceDirty;
el('rf-source').textContent=s.rf_source==='adc'?'Live ADC':s.selected?'PC replay':'Unknown';
el('selected').textContent=s.selected?(s.selected==='digital'?'Digital':s.selected==='ac3'?'AC-3':s.selected==='dts'?'DTS':'Analog')+(s.fallback?' (auto)':''):(s.state==='Idle'?'None':'Unknown');
el('vbi').textContent=s.vbi?s.vbi.summary:'Unavailable';
el('state').textContent=s.state;for(const k of ['analog','digital','ac3','dts'])el(k).textContent=(s.sources[k]&&s.sources[k].reason)||'Unknown';
el('notice').textContent=s.switching_available?s.message:'Playback status is unavailable. Audio preferences can still be saved.';}catch(e){if(request!==refreshVersion)return;token=null;showCpu({});
for(const id of ['preference','save','ac3-output','dts-output','analog-cx','analog-channel','lip-sync','lip-sync-reset','resampler','analog-resampler','ethadc-save','core-select','core-switch-btn','core-reboot-btn','core-auto-std','video-rate','video-zoom','zoom-vshift','zoom-vshift-reset','d480-scan','d480-hmode','d480-aspect','video-auto-squeeze','video-edge-mask','rf-correction','preset-default','preset-noisy_clv','preset-animation','preset-raw','dnr-y','dnr-c','dnr-cti','dnr-dehalo','dnr-doc','dnr-rf-mtf','dnr-rf-eq','dnr-fm-wb','p2-rfsic','p2-yc-align','p2-asym-iq','p2-cfl','p2-b5-wiener','dnr-ire0','reset-bwdif','reset-health','video-osd','video-cc'])el(id).disabled=true;
for(const id of ['ac3-output-status','dts-output-status','analog-cx-status','analog-channel-status','lip-sync-status','resampler-status','analog-resampler-status','video-status','zoom-status','wss-status','edge-mask-status','ethadc-status','correction-status','preset-status','dnr-status','cti-status','doc-status','rf-eq-status','fm-wb-status','phase2-status','osd-status','cc-status'])el(id).textContent='Status unavailable.';
el('state').textContent=rebootWaitingTarget?'Rebooting…':'Disconnected';el('rf-source').textContent='Unknown';el('selected').textContent='Unknown';el('vbi').textContent='Unknown';el('deint').textContent='Unknown';el('bwdif-fallbacks').textContent='—';for(const k of ['analog','digital','ac3','dts'])el(k).textContent='Unknown';
el('notice').textContent=rebootWaitingTarget?('Rebooting into '+rebootWaitingTarget+' FPGA core… reconnecting automatically.'):'Cannot reach the device. Status is unavailable.';}}
el('preference').addEventListener('change',()=>{sourceDirty=true;el('save').disabled=!token;el('source-feedback').textContent='Unsaved change.';});
el('form').addEventListener('submit',async e=>{e.preventDefault();savingSource=true;el('save').disabled=true;el('preference').disabled=true;
try{const r=await fetch('/api/preference',{method:'POST',headers:{'Content-Type':'application/json','X-Endgame-Token':token},
body:JSON.stringify({preference:el('preference').value})});if(!r.ok)throw Error();sourceDirty=false;
el('source-feedback').textContent='Audio source preference saved.';}
catch(e){el('source-feedback').textContent='Could not save the audio source. Try again.';}
finally{savingSource=false;await refresh();}});
// --- Live RF Diagnostics Workbench (On-demand only; 0 overhead while closed/paused) ---
let rfDiagLive=false, rfDiagBusy=false, rfDiagTimer=null, lastRfDiag=null, refRfDiag=null;
function pillHtml(items){
  return items.map(([k,v,cls])=>`<span class="audio-pill${cls?' '+cls:''}">${k}: <b>${v}</b></span>`).join('');
}
function drawAdcAndAdvisor(d){
  const wrap=el('rf-adc-wrap'); if(!wrap)return;
  const mt=d.metrics||{};
  if(mt.adc_max===undefined){wrap.hidden=true;return;}
  wrap.hidden=false;
  const mn=Math.max(0,Math.min(1023,Number(mt.adc_min||0)));
  const mx=Math.max(mn,Math.min(1023,Number(mt.adc_max||0)));
  const fill=Number(mt.adc_fill_pct||0), clip=Number(mt.adc_clip_pct||0);
  const leftPct=(mn/1023)*100, widthPct=Math.max(0.8,((mx-mn)/1023)*100);
  const span=el('rf-adc-span');
  span.style.left=leftPct.toFixed(2)+'%';
  span.style.width=widthPct.toFixed(2)+'%';
  const cls=clip>=0.05?'crit':(fill<25||fill>92)?'warn':'';
  span.className='adc-span'+(cls?' '+cls:'');
  el('rf-adc-meta').textContent=`${mn}–${mx} (${fill.toFixed(1)}% FS · clip ${clip.toFixed(2)}%)`;
  const adv=Array.isArray(d.advisor)?d.advisor:[];
  el('rf-diag-advisor').innerHTML=adv.map(a=>`<span class="audio-pill${a.level&&a.level!=='muted'?' '+a.level:''}">${a.text}</span>`).join('');
}
function drawSpectrum(d){
  const cv=el('cv-spectrum'); if(!cv)return;
  const ctx=cv.getContext('2d'), W=cv.width, H=cv.height;
  const pL=34, pR=8, pT=12, pB=20, gW=W-pL-pR, gH=H-pT-pB;
  ctx.fillStyle='#070c11'; ctx.fillRect(0,0,W,H);
  const maxM=d.spec_max_mhz||18, minDb=-90, maxDb=0;
  const fx=m=>pL+(m/maxM)*gW, fy=db=>pT+((maxDb-Math.max(minDb,Math.min(maxDb,db)))/(maxDb-minDb))*gH;
  const isPal=d.active_std==='pal';
  // Annotated LaserDisc RF bands
  const bands=isPal?[
    [0.2,1.6,'rgba(88,166,255,.10)','EFM'],
    [6.4,8.2,'rgba(152,226,210,.11)','PAL FM']
  ]:[
    [0.2,1.6,'rgba(88,166,255,.10)','EFM'],
    [7.4,9.6,'rgba(152,226,210,.11)','NTSC FM']
  ];
  ctx.font='10px system-ui,sans-serif';
  for(const [a,b,col,lbl] of bands){
    ctx.fillStyle=col; ctx.fillRect(fx(a),pT,fx(b)-fx(a),gH);
    ctx.fillStyle='#7fa1b5'; ctx.fillText(lbl,fx(a)+3,pT+10);
  }
  // Grid lines
  ctx.strokeStyle='#1c2b38'; ctx.lineWidth=1;
  for(let db=-80;db<=0;db+=20){
    const y=fy(db); ctx.beginPath(); ctx.moveTo(pL,y); ctx.lineTo(W-pR,y); ctx.stroke();
    ctx.fillStyle='#6d8596'; ctx.fillText(String(db),4,y+3);
  }
  for(let m=0;m<=maxM;m+=2){
    const x=fx(m); ctx.beginPath(); ctx.moveTo(x,pT); ctx.lineTo(x,pT+gH); ctx.stroke();
    if(m%4===0){ctx.fillStyle='#6d8596'; ctx.fillText(m+'M',x-8,H-5);}
  }
  // Carrier markers (Audio L/R, AC-3)
  const marks=isPal?[[0.684,'L'],[1.066,'R']]:[[2.30,'L'],[2.81,'R'],[2.88,'AC3']];
  ctx.strokeStyle='rgba(242,184,102,.55)'; ctx.setLineDash([2,3]);
  for(const [m,lbl] of marks){
    const x=fx(m); ctx.beginPath(); ctx.moveTo(x,pT); ctx.lineTo(x,pT+gH); ctx.stroke();
    ctx.fillStyle='#f2b866'; ctx.fillText(lbl,x-4,pT+gH-4);
  }
  ctx.setLineDash([]);
  // Ghost Reference Spectrum overlay (when Hold Ref is active)
  const rsp=(refRfDiag&&refRfDiag.spec_db)||[];
  if(rsp.length>1){
    ctx.beginPath();
    for(let i=0;i<rsp.length;i++){
      const x=pL+(i/(rsp.length-1))*gW, y=fy(rsp[i]);
      if(i===0)ctx.moveTo(x,y); else ctx.lineTo(x,y);
    }
    ctx.strokeStyle='rgba(242,184,102,.85)'; ctx.lineWidth=1.2; ctx.setLineDash([4,3]); ctx.stroke();
    ctx.setLineDash([]);
  }
  // Spectrum curve
  const sp=d.spec_db||[];
  if(sp.length>1){
    ctx.beginPath();
    for(let i=0;i<sp.length;i++){
      const x=pL+(i/(sp.length-1))*gW, y=fy(sp[i]);
      if(i===0)ctx.moveTo(x,y); else ctx.lineTo(x,y);
    }
    ctx.strokeStyle='#98e2d2'; ctx.lineWidth=1.5; ctx.stroke();
    ctx.lineTo(pL+gW,pT+gH); ctx.lineTo(pL,pT+gH); ctx.closePath();
    ctx.fillStyle='rgba(152,226,210,.14)'; ctx.fill();
  }
  const mt=d.metrics||{};
  el('sc-spec-meta').textContent=(d.active_std||'none').toUpperCase()+' · '+d.elapsed_ms+' ms'+(refRfDiag?' · vs Ref':'');
  const pills=[
    ['CNR',mt.video_cnr_db+' dB',mt.video_cnr_db>=38?'ok':'warn'],
    ['RF MTF',mt.rf_mtf_tilt_db+' dB',''],
    ['EFM',mt.efm_snr_db+' dB',mt.efm_snr_db>=12?'ok':''],
    ['Aud L/R',mt.aud_l_db+'/'+mt.aud_r_db+' dB','']
  ];
  if(!isPal)pills.push(['AC-3',mt.ac3_snr_db+' dB',mt.ac3_snr_db>=8?'ok':'']);
  el('sc-spec-pills').innerHTML=pillHtml(pills);
}
function drawWaveform(d){
  const cv=el('cv-waveform'); if(!cv)return;
  const ctx=cv.getContext('2d'), W=cv.width, H=cv.height;
  const pL=34, pR=8, pT=12, pB=20, gW=W-pL-pR, gH=H-pT-pB;
  ctx.fillStyle='#070c11'; ctx.fillRect(0,0,W,H);
  const minI=-55, maxI=120;
  const fy=v=>pT+((maxI-Math.max(minI,Math.min(maxI,v)))/(maxI-minI))*gH;
  ctx.font='10px system-ui,sans-serif';
  for(const [ire,col,lbl] of [[100,'#3b566b','100'],[7.5,'#2a3d4d','7.5'],[0,'#46667c','0'],[-40,'#3b566b','-40']]){
    const y=fy(ire); ctx.strokeStyle=col; ctx.lineWidth=(ire===0)?1.2:1;
    ctx.setLineDash(ire===7.5?[3,3]:[]);
    ctx.beginPath(); ctx.moveTo(pL,y); ctx.lineTo(W-pR,y); ctx.stroke();
    ctx.fillStyle='#6d8596'; ctx.fillText(lbl,4,y+3);
  }
  ctx.setLineDash([]);
  // Ghost Reference Waveform overlay (when Hold Ref is active)
  const rwm=(refRfDiag&&refRfDiag.lines_aligned>0&&refRfDiag.wave_mean)||[];
  if(rwm.length>1){
    ctx.beginPath();
    for(let i=0;i<rwm.length;i++){
      const x=pL+(i/(rwm.length-1))*gW, y=fy(rwm[i]);
      if(i===0)ctx.moveTo(x,y); else ctx.lineTo(x,y);
    }
    ctx.strokeStyle='rgba(242,184,102,.85)'; ctx.lineWidth=1.2; ctx.setLineDash([4,3]); ctx.stroke();
    ctx.setLineDash([]);
  }
  const wmin=d.wave_min||[], wmean=d.wave_mean||[], wmax=d.wave_max||[];
  if(d.lines_aligned>0&&wmean.length>1){
    const n=wmean.length;
    ctx.beginPath();
    for(let i=0;i<n;i++){
      const x=pL+(i/(n-1))*gW, y=fy(wmax[i]);
      if(i===0)ctx.moveTo(x,y); else ctx.lineTo(x,y);
    }
    for(let i=n-1;i>=0;i--){
      const x=pL+(i/(n-1))*gW, y=fy(wmin[i]);
      ctx.lineTo(x,y);
    }
    ctx.closePath(); ctx.fillStyle='rgba(78,224,148,.28)'; ctx.fill();
    ctx.beginPath();
    for(let i=0;i<n;i++){
      const x=pL+(i/(n-1))*gW, y=fy(wmean[i]);
      if(i===0)ctx.moveTo(x,y); else ctx.lineTo(x,y);
    }
    ctx.strokeStyle='#6ef5b2'; ctx.lineWidth=1.4; ctx.stroke();
  }else{
    ctx.fillStyle='#6d8596'; ctx.fillText('No active H-sync locked',pL+16,pT+gH/2);
  }
  const mt=d.metrics||{};
  el('sc-wave-meta').textContent=d.lines_aligned+' lines · '+(d.line_us||63.56).toFixed(1)+' µs';
  el('sc-wave-pills').innerHTML=pillHtml([
    ['Sync',mt.sync_tip_ire+' IRE',''],
    ['Ped',mt.pedestal_ire+' IRE',''],
    ['White',mt.white_peak_ire+' IRE',''],
    ['Burst',mt.burst_pp_ire+' IRE',mt.burst_locked?'ok':'warn'],
    ['Drop',mt.dropout_pct+'%',mt.dropout_pct>0.5?'warn':'ok']
  ]);
}
function drawVectorscope(d){
  const cv=el('cv-vector'); if(!cv)return;
  const ctx=cv.getContext('2d'), W=cv.width, H=cv.height;
  const cx=W/2, cy=H/2, R=Math.min(W,H)/2-14, range=d.vec_range_ire||65;
  const toX=u=>cx+(u/range)*R, toY=v=>cy-(v/range)*R;
  ctx.fillStyle='#070c11'; ctx.fillRect(0,0,W,H);
  // Circular graticule & axes
  ctx.strokeStyle='#1f3242'; ctx.lineWidth=1;
  for(const frac of [0.35,0.7,1.0]){ctx.beginPath();ctx.arc(cx,cy,R*frac,0,Math.PI*2);ctx.stroke();}
  ctx.beginPath(); ctx.moveTo(cx-R,cy); ctx.lineTo(cx+R,cy); ctx.moveTo(cx,cy-R); ctx.lineTo(cx,cy+R); ctx.stroke();
  // Burst phase target line(s)
  const isPal=d.active_std==='pal';
  ctx.strokeStyle='rgba(242,184,102,.55)'; ctx.setLineDash([3,3]);
  if(isPal){
    for(const sy of [-1,1]){ctx.beginPath();ctx.moveTo(cx,cy);ctx.lineTo(toX(-15),toY(sy*15));ctx.stroke();}
  }else{
    ctx.beginPath();ctx.moveTo(cx,cy);ctx.lineTo(toX(-20),toY(0));ctx.stroke();
  }
  ctx.setLineDash([]);
  // 75% SMPTE / EBU Color Bar Target Boxes (R, Mg, B, Cy, G, Yl)
  const A=isPal?75.0:69.375;
  const tgts=[
    ['R',-0.147*A,0.615*A,'#ef6c6c'],['Mg',0.289*A,0.515*A,'#e57cd8'],
    ['B',0.436*A,-0.100*A,'#6aa8ff'],['Cy',0.147*A,-0.615*A,'#66e0e0'],
    ['G',-0.289*A,-0.515*A,'#6ee88a'],['Yl',-0.436*A,0.100*A,'#f2dc66']
  ];
  ctx.font='9px system-ui,sans-serif';
  for(const [lbl,u,v,col] of tgts){
    const x=toX(u), y=toY(v);
    ctx.strokeStyle=col; ctx.lineWidth=1; ctx.strokeRect(x-5,y-5,10,10);
    ctx.fillStyle=col; ctx.fillText(lbl,x+7,y+3);
  }
  // Phosphor density scatter
  const pts=d.vec_pts||[], vmax=Math.max(1,d.vec_max||1), gsz=d.vec_grid_size||64;
  const cellW=(2*R)/gsz;
  for(const [gx,gy,cnt] of pts){
    const norm=Math.min(1,Math.log1p(cnt)/Math.log1p(vmax));
    const px=cx-R+gx*cellW, py=cy-R+gy*cellW;
    ctx.fillStyle=`rgba(120,248,188,${(0.18+0.82*norm).toFixed(2)})`;
    ctx.fillRect(px,py,Math.max(2,cellW),Math.max(2,cellW));
  }
  const mt=d.metrics||{};
  el('sc-vec-meta').textContent=mt.burst_locked?'Burst locked':'Unlocked';
  const vp=[['Peak sat',mt.chroma_peak_pct+'%','']];
  if(isPal)vp.push(['V-bal',mt.pal_v_balance_deg+'°',mt.pal_v_balance_deg<=6?'ok':'warn']);
  el('sc-vec-pills').innerHTML=pillHtml(vp);
}
function stopRfDiagLive(msg){
  rfDiagLive=false;
  if(rfDiagTimer){clearTimeout(rfDiagTimer);rfDiagTimer=null;}
  el('rf-diag-live').textContent='Start Live (2 Hz)';
  el('rf-diag-badge').textContent='Paused';
  if(msg)el('rf-diag-status').textContent=msg;
}
async function fetchRfDiag(){
  if(rfDiagBusy)return;
  rfDiagBusy=true;
  el('rf-diag-snap').disabled=true;
  try{
    const r=await fetch('/api/rf-diag',{cache:'no-store'});
    const d=await r.json().catch(()=>({}));
    if(r.status===409){stopRfDiagLive(d.error||'Paused while RF capture or core switch is active.');return;}
    if(!r.ok)throw Error(d.error||'RF diagnostics unavailable.');
    lastRfDiag=d;
    drawAdcAndAdvisor(d); drawSpectrum(d); drawWaveform(d); drawVectorscope(d);
    el('rf-diag-ref').disabled=false; el('rf-diag-png').disabled=false;
    el('rf-diag-badge').textContent=rfDiagLive?'Live (2 Hz)':'Snapshot';
    el('rf-diag-status').textContent=(d.active_std==='none'?'No LaserDisc RF carrier detected (RMS '+d.metrics.rms+').':'Updated · '+d.lines_aligned+' lines · '+d.elapsed_ms+' ms');
  }catch(e){
    stopRfDiagLive(e.message||'RF diagnostics failed.');
  }finally{
    rfDiagBusy=false; el('rf-diag-snap').disabled=false;
    if(rfDiagLive&&el('rf-diag-details').open){rfDiagTimer=setTimeout(fetchRfDiag,500);}
  }
}
el('rf-diag-ref').addEventListener('click',()=>{
  if(refRfDiag){
    refRfDiag=null; el('rf-diag-ref').textContent='Hold Ref';
  }else if(lastRfDiag){
    refRfDiag=JSON.parse(JSON.stringify(lastRfDiag)); el('rf-diag-ref').textContent='Clear Ref';
  }
  if(lastRfDiag){drawSpectrum(lastRfDiag);drawWaveform(lastRfDiag);}
});
el('rf-diag-png').addEventListener('click',()=>{
  if(!lastRfDiag)return;
  const sp=el('cv-spectrum'), wv=el('cv-waveform'), vc=el('cv-vector');
  const out=document.createElement('canvas'); out.width=1140; out.height=330;
  const ctx=out.getContext('2d');
  ctx.fillStyle='#111820'; ctx.fillRect(0,0,out.width,out.height);
  const mt=lastRfDiag.metrics||{};
  ctx.fillStyle='#edf3f6'; ctx.font='bold 15px system-ui,sans-serif';
  ctx.fillText('ld-endgame RF Diagnostics Workbench · '+(lastRfDiag.active_std||'none').toUpperCase(),16,26);
  ctx.fillStyle='#98e2d2'; ctx.font='12px system-ui,sans-serif';
  const hdr=`CNR ${mt.video_cnr_db} dB · MTF ${mt.rf_mtf_tilt_db} dB · ADC ${mt.adc_min}–${mt.adc_max} (${mt.adc_fill_pct}% FS, clip ${mt.adc_clip_pct}%) · Burst ${mt.burst_pp_ire} IRE · Drop ${mt.dropout_pct}%`;
  ctx.fillText(hdr,16,46);
  ctx.fillStyle='#bbcad4'; ctx.font='12px system-ui,sans-serif';
  ctx.fillText('RF Spectrum (0–18 MHz)'+(refRfDiag?' · vs Ref':''),16,70);
  ctx.fillText('Horizontal Line Waveform (IRE)'+(refRfDiag?' · vs Ref':''),452,70);
  ctx.fillText('Chroma Vectorscope',888,70);
  if(sp)ctx.drawImage(sp,16,78,420,185);
  if(wv)ctx.drawImage(wv,452,78,420,185);
  if(vc)ctx.drawImage(vc,888,78,236,236);
  const adv=(lastRfDiag.advisor||[]).map(a=>a.text).join('  |  ');
  ctx.fillStyle='#bbcad4'; ctx.font='11px system-ui,sans-serif';
  ctx.fillText(adv.slice(0,145),16,292);
  ctx.fillStyle='#6d8596'; ctx.fillText(new Date().toISOString(),16,314);
  const a=document.createElement('a'); a.download='ld-endgame-rf-scopes.png'; a.href=out.toDataURL('image/png'); a.click();
});
el('rf-diag-snap').addEventListener('click',()=>{stopRfDiagLive('');fetchRfDiag();});
el('rf-diag-live').addEventListener('click',()=>{
  if(rfDiagLive){stopRfDiagLive('Live scope paused.');return;}
  rfDiagLive=true; el('rf-diag-live').textContent='Pause Live'; el('rf-diag-badge').textContent='Live (2 Hz)';
  fetchRfDiag();
});
el('rf-diag-details').addEventListener('toggle',()=>{
  if(!el('rf-diag-details').open){stopRfDiagLive('Paused — zero CPU & zero RF capture overhead when closed.');}
});
refresh();pollStream();pollAudioMeters();setInterval(refresh,2000);"""
