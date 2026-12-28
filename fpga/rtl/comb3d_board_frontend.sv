// Board TBC/early-burst frontend. Raw pixels never wait for DDR processing.
// Field descriptors and final measured/recovered phase join by full line ID.
module comb3d_board_frontend #(
 parameter COEFFICIENT_FILE="coefficients.bin",
 parameter bit PAL_MODE=1'b0
)(
 input wire sync_fast_clk,
 input wire clk,reset,finish,setup_75,
 input wire [17:0] rf_power, input wire burst_rf_valid,burst_rf_good,burst_rf_supported,
 input wire signed [23:0] burst_rf_sample,input wire [63:0] burst_rf_index,
 input wire fm_rep_valid=1'b0, input wire [4:0] fm_rep_group=5'd0,
 input wire in_valid,output wire in_ready,input wire in_good,
 input wire signed [23:0] in_sample,input wire [63:0] in_index,
 output wire out_valid,input wire out_ready,output wire signed [23:0] out_sample,
 output wire out_good,out_repaired,out_shallow,out_known,out_parity,out_setup,
 output wire [63:0] out_field,out_line,output wire [8:0] out_slot,output wire [9:0] out_pixel,
 output wire signed [18:0] out_c2,output wire out_c2_good,
 output wire out_desc_valid,out_desc_good,output wire out_desc_vswitch,output wire signed [15:0] out_desc_phase,
 output wire out_finish,drain_idle,protocol_error,line_dropped,meta_aborted,
 output wire [31:0] dropped_intervals,dropped_lines,
 output wire repair_vertical,output wire [141:0] audio_sync_bus,
 output wire [165:0] vbi_bus,
 output wire [17:0] agc_gain_bus,
 input  wire        cc_pop = 1'b0,
 output wire [23:0] cc_word,
 output wire [23:0] wss_word,
 output wire [23:0] ped_word,
 output wire [23:0] do_word
);
 wire color_line_gap; wire tv,tg,tc,mv,mg,mk,mp,dp,dr,dm,di,sync_tip_v;
 wire signed [23:0] ts;wire [63:0] ti,tl,ml,mf;wire [7:0] tp;wire [9:0] tx;wire [8:0] ms;
 ntsc_video_early_tagged_av #(.COEFFICIENT_FILE(PAL_MODE ? "coefficients_pal.bin" : COEFFICIENT_FILE),.PAL_MODE(PAL_MODE)) video(.sync_fast_clk,.clk,.reset,.in_valid,.in_ready,.in_good,.in_sample,.in_index,
  .out_valid(tv),.out_ready(1'b1),.out_sample(ts),.out_good(tg),.out_index(ti),.out_phase(tp),
  .out_pixel(tx),.out_line_index(tl),.out_cancel(tc),.line_dropped,.dropped_intervals,
  .meta_valid(mv),.meta_field_known(mk),.meta_line_good(mg),.meta_pair_allowed(),.meta_parity(mp),
  .meta_aborted,.meta_field_start(mf),.meta_line_index(ml),.meta_slot(ms),.repair_vertical,.audio_sync_bus,.sync_tip_valid(sync_tip_v),.drain_idle(dp),
  .parity_known(),.field_parity(),.field_start(),.field_valid(),.burst_line_index(),.burst_power(),
  .burst_correction(),.burst_phase(),.burst_state(),.burst_overrun(),.burst_reference_reset(),
  .burst_discontinuous(),.burst_good(),.burst_valid(),.request_expired(),.out_slope(),
  .out_reference_reset(),.out_burst_state(),.out_burst_locked(),.out_discontinuous(color_line_gap),.out_line_phase(),.out_clipped());
 wire rf_mask_q, rf_shallow_q;
 rf_dropout_mask rf_mask(.clk,.reset,.valid(burst_rf_valid),.rf_index(burst_rf_index),
   .power_sample(rf_power),.rf_sample(burst_rf_sample),.fm_rep_valid,.fm_rep_group,.pixel_index(ti),
   .pixel_mask(rf_mask_q),.pixel_shallow(rf_shallow_q));
 wire fv,fg,f_strong,f_vswitch; wire signed [15:0] fp; wire [7:0] f_amp; wire [63:0] fl;
 burst32_phase #(.PAL_MODE(PAL_MODE)) color_burst(.clk,.reset,.cancel(tc),.sample_valid(tv),.sample_good(tg),
  .sample_rf_bad_q(rf_mask_q),
  .line_gap(color_line_gap),.sample_data(ts),.pixel(tx),.sample_line(tl),
  .meta_valid(mv),.meta_good(mg),.meta_known(mk),.meta_parity(mp),.meta_slot(ms),.meta_line(ml),
  .out_valid(fv),.out_good(fg),.out_strong(f_strong),.out_vswitch(f_vswitch),.out_phase(fp),.out_amp(f_amp),.out_line(fl));
 wire [8:0] luma_gain_q8;
 comb3d_board_preprocess #(
  .WIDTH(PAL_MODE ? 1020 : 910),
  .ACTIVE_START(PAL_MODE ? 60 : 134),
  .ACTIVE_END(PAL_MODE ? 1012 : 894),
  .FIRST_LINE(PAL_MODE ? 44 : 40),
  .LAST_LINE(PAL_MODE ? 620 : 525),
  .PAL_MODE(PAL_MODE)
 ) producer(.rf_mask_q,.rf_shallow_q,.fast_clk(sync_fast_clk),.clk,.reset,.source_restart(1'b0),.abort_capture(tc),
  .finish(finish&&dp&&!fv),
  .in_valid(tv),.in_sample(ts),.in_good(tg),.in_known(1'b0),.in_parity(1'b0),.in_setup(PAL_MODE ? 1'b0 : setup_75),
  .in_field(64'd0),.in_line(tl),.in_slot(9'd0),.in_pixel(tx),
  .sync_tip_valid(sync_tip_v),.sync_tip_good(tg),.sync_tip_idx(tx[3:0]),.sync_tip_sample(ts),
  .meta_valid(mv),.meta_known(mk),.meta_parity(mp),.meta_line(ml),.meta_field(mf),.meta_slot(ms),
  .desc_valid(fv),.desc_good(fg),.desc_vswitch(f_vswitch),.desc_phase(fp),.desc_line(fl),
  .out_valid,.out_ready,.out_sample,.out_good,.out_repaired,.out_shallow,.out_known,.out_parity,.out_setup,.out_field,.out_line,.out_slot,.out_pixel,
  .out_c2,.out_c2_good,.out_desc_valid,.out_desc_good,.out_desc_vswitch,.out_desc_phase,.out_finish,.idle(di),.dropped_lines,
  .out_luma_gain_q8(luma_gain_q8));
 // Field-averaged colorburst amplitude AGC (128 strong active bursts/field, 1/8 IIR).
 // Inner 20-sample flat burst core: nominal 40.00 IRE p-p burst = 131..132 in f_amp -> Q8 gain 256.
 function automatic logic [8:0] chroma_gain_lut(input logic [7:0] amp);
  logic [5:0] idx;
  if (amp <= 8'd100) idx = 6'd0;
  else if (amp >= 8'd163) idx = 6'd63;
  else idx = 6'(amp - 8'd100);
  case (idx)
   6'd0:  chroma_gain_lut = 9'd320; 6'd1:  chroma_gain_lut = 9'd320;
   6'd2:  chroma_gain_lut = 9'd320; 6'd3:  chroma_gain_lut = 9'd320;
   6'd4:  chroma_gain_lut = 9'd320; 6'd5:  chroma_gain_lut = 9'd320;
   6'd6:  chroma_gain_lut = 9'd319; 6'd7:  chroma_gain_lut = 9'd316;
   6'd8:  chroma_gain_lut = 9'd313; 6'd9:  chroma_gain_lut = 9'd310;
   6'd10: chroma_gain_lut = 9'd307; 6'd11: chroma_gain_lut = 9'd304;
   6'd12: chroma_gain_lut = 9'd301; 6'd13: chroma_gain_lut = 9'd299;
   6'd14: chroma_gain_lut = 9'd296; 6'd15: chroma_gain_lut = 9'd293;
   6'd16: chroma_gain_lut = 9'd291; 6'd17: chroma_gain_lut = 9'd288;
   6'd18: chroma_gain_lut = 9'd286; 6'd19: chroma_gain_lut = 9'd283;
   6'd20: chroma_gain_lut = 9'd281; 6'd21: chroma_gain_lut = 9'd278;
   6'd22: chroma_gain_lut = 9'd276; 6'd23: chroma_gain_lut = 9'd274;
   6'd24: chroma_gain_lut = 9'd271; 6'd25: chroma_gain_lut = 9'd269;
   6'd26: chroma_gain_lut = 9'd267; 6'd27: chroma_gain_lut = 9'd265;
   6'd28: chroma_gain_lut = 9'd263; 6'd29: chroma_gain_lut = 9'd260;
   6'd30: chroma_gain_lut = 9'd258; 6'd31: chroma_gain_lut = 9'd256;
   6'd32: chroma_gain_lut = 9'd254; 6'd33: chroma_gain_lut = 9'd252;
   6'd34: chroma_gain_lut = 9'd250; 6'd35: chroma_gain_lut = 9'd248;
   6'd36: chroma_gain_lut = 9'd247; 6'd37: chroma_gain_lut = 9'd245;
   6'd38: chroma_gain_lut = 9'd243; 6'd39: chroma_gain_lut = 9'd241;
   6'd40: chroma_gain_lut = 9'd239; 6'd41: chroma_gain_lut = 9'd238;
   6'd42: chroma_gain_lut = 9'd236; 6'd43: chroma_gain_lut = 9'd234;
   6'd44: chroma_gain_lut = 9'd233; 6'd45: chroma_gain_lut = 9'd231;
   6'd46: chroma_gain_lut = 9'd229; 6'd47: chroma_gain_lut = 9'd228;
   6'd48: chroma_gain_lut = 9'd226; 6'd49: chroma_gain_lut = 9'd225;
   6'd50: chroma_gain_lut = 9'd223; 6'd51: chroma_gain_lut = 9'd221;
   6'd52: chroma_gain_lut = 9'd220; 6'd53: chroma_gain_lut = 9'd218;
   6'd54: chroma_gain_lut = 9'd217; 6'd55: chroma_gain_lut = 9'd216;
   6'd56: chroma_gain_lut = 9'd214; 6'd57: chroma_gain_lut = 9'd213;
   6'd58: chroma_gain_lut = 9'd211; 6'd59: chroma_gain_lut = 9'd210;
   6'd60: chroma_gain_lut = 9'd209; 6'd61: chroma_gain_lut = 9'd207;
   6'd62: chroma_gain_lut = 9'd206; default: chroma_gain_lut = 9'd205;
  endcase
 endfunction
 logic [8:0] mv_slot_q, last_burst_slot;
 logic mv_known_q, have_burst_ref;
 logic [2:0] burst_miss_fields;
 logic [7:0] burst_cnt, burst_ref;
 logic [14:0] burst_sum;
 logic [8:0] chroma_gain_q8;
 always_ff @(posedge clk) begin
  if (reset) begin
   mv_slot_q <= 9'd0; mv_known_q <= 1'b0; last_burst_slot <= 9'd0;
   have_burst_ref <= 1'b0; burst_miss_fields <= 3'd0;
   burst_cnt <= 8'd0; burst_sum <= 15'd0;
   burst_ref <= 8'd127; chroma_gain_q8 <= 9'd256;
  end else begin
   if (mv) begin
    mv_slot_q <= ms;
    mv_known_q <= mk;
   end
   if (fv && mv_known_q && mv_slot_q >= (PAL_MODE ? 9'd22 : 9'd21) && mv_slot_q <= (PAL_MODE ? 9'd309 : 9'd260)) begin
    last_burst_slot <= mv_slot_q;
    if (mv_slot_q == (PAL_MODE ? 9'd22 : 9'd21) || last_burst_slot == 9'd0 || mv_slot_q <= last_burst_slot) begin
     if (burst_cnt == 8'd128) begin
      logic [7:0] field_mean, next_ref;
      logic signed [9:0] diff_ref;
      field_mean = burst_sum[14:7];
      diff_ref = $signed({2'b0, field_mean}) - $signed({2'b0, burst_ref});
      next_ref = have_burst_ref ? 8'($signed({2'b0, burst_ref}) + ((diff_ref + 10'sd4) >>> 3)) : field_mean;
      burst_ref <= next_ref;
      have_burst_ref <= 1'b1;
      burst_miss_fields <= 3'd0;
      // PAL LD lower-sideband burst reads ~16% below active chroma (~113 vs 131); +18 calibrates PAL AGC to 100% EBU spec.
      chroma_gain_q8 <= chroma_gain_lut(PAL_MODE ? ((next_ref >= 8'd237) ? 8'd255 : (next_ref + 8'd18)) : next_ref);
     end else if (last_burst_slot != 9'd0) begin
      if (burst_miss_fields >= 3'd3) begin
       have_burst_ref <= 1'b0;
       chroma_gain_q8 <= 9'd256;
      end else begin
       burst_miss_fields <= burst_miss_fields + 3'd1;
      end
     end
     burst_cnt <= f_strong ? 8'd1 : 8'd0;
     burst_sum <= f_strong ? {7'd0, f_amp} : 15'd0;
    end else if (f_strong && burst_cnt < 8'd128) begin
     burst_cnt <= burst_cnt + 8'd1;
     burst_sum <= burst_sum + {7'd0, f_amp};
    end
   end
  end
 end
 assign agc_gain_bus = {luma_gain_q8, chroma_gain_q8};
 wire [23:0] vbi_f0_16, vbi_f0_17, vbi_f0_18, vbi_f1_16, vbi_f1_17, vbi_f1_18;
 wire [5:0]  vbi_valid_mask;
 wire [15:0] vbi_field_seq;
 vbi_philips_decoder #(.PAL_MODE(PAL_MODE)) vbi_dec(
  .clk, .reset,
  .in_valid(out_valid), .in_ready(out_ready), .in_good(out_good), .in_known(out_known),
  .in_parity(out_parity), .in_slot(out_slot), .in_pixel(out_pixel), .in_sample(out_sample),
  .f0_l16(vbi_f0_16), .f0_l17(vbi_f0_17), .f0_l18(vbi_f0_18),
  .f1_l16(vbi_f1_16), .f1_l17(vbi_f1_17), .f1_l18(vbi_f1_18),
  .valid_mask(vbi_valid_mask), .field_seq(vbi_field_seq)
 );
 assign vbi_bus = {vbi_field_seq, vbi_valid_mask,
                   vbi_f1_18, vbi_f1_17, vbi_f1_16, vbi_f0_18, vbi_f0_17, vbi_f0_16};
 vbi_cc_wss_decoder #(.PAL_MODE(PAL_MODE)) vbi_cc_wss(
  .clk, .reset,
  .in_valid(out_valid), .in_ready(out_ready), .in_good(out_good), .in_known(out_known),
  .in_parity(out_parity), .in_slot(out_slot), .in_pixel(out_pixel), .in_sample(out_sample),
  .in_repaired(out_repaired),
  .cc_pop, .cc_word, .wss_word, .ped_word, .do_word
 );
 assign drain_idle=dp&&di&&!fv;
 assign protocol_error=1'b0;
endmodule
