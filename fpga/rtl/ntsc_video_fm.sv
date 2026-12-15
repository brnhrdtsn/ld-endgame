// 40 MSPS unsigned ADC RF -> Q12 NTSC composite, before deemphasis.
// index identifies the interval start; physical sample time is index+0.5.
module ntsc_video_fm #(
 parameter HILBERT_FILE="fm_hilbert.bin", LOWPASS_FILE="fm_lowpass.bin",
 parameter bit CENTERED_Q4=0,
 parameter logic [36:0] RF_POWER_MIN=37'd6028210
)(
 input logic clk,reset,in_valid,in_good,
 output logic in_ready,
 input logic [(CENTERED_Q4?17:10)-1:0] in_sample,
 input logic [63:0] in_index,
 output logic out_valid,out_good,
 input logic out_ready,
 output logic signed [23:0] out_sample,
 output logic [63:0] out_index
, output wire drain_idle
);
wire d_hilbert,d_phase_detector,d_lowpass;

 logic en,have_input;
 logic [63:0] last_input;
 wire guarded=in_good && (!have_input || (last_input!=64'hffffffffffffffff && in_index==last_input+64'd1));
 localparam integer RF_WIDTH=CENTERED_Q4?17:11;
 wire signed [RF_WIDTH-1:0] centered=CENTERED_Q4?$signed(in_sample):RF_WIDTH'($signed({1'b0,in_sample,1'b0})-12'sd1023);
 assign en=!out_valid || out_ready;
 always_ff @(posedge clk) begin
  if(reset) begin have_input<=0;last_input<=0;end
  else if(in_valid&&in_ready) begin have_input<=1;last_input<=in_index;end
 end
 logic hv,hg,pv,pg;
 logic signed [17:0] hq;
 logic signed [RF_WIDTH-1:0] hi;
 logic signed [23:0] phase;
 logic [63:0] hindex,pindex;
 ntsc_fm_fir #(.TAPS(63),.WIDTH(RF_WIDTH),.OUT_WIDTH(18),.SHIFT(CENTERED_Q4?17:13),.ANTISYM(1),.COEFFICIENT_FILE(HILBERT_FILE)) hilbert(.drain_idle(d_hilbert),
  .clk,.reset,.en,.in_valid,.in_ready,.in_good(guarded),.in_sample(centered),.in_index,
  .out_valid(hv),.out_good(hg),.out_sample(hq),.out_center(hi),.out_index(hindex));
 ntsc_fm_phase #(.RF_POWER_MIN(RF_POWER_MIN)) phase_detector(.drain_idle(d_phase_detector),.clk,.reset,.en,.in_valid(hv),.in_good(hg),
  .in_i(18'($signed(hi))<<<(CENTERED_Q4?0:4)),.in_q(hq),.in_index(hindex),
  .out_valid(pv),.out_good(pg),.out_supported(),.out_phase(phase),.out_index(pindex));
 logic previous_valid,previous_good;
 logic signed [23:0] previous_phase;
 logic [63:0] previous_index;
 wire signed [23:0] delta=phase-previous_phase;
 wire interval_good=pg && previous_good && delta>0 && previous_index!=64'hffffffffffffffff && pindex==previous_index+64'd1;
 logic dv,dg;
 logic [63:0] dindex;
 (* multstyle="dsp" *) logic signed [45:0] scaled;
 wire signed [45:0] level=(scaled+46'sd524288)>>>20;
 logic low_ready;
 always_ff @(posedge clk) begin
  if(reset) begin previous_valid<=0;previous_good<=0;dv<=0;dg<=0;end
  else if(en) begin
   dv<=pv && previous_valid;
   if(pv) begin
    scaled<=($signed({delta[23],delta})-25'sd3397386)*21'sd843294;
    dg<=interval_good;dindex<=pindex-64'd1;
    previous_valid<=1;previous_good<=pg;previous_phase<=phase;previous_index<=pindex;
   end
  end
 end
 ntsc_fm_fir #(.COEFFICIENT_FILE(LOWPASS_FILE)) lowpass(.drain_idle(d_lowpass),
  .clk,.reset,.en,.in_valid(dv),.in_ready(low_ready),.in_good(dg),.in_sample(24'(level)),.in_index(dindex),
  .out_valid,.out_good,.out_sample,.out_center(),.out_index);
assign drain_idle=d_hilbert&&d_phase_detector&&d_lowpass&&!dv&&!in_valid;
endmodule
