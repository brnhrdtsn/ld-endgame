// Streaming YIQ->RGB arithmetic, globally stalled with its source/tag pipeline.
// Uses a 17-tap strictly monotone (0.000% overshoot, all-positive taps)
// equiband Gaussian 2*fsc-notched FIR (sigma=1.30, -3 dB @ 1.28 MHz,
// -6 dB @ 1.81 MHz, -75 dB @ 6.0 MHz, exact double-zero notch @ 2*fsc)
// shared identically across I and Q, fed by +33 deg rotated sin/cos.
// Outer taps 0,1 are zero so only 4 chroma_native_mac DSPs are needed.
module rgb_phase_filter_240 #(parameter bit SKIP_RGB_MATRIX=0, parameter bit PAL_MODE=1'b0)(input wire fast_clk,
 input logic clk,reset,en,in_strobe,in_good,in_burst_good,setup_75,
 input logic asym_iq_en = 1'b0,
 input logic signed [25:0] in_y,
 input logic signed [24:0] in_c,
 input logic signed [17:0] in_sin,in_cos,
 input logic [63:0] in_index,
 input logic [7:0] in_phase,
 input logic [9:0] in_pixel,
 input logic in_tail = 1'b0,
 output wire out_valid,step,
 output logic out_good,out_luma_good,
 output logic signed [39:0] out_r,out_g,out_b,
 output logic signed [26:0] out_y_iq,out_i_iq,out_q_iq,
 output logic [63:0] out_index,
 output logic [7:0] out_phase,
 output logic [9:0] out_pixel
, output wire drain_idle
);

 logic subphase;
 wire tick=en&&subphase;
 logic out_valid_tick;
 assign step=subphase;
 assign out_valid=out_valid_tick&&subphase;
 always_ff @(posedge clk)begin
  if(reset)subphase<=0;else if(en)subphase<=!subphase;
 end
 // 17-tap symmetric Q17 (sum = 131072, exact 2*fsc double-zero notch) zero-ringing
 // Gaussian * [0.25, 0.5, 0.25] chroma LPFs:
 //   NTSC asym_iq_en=0: Equiband sigma=1.30 (-3 dB @ 1.28 MHz, -6 dB @ 1.81 MHz @ 14.32 MHz)
 //   PAL  (PAL_MODE=1): Equiband sigma=2.25 (-2.4 dB @ 0.90 MHz, -5.1 dB @ 1.30 MHz, -12.2 dB @ 2.0 MHz, -63.5 dB @ 4.43 MHz @ 17.73 MHz)
 //   NTSC asym_iq_en=1 (B4b): Wide-I (sigma=1.10, -3 dB @ 1.52 MHz) / Narrow-Q (sigma=2.65, -3 dB @ 0.62 MHz)
 function automatic logic signed [17:0] coeff_iq(input integer k);
 if (PAL_MODE) begin
  case(k)
   0:coeff_iq=18'sd46;
   1:coeff_iq=18'sd258;
   2:coeff_iq=18'sd870;
   3:coeff_iq=18'sd2348;
   4:coeff_iq=18'sd5277;
   5:coeff_iq=18'sd9895;
   6:coeff_iq=18'sd15492;
   7:coeff_iq=18'sd20267;
   8:coeff_iq=18'sd22166;
   default:coeff_iq=18'sd0;
  endcase
 end else begin
  case(k)
   0:coeff_iq=18'sd0;
   1:coeff_iq=18'sd0;
   2:coeff_iq=18'sd7;
   3:coeff_iq=18'sd101;
   4:coeff_iq=18'sd884;
   5:coeff_iq=18'sd4571;
   6:coeff_iq=18'sd14341;
   7:coeff_iq=18'sd28096;
   8:coeff_iq=18'sd35072;
   default:coeff_iq=18'sd0;
  endcase
 end
 endfunction
 function automatic logic signed [17:0] coeff_i_wide(input integer k);
 case(k)
  0:coeff_i_wide=18'sd0;
  1:coeff_i_wide=18'sd0;
  2:coeff_i_wide=18'sd0;
  3:coeff_i_wide=18'sd17;
  4:coeff_i_wide=18'sd321;
  5:coeff_i_wide=18'sd2868;
  6:coeff_i_wide=18'sd12701;
  7:coeff_i_wide=18'sd29883;
  8:coeff_i_wide=18'sd39492;
  default:coeff_i_wide=18'sd0;
 endcase
 endfunction
 function automatic logic signed [17:0] coeff_q_narr(input integer k);
 case(k)
  0:coeff_q_narr=18'sd151;
  1:coeff_q_narr=18'sd684;
  2:coeff_q_narr=18'sd1751;
  3:coeff_q_narr=18'sd3639;
  4:coeff_q_narr=18'sd6618;
  5:coeff_q_narr=18'sd10534;
  6:coeff_q_narr=18'sd14679;
  7:coeff_q_narr=18'sd17911;
  8:coeff_q_narr=18'sd19138;
  default:coeff_q_narr=18'sd0;
 endcase
 endfunction
 localparam int Y_TAG_W = SKIP_RGB_MATRIX ? 13 : 26;
 localparam int TAG_W   = Y_TAG_W + 83; // {Y[26|13], index64, phase8, pixel10, luma_good1}

 (* multstyle="dsp" *) logic signed [41:0] ps,pc;
 wire signed [24:0] c_masked = in_good ? in_c : 25'sd0;
 wire signed [42:0] ps_prod  = c_masked * in_sin;
 wire signed [42:0] pc_prod  = c_masked * in_cos;
 logic mv, mv_q, mt_tail, mt_tail_q;
 logic [TAG_W-1:0] mt, mt_q;
 // Q8 IRE (1/256 IRE = 0.0039 IRE) clamped to +/-256 IRE (+/-65535) so a+b
 // fits cleanly in a single 18-bit chroma_native_mac pre-adder (2 DSPs total).
 // Registered at 80 MHz (mq_q/mi_q) so sat_q8 stays off the 240 MHz DSP path.
 function automatic logic signed [16:0] sat_q8(input logic signed [26:0] v);
  if (v > 27'sd65535) return 17'sd65535;
  if (v < -27'sd65535) return -17'sd65535;
  return v[16:0];
 endfunction
 logic signed [16:0] mq, mi_sample, iq_sr[0:31];
 // Single time-shared 16x(TAG_W+1) M20K serves both tag_memory (subphase==1, slots 0..7)
 // and pipeline_tags (subphase==0, slots 8..15). Placing raw_cgood at MSB [TAG_W] keeps
 // bits [TAG_W-1:0] aligned column j -> j so synthesis prunes constant-0 index/phase columns
 // down to a single M20K while standalone TBs stay 100% bit-exact.
 (* ramstyle="M20K, no_rw_check" *) logic [TAG_W:0] shared_tags[0:15];
 logic [TAG_W:0] shared_tag_q;
 logic [TAG_W-1:0] tag_read_hold;
 logic [2:0] tag_pointer, pipeline_pointer;
 logic [3:0] tag_fill;
 wire [TAG_W-1:0] delayed_tag = (tag_fill == 4'd8) ? tag_read_hold : '0;
 wire [TAG_W:0] delayed_pipeline_tag = shared_tag_q;
 logic [TAG_W:0] first_tag;
 wire tag_wr_en = !reset && en && (subphase ? mv_q : 1'b1);
 wire [3:0] tag_wr_addr = subphase ? {1'b0, tag_pointer} : {1'b1, pipeline_pointer};
 wire [TAG_W:0] tag_wr_data = subphase ? {1'b0, mt_q} : first_tag;
 wire [3:0] tag_rd_addr = subphase ? {1'b0, mv_q ? (tag_pointer + 3'd1) : tag_pointer}
                                   : {1'b1, pipeline_pointer + 3'd6};
 always_ff @(posedge clk) begin
  if (!reset && en) begin
   if (tag_wr_en) shared_tags[tag_wr_addr] <= tag_wr_data;
   shared_tag_q <= shared_tags[tag_rd_addr];
  end
 end
 always_ff @(posedge clk) begin
  if (reset) tag_read_hold <= '0;
  else if (en && !subphase) tag_read_hold <= shared_tag_q[TAG_W-1:0];
 end
 always_ff @(posedge clk) begin
  if(reset)begin tag_pointer<=0;tag_fill<=0;pipeline_pointer<=0;end
  else if(en) begin
   if (!subphase) begin
    pipeline_pointer <= pipeline_pointer + 3'd1;
   end else if (mv_q) begin
    tag_pointer<=tag_pointer+3'd1;
    if(!mt_tail_q && mt_q[10:1]==0)tag_fill<=1;
    else if(tag_fill<8)tag_fill<=tag_fill+1'b1;
   end
  end
 end
 logic [15:0] gh;
 wire first=!mt_tail_q && (mt_q[10:1]==0);
 // Interleaved 32-stage Q/I shift register (shifts Q on subphase==0, I on subphase==1)
 // so odd taps iq_sr[2k+1] naturally present qh[k] on subphase==0 and ih[k] on subphase==1
 // with zero 3:1 subphase muxes.
 wire signed [16:0] mixed=subphase?mi_sample:mq;
 always_ff @(posedge clk) begin
  if (reset) begin
   for (int m = 0; m < 32; m++) iq_sr[m] <= 17'sd0;
  end else if (en && mv_q) begin
   iq_sr[0] <= mixed;
   for (int m = 1; m < 32; m++) iq_sr[m] <= (first && !subphase) ? 17'sd0 : iq_sr[m - 1];
  end
 end
 logic signed [16:0] tap_a[0:8],tap_b[0:8];
 always_comb begin
  tap_a[0]=mixed;tap_b[0]=first?17'sd0:iq_sr[31];
  for(int k=1;k<8;k++)begin
   tap_a[k]=first?17'sd0:iq_sr[2*k-1];
   tap_b[k]=first?17'sd0:iq_sr[31-2*k];
  end
  tap_a[8]=first?17'sd0:iq_sr[15];tap_b[8]=17'sd0;
 end
 logic [2:0] valid_pipe;
 wire signed [16:0] mq_next=sat_q8(27'((-(43'($signed(ps))<<<1)+43'sd524288)>>>20));
 wire signed [16:0] mi_next=sat_q8(27'((-(43'($signed(pc))<<<1)+43'sd524288)>>>20));
 always_ff @(posedge clk) begin
  if(reset) begin
   mv<=0; mv_q<=0; mt_tail<=0; mt_tail_q<=0; mq<=0; mi_sample<=0; valid_pipe<=0; gh<=0; first_tag<='0;
  end else if(tick) begin
   mv<=in_strobe;
   if(in_strobe) begin
    ps<=ps_prod[41:0]; pc<=pc_prod[41:0];
    mt<={(in_good ? in_y[Y_TAG_W-1:0] : {Y_TAG_W{1'b0}}),in_index,in_phase,in_pixel,in_good};
    mt_tail<=in_tail;
   end
   mv_q<=mv;
   if(mv) begin
    mq<=mq_next; mi_sample<=mi_next; mt_q<=mt; mt_tail_q<=mt_tail;
   end
   valid_pipe<={valid_pipe[1:0],mv_q && (mt_tail_q || mt_q[10:1]>=8)};
   if(mv_q) begin
    gh<=first?{15'd0,mt_q[0]}:{gh[14:0],mt_q[0]};
    first_tag<={mt_q[0] && (&gh) && !first, delayed_tag};
   end
  end
 end
// Unfolded 80 MHz 5-DSP symmetric FIR (lanes 0..4 for taps 0..8; shared between Q on subphase==0
// and I on subphase==1; supports both legacy equiband and B4b asymmetric Wide-I / Narrow-Q).
wire [63:0] mac_res [0:4];
for (genvar lane = 0; lane < 5; lane++) begin: lanes
    localparam int T0 = 2 * lane;
    localparam int T1 = 2 * lane + 1;
    wire signed [17:0] w0 = asym_iq_en ? (subphase ? coeff_i_wide(T0) : coeff_q_narr(T0)) : coeff_iq(T0);
    wire signed [17:0] a0 = 18'(tap_a[T0]);
    wire signed [17:0] b0 = 18'(tap_b[T0]);
    wire signed [17:0] w1 = (T1 <= 8) ? (asym_iq_en ? (subphase ? coeff_i_wide(T1) : coeff_q_narr(T1)) : coeff_iq(T1)) : 18'sd0;
    wire signed [17:0] a1 = (T1 <= 8) ? 18'(tap_a[T1]) : 18'sd0;
    wire signed [17:0] b1 = (T1 <= 8) ? 18'(tap_b[T1]) : 18'sd0;
    rf_native_mac mac (
        .clk(clk), .ena({2'b00, en}), .accumulate(1'b0),
        .ax(w0), .ay(a0), .az(b0),
        .bx(w1), .by(a1), .bz(b1),
        .resulta(mac_res[lane])
    );
end
logic signed [37:0] s1_a, s1_b, s1_c, stage2_a, stage2_c, stage3;
logic signed [20:0] sums_shared, capture_q, capture_i;
always_ff @(posedge clk) if (en) begin
    s1_a        <= 38'($signed(mac_res[0])) + 38'($signed(mac_res[1]));
    s1_b        <= 38'($signed(mac_res[2])) + 38'($signed(mac_res[3]));
    s1_c        <= 38'($signed(mac_res[4]));
    stage2_a    <= s1_a + s1_b;
    stage2_c    <= s1_c;
    stage3      <= stage2_a + stage2_c;
    sums_shared <= 21'((stage3 + 38'sd4096) >>> 13);
    if (subphase) capture_q <= sums_shared;
    else          capture_i <= sums_shared;
end

 wire qualified = delayed_pipeline_tag[TAG_W] && in_burst_good;
 wire signed [26:0] q_ch = qualified ? 27'(capture_q) : 27'sd0;
 wire signed [26:0] i_ch = qualified ? 27'(capture_i) : 27'sd0;
 wire signed [26:0] yy;
 generate if (!SKIP_RGB_MATRIX) begin: rgb_matrix
  assign yy = 27'($signed(delayed_pipeline_tag[108:83])) - (setup_75 ? 27'sd30720 : 27'sd0);
  wire signed [39:0] red, green, blue;
  wire matrix_en = tick && !reset;
  // Exact Q24 NTSC YIQ -> RGB matrix (matching +33 deg demodulation rotation).
  rgb_matrix_sum r_sum(.clk,.enable(matrix_en),.setup_75,.y(yy),.i_sample(i_ch),.q_sample(q_ch),
     .i_coeff(setup_75 ? 27'sd173448 : 27'sd160440),
     .q_coeff(setup_75 ? 27'sd112639 : 27'sd104191),.rounded(red));
  rgb_matrix_sum g_sum(.clk,.enable(matrix_en),.setup_75,.y(yy),.i_sample(i_ch),.q_sample(q_ch),
     .i_coeff(setup_75 ? -27'sd49435 : -27'sd45728),
     .q_coeff(setup_75 ? -27'sd117297 : -27'sd108500),.rounded(green));
  rgb_matrix_sum b_sum(.clk,.enable(matrix_en),.setup_75,.y(yy),.i_sample(i_ch),.q_sample(q_ch),
     .i_coeff(setup_75 ? -27'sd200373 : -27'sd185345),
     .q_coeff(setup_75 ? 27'sd308548 : 27'sd285407),.rounded(blue));
  logic matrix_valid,colour_good;
  logic [82:0] matrix_tag;
  logic signed [26:0] y_stage, i_stage, q_stage;
  always_ff @(posedge clk) begin
   if(reset) begin matrix_valid<=0;out_valid_tick<=0;out_good<=0;out_luma_good<=0;out_y_iq<=0;out_i_iq<=0;out_q_iq<=0;end
   else if(tick) begin
    matrix_valid<=valid_pipe[2];
    matrix_tag<=delayed_pipeline_tag[82:0];colour_good<=qualified;
    y_stage<=yy; i_stage<=i_ch; q_stage<=q_ch;
    out_valid_tick<=matrix_valid;
    if(matrix_valid) begin
     out_r<=red; out_g<=green; out_b<=blue;
     out_y_iq<=y_stage; out_i_iq<=i_stage; out_q_iq<=q_stage;
     {out_index,out_phase,out_pixel,out_luma_good}<=matrix_tag;out_good<=colour_good;
    end
   end
  end
  assign drain_idle=!mv&&!mv_q&&!(|valid_pipe)&&!matrix_valid&&!out_valid_tick&&!in_strobe;
 end else begin: no_rgb_matrix
  wire signed [13:0] yy_q4 = 14'($signed(delayed_pipeline_tag[95:83])) - (setup_75 ? 14'sd120 : 14'sd0);
  assign yy = {{5{yy_q4[13]}}, yy_q4, 8'd0};
  assign out_r = 40'sd0;
  assign out_g = 40'sd0;
  assign out_b = 40'sd0;
  always_ff @(posedge clk) begin
   if(reset) begin out_valid_tick<=0;out_good<=0;out_luma_good<=0;out_y_iq<=0;out_i_iq<=0;out_q_iq<=0;end
   else if(tick) begin
    out_valid_tick<=valid_pipe[2];
    if(valid_pipe[2]) begin
     out_y_iq<=yy; out_i_iq<=i_ch; out_q_iq<=q_ch;
     {out_index,out_phase,out_pixel,out_luma_good}<=delayed_pipeline_tag[82:0];out_good<=qualified;
    end
   end
  end
  assign drain_idle=!mv&&!mv_q&&!(|valid_pipe)&&!out_valid_tick&&!in_strobe;
 end endgenerate
// synthesis translate_off
 always @(posedge clk)if(!reset&&tick&&in_strobe)begin
  assert(in_sin>=-65536&&in_sin<=65536&&in_cos>=-65536&&in_cos<=65536)
   else $fatal(1,"phase RGB oscillator contract violated");
 end
// synthesis translate_on
endmodule
