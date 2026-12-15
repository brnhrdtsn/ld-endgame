// Streaming YIQ->RGB arithmetic, globally stalled with its source/tag pipeline.
// Uses a 17-tap strictly monotone (0.000% overshoot, all-positive taps)
// Gaussian 2*fsc-notched FIR: wide I (sigma=2.05, -6 dB @ 1.24 MHz) and
// narrow Q (sigma=3.80, -6 dB @ 0.76 MHz), fed by +33 deg rotated sin/cos.
// Two folded DSP lanes (4 chroma_native_mac DSPs) share Q (subphase=0) and I (subphase=1).
module rgb_phase_filter_240 #(parameter bit SKIP_RGB_MATRIX=0)(input wire fast_clk,
 input logic clk,reset,en,in_strobe,in_good,in_burst_good,setup_75,
 input logic signed [25:0] in_y,
 input logic signed [24:0] in_c,
 input logic signed [17:0] in_sin,in_cos,
 input logic [63:0] in_index,
 input logic [7:0] in_phase,
 input logic [9:0] in_pixel,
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
 // 17-tap symmetric Q17 (sum = 131072) zero-ringing Gaussian * [0.25,0.5,0.25]
 // Q channel (subphase == 0, mixed from -2*C*sin(wt + 33 deg)): sigma = 3.80
 function automatic logic signed [17:0] coeff_q(input integer k);
 case(k)
  0:coeff_q=18'sd662;
  1:coeff_q=18'sd2363;
  2:coeff_q=18'sd4260;
  3:coeff_q=18'sd6155;
  4:coeff_q=18'sd8318;
  5:coeff_q=18'sd10512;
  6:coeff_q=18'sd12426;
  7:coeff_q=18'sd13738;
  8:coeff_q=18'sd14204;
  default:coeff_q=18'sd0;
 endcase
 endfunction
 // I channel (subphase == 1, mixed from -2*C*cos(wt + 33 deg)): sigma = 2.05
 function automatic logic signed [17:0] coeff_i(input integer k);
 case(k)
  0:coeff_i=18'sd19;
  1:coeff_i=18'sd125;
  2:coeff_i=18'sd521;
  3:coeff_i=18'sd1690;
  4:coeff_i=18'sd4413;
  5:coeff_i=18'sd9286;
  6:coeff_i=18'sd15775;
  7:coeff_i=18'sd21667;
  8:coeff_i=18'sd24080;
  default:coeff_i=18'sd0;
 endcase
 endfunction
 (* multstyle="dsp" *) logic signed [41:0] ps,pc;
 wire signed [24:0] c_masked = in_good ? in_c : 25'sd0;
 wire signed [42:0] ps_prod  = c_masked * in_sin;
 wire signed [42:0] pc_prod  = c_masked * in_cos;
 logic mv, mv_q;
 logic [108:0] mt, mt_q; // Y26,index64,phase8,pixel10,good1
 // Q8 IRE (1/256 IRE = 0.0039 IRE) clamped to +/-256 IRE (+/-65535) so a+b
 // fits cleanly in a single 18-bit chroma_native_mac pre-adder (2 DSPs total).
 // Registered at 80 MHz (mq_q/mi_q) so sat_q8 stays off the 240 MHz DSP path.
 function automatic logic signed [16:0] sat_q8(input logic signed [26:0] v);
  if (v > 27'sd65535) return 17'sd65535;
  if (v < -27'sd65535) return -17'sd65535;
  return v[16:0];
 endfunction
 logic signed [16:0] mq,mi_sample,qh[0:15],ih[0:15];
 // Single time-shared 16x110 M20K serves both tag_memory (subphase==1, slots 0..7)
 // and pipeline_tags (subphase==0, slots 8..15) -> 3 M20Ks instead of 6!
 // Single registered read port (shared_tag_q) guarantees clean M20K inference:
 //   subphase==1 reads tag_memory -> captured into tag_read_hold on subphase==0.
 //   subphase==0 reads pipeline_tags -> presented on shared_tag_q on subphase==1.
 (* ramstyle="M20K, no_rw_check" *) logic [109:0] shared_tags[0:15];
 logic [109:0] shared_tag_q;
 logic [108:0] tag_read_hold;
 logic [2:0] tag_pointer, pipeline_pointer;
 logic [3:0] tag_fill;
 wire [108:0] delayed_tag=tag_fill==8?tag_read_hold:109'd0;
 wire [109:0] delayed_pipeline_tag=shared_tag_q;
 logic [109:0] first_tag;
 wire tag_wr_en = !reset && en && (subphase ? mv_q : 1'b1);
 wire [3:0] tag_wr_addr = subphase ? {1'b0, tag_pointer} : {1'b1, pipeline_pointer};
 wire [109:0] tag_wr_data = subphase ? {1'b0, mt_q} : first_tag;
 wire [3:0] tag_rd_addr = subphase ? {1'b0, mv_q ? (tag_pointer + 3'd1) : tag_pointer}
                                   : {1'b1, pipeline_pointer + 3'd3};
 always_ff @(posedge clk) begin
  if (!reset && en) begin
   if (tag_wr_en) shared_tags[tag_wr_addr] <= tag_wr_data;
   shared_tag_q <= shared_tags[tag_rd_addr];
  end
 end
 always_ff @(posedge clk) begin
  if (reset) tag_read_hold <= 109'd0;
  else if (en && !subphase) tag_read_hold <= shared_tag_q[108:0];
 end
 always_ff @(posedge clk) begin
  if(reset)begin tag_pointer<=0;tag_fill<=0;pipeline_pointer<=0;end
  else if(en) begin
   if (!subphase) begin
    pipeline_pointer <= pipeline_pointer + 3'd1;
   end else if (mv_q) begin
    tag_pointer<=tag_pointer+3'd1;
    if(mt_q[10:1]==0)tag_fill<=1;
    else if(tag_fill<8)tag_fill<=tag_fill+1'b1;
   end
  end
 end
 logic [15:0] gh;
 wire first=mt_q[10:1]==0;
 // Select the channel before pre-addition: both pre-adders and FIR
 // products/tree are shared. Histories move only on the I (subphase=1) microcycle.
 wire signed [16:0] mixed=subphase?mi_sample:mq;
 logic signed [16:0] tap_a[0:8],tap_b[0:8];
 always_comb begin
  tap_a[0]=mixed;tap_b[0]=first?17'sd0:(subphase?ih[15]:qh[15]);
  for(int k=1;k<8;k++)begin
   tap_a[k]=first?17'sd0:(subphase?ih[k-1]:qh[k-1]);
   tap_b[k]=first?17'sd0:(subphase?ih[15-k]:qh[15-k]);
  end
  tap_a[8]=first?17'sd0:(subphase?ih[7]:qh[7]);tap_b[8]=17'sd0;
 end
 logic signed [37:0] sums_shared;
 logic signed [37:0] capture_q,capture_i,aligned_q[0:2],aligned_i[0:2];
 logic [6:0] valid_pipe;
 wire signed [16:0] mq_next=sat_q8(27'((-(43'($signed(ps))<<<1)+43'sd524288)>>>20));
 wire signed [16:0] mi_next=sat_q8(27'((-(43'($signed(pc))<<<1)+43'sd524288)>>>20));
 always_ff @(posedge clk) begin
  if(reset) begin
   mv<=0; mv_q<=0; mq<=0; mi_sample<=0; valid_pipe<=0; gh<=0;
   for(int k=0;k<16;k++) begin qh[k]<=0;ih[k]<=0;end
  end else if(tick) begin
   mv<=in_strobe;
   if(in_strobe) begin
    ps<=ps_prod[41:0]; pc<=pc_prod[41:0];
    mt<={(in_good?in_y:26'sd0),in_index,in_phase,in_pixel,in_good};
   end
   mv_q<=mv;
   if(mv) begin
    mq<=mq_next; mi_sample<=mi_next; mt_q<=mt;
   end
   valid_pipe<={valid_pipe[5:0],mv_q && mt_q[10:1]>=8};
   if(mv_q) begin
    qh[0]<=mq;ih[0]<=mi_sample;
    gh<=first?{15'd0,mt_q[0]}:{gh[14:0],mt_q[0]};
    for(int k=1;k<16;k++) begin qh[k]<=first?17'sd0:qh[k-1];ih[k]<=first?17'sd0:ih[k-1];end
    first_tag<={delayed_tag,mt_q[0] && (&gh) && !first};
   end
  end
 end
// Unfolded 80 MHz 5-DSP symmetric FIR (9 tap pairs in 5 rf_native_mac blocks,
// shared between Q on subphase==0 and I on subphase==1; 0 240 MHz logic,
// 0-LSB and cycle-exact with the former 240 MHz folded chroma_native_mac path).
wire [63:0] mac_res [0:4];
for (genvar lane = 0; lane < 5; lane++) begin: lanes
    localparam int T0 = 2 * lane;
    localparam int T1 = 2 * lane + 1;
    wire signed [17:0] w0 = subphase ? coeff_i(T0) : coeff_q(T0);
    wire signed [17:0] a0 = 18'(tap_a[T0]);
    wire signed [17:0] b0 = 18'(tap_b[T0]);
    wire signed [17:0] w1 = (T1 <= 8) ? (subphase ? coeff_i(T1) : coeff_q(T1)) : 18'sd0;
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
always_ff @(posedge clk) if (en) begin
    s1_a        <= 38'($signed(mac_res[0])) + 38'($signed(mac_res[1]));
    s1_b        <= 38'($signed(mac_res[2])) + 38'($signed(mac_res[3]));
    s1_c        <= 38'($signed(mac_res[4]));
    stage2_a    <= s1_a + s1_b;
    stage2_c    <= s1_c;
    stage3      <= stage2_a + stage2_c;
    sums_shared <= stage3;
    if (subphase) capture_q <= sums_shared;
    else          capture_i <= sums_shared;
end

 always_ff @(posedge clk)if(tick)begin
  aligned_q[0]<=capture_q;aligned_i[0]<=capture_i;
  for(int k=1;k<3;k++)begin aligned_q[k]<=aligned_q[k-1];aligned_i[k]<=aligned_i[k-1];end
 end
 wire qualified=delayed_pipeline_tag[0] && in_burst_good;
 wire signed [26:0] q_ch=qualified?27'((aligned_q[2]+38'sd4096)>>>13):27'sd0;
 wire signed [26:0] i_ch=qualified?27'((aligned_i[2]+38'sd4096)>>>13):27'sd0;
 wire signed [26:0] yy=27'($signed(delayed_pipeline_tag[109:84]))-(setup_75?27'sd30720:27'sd0);
 wire signed [39:0] red, green, blue;
 wire matrix_en = tick && !reset;
 generate if (!SKIP_RGB_MATRIX) begin: rgb_matrix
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
 end else begin: no_rgb_matrix
  assign red = 40'sd0;
  assign green = 40'sd0;
  assign blue = 40'sd0;
 end endgenerate
 logic matrix_valid,colour_good;
 logic [83:0] matrix_tag;
 logic signed [26:0] y_stage, i_stage, q_stage;
 always_ff @(posedge clk) begin
  if(reset) begin matrix_valid<=0;out_valid_tick<=0;out_good<=0;out_luma_good<=0;out_y_iq<=0;out_i_iq<=0;out_q_iq<=0;end
  else if(tick) begin
   matrix_valid<=valid_pipe[5];
   matrix_tag<=delayed_pipeline_tag[83:0];colour_good<=qualified;
   y_stage<=yy; i_stage<=i_ch; q_stage<=q_ch;
   out_valid_tick<=matrix_valid;
   if(matrix_valid) begin
    out_r<=red; out_g<=green; out_b<=blue;
    out_y_iq<=y_stage; out_i_iq<=i_stage; out_q_iq<=q_stage;
    {out_index,out_phase,out_pixel,out_luma_good}<=matrix_tag[83:1];out_good<=colour_good;
   end
  end
 end
assign drain_idle=!mv&&!mv_q&&!(|valid_pipe[5:0])&&!matrix_valid&&!out_valid_tick&&!in_strobe;
// synthesis translate_off
 always @(posedge clk)if(!reset&&tick&&in_strobe)begin
  assert(in_sin>=-65536&&in_sin<=65536&&in_cos>=-65536&&in_cos<=65536)
   else $fatal(1,"phase RGB oscillator contract violated");
 end
// synthesis translate_on
endmodule
