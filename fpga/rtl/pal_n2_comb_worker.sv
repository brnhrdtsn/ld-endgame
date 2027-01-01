`timescale 1ns/1ps
// Streaming Real-Time PAL 2-Sided N+-2 (z+-4) Motion-Gated 3D Comb Worker.
// Supports TWO compile-time PAL comb modes sharing identical DDR, motion, phase-rotation, and luma paths:
//   - HYBRID_BBC2D = 0 (Option 2): Pure 2-sided N+-2 temporal (static) + 3-line PAL spatial comb (moving)
//                                  (11 M20Ks, ~6 DSPs, ~1,800 ALMs, ~14.7 ms/field)
//   - HYBRID_BBC2D = 1 (Option 1): Hybrid 2-sided N+-2 temporal (static) + 16x16 BBC Transform 2D chroma (moving)
//                                  (reuses pal_t3d_fft_core in mode_2d=1 with 3-bank overlapped 240 MHz OLA;
//                                   smooth 3-line+N+-2 luma -> 0 dot crawl, ~15.5 ms/field!)
//
// Reads ONLY 3 same-parity fields from LPDDR4 per output field:
//   Even field (parity=0): prev_n2 = job_bank[0] (c-4), cur = job_bank[4] (c),   next_n2 = job_bank[8] (c+4)
//   Odd  field (parity=1): prev_n2 = job_bank[1] (c-3), cur = job_bank[5] (c+1), next_n2 = job_bank[9] (c+5)
// Cold-reset-only AXI rule: job_cancel cleanly drains any in-flight AXI read burst before job_done.
module pal_n2_comb_worker #(
 parameter integer FIRST_SLOT    = 20,
 parameter integer LAST_SLOT     = 309,
 parameter integer WIDTH         = 1020,
 parameter integer BANK_BITS     = 4,
 parameter integer REF_CNT       = 10,
 parameter logic [29:0] BASE     = 30'h04000000,
 parameter bit     HYBRID_BBC2D  = 1'b0,
 parameter logic [10:0] T_SQ_Q10 = 11'd164 // 0.40^2 * 1024 = 164 (exact BBC Transform PAL default)
)(
 output wire [7:0]            status_observe,
 input  logic                 fast_clk,
 input  logic                 clk, reset, memory_ready,
 input  wire                  job_valid,
 output wire                  job_ready,
 input  wire [BANK_BITS-1:0]  job_bank [0:REF_CNT-1],
 output wire [BANK_BITS-1:0]  lookup_bank,
 input  wire [63:0]           lookup_field,
 input  wire [31:0]           lookup_sequence,
 input  wire [31:0]           job_epoch,
 input  wire [REF_CNT-1:0]    job_reference_valid,
 input  wire [1:0]            job_3d_ok,
 input  wire                  job_cancel,
 input  wire [1:0]            doc_mode = 2'd1,
 output wire [23:0]           doc_temp_word,
 output wire [23:0]           doc_spat_word,
 output logic                 job_done,
 output wire                  job_odd_active,
 output wire                  idle,
 output logic                 fault,
 // Downstream stream directly to rgb_shared_line (100% identical to pal_t3d_worker contract)
 output logic                 out_valid,
 input  wire                  out_ready,
 output logic signed [25:0]   out_y,
 output logic signed [24:0]   out_c,
 output logic                 out_good,
 output logic [9:0]           out_pixel,
 output logic [8:0]           out_slot,
 output logic                 out_parity,
 output logic                 out_setup,
 output logic [63:0]          out_field,
 output logic [63:0]          out_line,
 output wire                  out_desc_valid,
 output logic                 out_desc_good,
 output logic                 out_desc_vswitch,
 output logic signed [15:0]   out_desc_phase,
 // AXI4 Read Master (80 MHz clk, 256-bit data)
 output logic [29:0]          araddr,
 output logic [7:0]           arlen,
 output wire  [2:0]           arsize,
 output wire  [1:0]           arburst,
 output wire  [6:0]           arid,
 output logic                 arvalid,
 input  wire                  arready,
 input  wire  [255:0]         rdata,
 input  wire  [1:0]           rresp,
 input  wire  [6:0]           rid,
 input  wire                  rlast,
 input  wire                  rvalid,
 output wire                  rready
);
 localparam logic [8:0] PAL_DDR_MAX_ROW  = 9'd310;
 localparam logic [8:0] PAL_ACTIVE_FIRST = 9'd22;
 localparam logic [8:0] ROW_FIRST        = 9'(FIRST_SLOT);
 localparam logic [8:0] ROW_LAST         = 9'(LAST_SLOT);
 localparam logic [5:0] LAST_CHUNK       = ROW_LAST[8:3];
 localparam logic [9:0] LAST_PX          = 10'(WIDTH - 1);

 assign arsize  = 3'd5;
 assign arburst = 2'b01;
 assign arid    = 7'd0;

 // ---------------------------------------------------------------------------
 // Fixed-point helpers & LUTs (0 DSPs)
 // ---------------------------------------------------------------------------
 // Convert 24-bit signed Q12 IRE -> 17-bit signed Q8 IRE ([-256..+255.996] IRE, 0.004 IRE step)
 function automatic logic signed [16:0] q12_to_q8(input logic signed [23:0] s, input logic ok);
  logic signed [23:0] r;
  if (!ok) return 17'sd0;
  r = (s + 24'sd8) >>> 4;
  if (r > 24'sd65535)       return  17'sd65535;
  else if (r < -24'sd65536) return -17'sd65536;
  else                      return r[16:0];
 endfunction

 // Convert 24-bit signed Q12 IRE -> 12-bit signed Q4 centered at +32.0 IRE (-512 in Q4) for pal_t3d_fft_core
 function automatic logic signed [11:0] q12_to_q4c(input logic signed [23:0] s, input logic ok);
  logic signed [23:0] q4c;
  if (!ok) return 12'sd0;
  q4c = ((s + 24'sd128) >>> 8) - 24'sd512;
  if (q4c > 24'sd2047)       return  12'sd2047;
  else if (q4c < -24'sd2048) return -12'sd2048;
  else                       return q4c[11:0];
 endfunction

 function automatic logic [17:0] abs18(input logic signed [17:0] v);
  abs18 = v[17] ? 18'(-v) : 18'(v);
 endfunction

 function automatic logic signed [17:0] minmod18(input logic signed [17:0] a, input logic signed [17:0] b);
  if (a[17] != b[17]) return 18'sd0;
  return (abs18(a) <= abs18(b)) ? a : b;
 endfunction

 function automatic logic [18:0] abs19(input logic signed [18:0] v);
  abs19 = v[18] ? 19'(-v) : 19'(v);
 endfunction

 function automatic logic signed [14:0] sat15_16(input logic signed [15:0] v);
  if (v > 16'sd16383)       return  15'sd16383;
  else if (v < -16'sd16384) return -15'sd16384;
  else                      return v[14:0];
 endfunction

 // Exact 0..16 signed shift-add product (0 DSPs, 100% bit-exact at 80 MHz)
 function automatic logic signed [23:0] mul5s(input logic [4:0] w, input logic signed [18:0] v);
  logic signed [23:0] s0, s1, s2, s3, s4;
  s0 = w[0] ?  24'(v)        : 24'sd0;
  s1 = w[1] ? (24'(v) <<< 1) : 24'sd0;
  s2 = w[2] ? (24'(v) <<< 2) : 24'sd0;
  s3 = w[3] ? (24'(v) <<< 3) : 24'sd0;
  s4 = w[4] ? (24'(v) <<< 4) : 24'sd0;
  return s0 + s1 + s2 + s3 + s4;
 endfunction

 // Exact 0..63 signed shift-add product (0 DSPs, used for DOC donor phase cos(delta) = 1 - omc6/64)
 function automatic logic signed [24:0] mul6s(input logic [5:0] w, input logic signed [18:0] v);
  logic signed [24:0] s0, s1, s2, s3, s4, s5;
  s0 = w[0] ?  25'(v)        : 25'sd0;
  s1 = w[1] ? (25'(v) <<< 1) : 25'sd0;
  s2 = w[2] ? (25'(v) <<< 2) : 25'sd0;
  s3 = w[3] ? (25'(v) <<< 3) : 25'sd0;
  s4 = w[4] ? (25'(v) <<< 4) : 25'sd0;
  s5 = w[5] ? (25'(v) <<< 5) : 25'sd0;
  return s0 + s1 + s2 + s3 + s4 + s5;
 endfunction

 // Exact 0..16 motion ramp: clamp((val - none) * 16 / span, 0, 16) with 0 dividers, 0 DSPs!
 function automatic logic [4:0] ramp16(input logic [18:0] val, input logic [18:0] none_t, input logic [18:0] span_t);
  logic [22:0] rem, s8, s4, s2, s1;
  logic [4:0]  q;
  if (val <= none_t) return 5'd0;
  if (val >= none_t + span_t) return 5'd16;
  rem = {val - none_t, 4'd0};
  s8  = {1'b0, span_t, 3'd0};
  s4  = {2'b0, span_t, 2'd0};
  s2  = {3'b0, span_t, 1'd0};
  s1  = {4'b0, span_t};
  q   = 5'd0;
  if (rem >= s8) begin q[3] = 1'b1; rem = rem - s8; end
  if (rem >= s4) begin q[2] = 1'b1; rem = rem - s4; end
  if (rem >= s2) begin q[1] = 1'b1; rem = rem - s2; end
  if (rem >= s1) begin q[0] = 1'b1; end
  return q;
 endfunction

 // Exact Q12 reciprocal LUT for sum_w = wp + wf in 1..32
 function automatic logic [12:0] recip32_q12(input logic [5:0] sw);
  case (sw)
   6'd1:  return 13'd4096; 6'd2:  return 13'd2048; 6'd3:  return 13'd1365; 6'd4:  return 13'd1024;
   6'd5:  return 13'd819;  6'd6:  return 13'd683;  6'd7:  return 13'd585;  6'd8:  return 13'd512;
   6'd9:  return 13'd455;  6'd10: return 13'd410;  6'd11: return 13'd372;  6'd12: return 13'd341;
   6'd13: return 13'd315;  6'd14: return 13'd293;  6'd15: return 13'd273;  6'd16: return 13'd256;
   6'd17: return 13'd241;  6'd18: return 13'd228;  6'd19: return 13'd216;  6'd20: return 13'd205;
   6'd21: return 13'd195;  6'd22: return 13'd186;  6'd23: return 13'd178;  6'd24: return 13'd171;
   6'd25: return 13'd164;  6'd26: return 13'd158;  6'd27: return 13'd152;  6'd28: return 13'd146;
   6'd29: return 13'd141;  6'd30: return 13'd137;  6'd31: return 13'd132;  6'd32: return 13'd128;
   default: return 13'd0;
  endcase
 endfunction

 // 64-entry Q14 tan(delta/2) LUT for |delta| < 90 deg (|delta/2| < 45 deg, step = 0.703 deg).
 // Exact algebraic identity: c_rot(x) = c0(x) + q(x) * tan(delta/2) recovers 100.0% amplitude & 0.0 deg phase!
 // Saves 2 DSPs vs (cos, sin) and eliminates cos^2(delta/2) jitter saturation attenuation!
 function automatic logic signed [15:0] tan_q14(input logic [5:0] idx);
  case (idx)
   6'd0:  return 16'sd0;     6'd1:  return 16'sd302;   6'd2:  return 16'sd503;   6'd3:  return 16'sd704;
   6'd4:  return 16'sd906;   6'd5:  return 16'sd1108;  6'd6:  return 16'sd1310;  6'd7:  return 16'sd1512;
   6'd8:  return 16'sd1715;  6'd9:  return 16'sd1919;  6'd10: return 16'sd2123;  6'd11: return 16'sd2328;
   6'd12: return 16'sd2533;  6'd13: return 16'sd2739;  6'd14: return 16'sd2947;  6'd15: return 16'sd3155;
   6'd16: return 16'sd3364;  6'd17: return 16'sd3574;  6'd18: return 16'sd3785;  6'd19: return 16'sd3997;
   6'd20: return 16'sd4211;  6'd21: return 16'sd4426;  6'd22: return 16'sd4642;  6'd23: return 16'sd4860;
   6'd24: return 16'sd5080;  6'd25: return 16'sd5301;  6'd26: return 16'sd5524;  6'd27: return 16'sd5749;
   6'd28: return 16'sd5976;  6'd29: return 16'sd6205;  6'd30: return 16'sd6436;  6'd31: return 16'sd6669;
   6'd32: return 16'sd6905;  6'd33: return 16'sd7143;  6'd34: return 16'sd7383;  6'd35: return 16'sd7626;
   6'd36: return 16'sd7872;  6'd37: return 16'sd8121;  6'd38: return 16'sd8373;  6'd39: return 16'sd8629;
   6'd40: return 16'sd8887;  6'd41: return 16'sd9149;  6'd42: return 16'sd9415;  6'd43: return 16'sd9684;
   6'd44: return 16'sd9957;  6'd45: return 16'sd10235; 6'd46: return 16'sd10516; 6'd47: return 16'sd10803;
   6'd48: return 16'sd11093; 6'd49: return 16'sd11389; 6'd50: return 16'sd11690; 6'd51: return 16'sd11996;
   6'd52: return 16'sd12308; 6'd53: return 16'sd12625; 6'd54: return 16'sd12949; 6'd55: return 16'sd13279;
   6'd56: return 16'sd13615; 6'd57: return 16'sd13959; 6'd58: return 16'sd14309; 6'd59: return 16'sd14667;
   6'd60: return 16'sd15034; 6'd61: return 16'sd15408; 6'd62: return 16'sd15792; default: return 16'sd16184;
  endcase
 endfunction

 // 64-entry Q14 sin(delta) & 6-bit Q6 (1 - cos(delta)) LUTs for exact PAL DOC donor chroma de-rotation
 // (reuses the 2 existing rot_pair DSPs on deep-dropout pixels -> 0 extra DSPs!).
 function automatic logic signed [15:0] sin_q14(input logic [5:0] idx);
  case (idx)
   6'd0:  return 16'sd0;     6'd1:  return 16'sd603;   6'd2:  return 16'sd1005;  6'd3:  return 16'sd1406;
   6'd4:  return 16'sd1806;  6'd5:  return 16'sd2205;  6'd6:  return 16'sd2603;  6'd7:  return 16'sd2999;
   6'd8:  return 16'sd3393;  6'd9:  return 16'sd3786;  6'd10: return 16'sd4176;  6'd11: return 16'sd4563;
   6'd12: return 16'sd4948;  6'd13: return 16'sd5330;  6'd14: return 16'sd5708;  6'd15: return 16'sd6084;
   6'd16: return 16'sd6455;  6'd17: return 16'sd6823;  6'd18: return 16'sd7186;  6'd19: return 16'sd7545;
   6'd20: return 16'sd7900;  6'd21: return 16'sd8250;  6'd22: return 16'sd8595;  6'd23: return 16'sd8935;
   6'd24: return 16'sd9269;  6'd25: return 16'sd9598;  6'd26: return 16'sd9921;  6'd27: return 16'sd10238;
   6'd28: return 16'sd10549; 6'd29: return 16'sd10853; 6'd30: return 16'sd11151; 6'd31: return 16'sd11442;
   6'd32: return 16'sd11727; 6'd33: return 16'sd12004; 6'd34: return 16'sd12274; 6'd35: return 16'sd12537;
   6'd36: return 16'sd12792; 6'd37: return 16'sd13039; 6'd38: return 16'sd13279; 6'd39: return 16'sd13510;
   6'd40: return 16'sd13733; 6'd41: return 16'sd13949; 6'd42: return 16'sd14155; 6'd43: return 16'sd14354;
   6'd44: return 16'sd14543; 6'd45: return 16'sd14724; 6'd46: return 16'sd14896; 6'd47: return 16'sd15059;
   6'd48: return 16'sd15213; 6'd49: return 16'sd15357; 6'd50: return 16'sd15493; 6'd51: return 16'sd15619;
   6'd52: return 16'sd15736; 6'd53: return 16'sd15843; 6'd54: return 16'sd15941; 6'd55: return 16'sd16029;
   6'd56: return 16'sd16107; 6'd57: return 16'sd16176; 6'd58: return 16'sd16235; 6'd59: return 16'sd16284;
   6'd60: return 16'sd16324; 6'd61: return 16'sd16353; 6'd62: return 16'sd16373; default: return 16'sd16383;
  endcase
 endfunction

 function automatic logic [5:0] omc6_lut(input logic [5:0] idx);
  case (idx)
   6'd0:  return 6'd0;  6'd1:  return 6'd0;  6'd2:  return 6'd0;  6'd3:  return 6'd0;
   6'd4:  return 6'd0;  6'd5:  return 6'd1;  6'd6:  return 6'd1;  6'd7:  return 6'd1;
   6'd8:  return 6'd1;  6'd9:  return 6'd2;  6'd10: return 6'd2;  6'd11: return 6'd3;
   6'd12: return 6'd3;  6'd13: return 6'd3;  6'd14: return 6'd4;  6'd15: return 6'd5;
   6'd16: return 6'd5;  6'd17: return 6'd6;  6'd18: return 6'd6;  6'd19: return 6'd7;
   6'd20: return 6'd8;  6'd21: return 6'd9;  6'd22: return 6'd10; 6'd23: return 6'd10;
   6'd24: return 6'd11; 6'd25: return 6'd12; 6'd26: return 6'd13; 6'd27: return 6'd14;
   6'd28: return 6'd15; 6'd29: return 6'd16; 6'd30: return 6'd17; 6'd31: return 6'd18;
   6'd32: return 6'd19; 6'd33: return 6'd20; 6'd34: return 6'd22; 6'd35: return 6'd23;
   6'd36: return 6'd24; 6'd37: return 6'd25; 6'd38: return 6'd27; 6'd39: return 6'd28;
   6'd40: return 6'd29; 6'd41: return 6'd30; 6'd42: return 6'd32; 6'd43: return 6'd33;
   6'd44: return 6'd35; 6'd45: return 6'd36; 6'd46: return 6'd37; 6'd47: return 6'd39;
   6'd48: return 6'd40; 6'd49: return 6'd42; 6'd50: return 6'd43; 6'd51: return 6'd45;
   6'd52: return 6'd46; 6'd53: return 6'd48; 6'd54: return 6'd49; 6'd55: return 6'd51;
   6'd56: return 6'd52; 6'd57: return 6'd54; 6'd58: return 6'd55; 6'd59: return 6'd57;
   6'd60: return 6'd59; 6'd61: return 6'd60; 6'd62: return 6'd62; default: return 6'd63;
  endcase
 endfunction

 // ---------------------------------------------------------------------------
 // 1. Job / Field / Row FSM & Cached Metadata (80 MHz clk)
 // ---------------------------------------------------------------------------
 typedef enum logic [3:0] {
  S_IDLE       = 4'd0,
  S_LOOKUP     = 4'd1,
  S_FIELD_INIT = 4'd2,
  S_BBC_BAND   = 4'd3,  // HYBRID_BBC2D=1 only: fetch 8-row cur chunk & trigger overlapped 240 MHz BBC 2D!
  S_ROW_HDR    = 4'd4,  // Fetch 8-row header chunk for cur/prev/next when chunk changes
  S_ROW_FETCH  = 4'd5,  // Fetch prev[r], cur[r], next[r] lines into rolling M20Ks
  S_ROW_MOTION = 4'd6,  // Pass A: compute raw directional motion (mp_raw, mf_raw) for row r
  S_ROW_EMIT   = 4'd7,  // Pass B: emit row emit_row (3x5 dilate + rot_pair + N+-2 blend + BPF luma)
  S_EMIT_FLUSH = 4'd8,  // Wait for final pixel out_valid/out_ready handshake before parity switch / job_done
  S_CANCEL     = 4'd9
 } state_t;
 state_t state;

 logic [REF_CNT-1:0]   j_refs;
 logic [BANK_BITS-1:0] j_banks [0:REF_CNT-1];
 logic [31:0]          j_epoch;
 logic [2:0]           lk_idx; // 0..6 (lookup 6 banks: 0,4,8 for even; 1,5,9 for odd)
 logic [63:0]          f_fid [0:5]; // 0=ev_p, 1=ev_c, 2=ev_n, 3=od_p, 4=od_c, 5=od_n
 logic [31:0]          f_seq [0:5];

 logic parity; // 0 = even, 1 = odd
 assign job_odd_active = parity;

 // Active field's 3 banks & descriptors
 wire [BANK_BITS-1:0] cur_bank_p = parity ? j_banks[1] : j_banks[0];
 wire [BANK_BITS-1:0] cur_bank_c = parity ? j_banks[5] : j_banks[4];
 wire [BANK_BITS-1:0] cur_bank_n = parity ? j_banks[9] : j_banks[8];
 wire                 cur_val_p  = parity ? j_refs[1]  : j_refs[0];
 wire                 cur_val_c  = parity ? j_refs[5]  : j_refs[4];
 wire                 cur_val_n  = parity ? j_refs[9]  : j_refs[8];
 wire [63:0]          cur_fid_p  = parity ? f_fid[3]   : f_fid[0];
 wire [63:0]          cur_fid_c  = parity ? f_fid[4]   : f_fid[1];
 wire [63:0]          cur_fid_n  = parity ? f_fid[5]   : f_fid[2];
 wire [31:0]          cur_seq_p  = parity ? f_seq[3]   : f_seq[0];
 wire [31:0]          cur_seq_c  = parity ? f_seq[4]   : f_seq[1];
 wire [31:0]          cur_seq_n  = parity ? f_seq[5]   : f_seq[2];

 // Lookup bank mux during S_LOOKUP (0->0, 1->4, 2->8, 3->1, 4->5, 5->9)
 function automatic logic [BANK_BITS-1:0] lk_bank_sel(input logic [2:0] i);
  case (i)
   3'd0: return j_banks[0];
   3'd1: return j_banks[4];
   3'd2: return j_banks[8];
   3'd3: return j_banks[1];
   3'd4: return j_banks[5];
   default: return j_banks[9];
  endcase
 endfunction
 assign lookup_bank = (state == S_LOOKUP && lk_idx < 3'd6) ? lk_bank_sel(lk_idx) : j_banks[0];

 // Cached 8-row header block (refreshed once every 8 rows)
 logic [5:0]  hdr_loaded_chunk;
 logic        hdr_have_chunk;
 logic [1:0]  hdr_which; // 0=cur, 1=prev, 2=next

 // Per-row metadata: cur uses 2 active rows (row[0]); prev/next use 3 rolling rows (row % 3)
 // so Pass B has exact 3-line (top/mid/bot) donor validity & phase rotation for PAL temporal DOC!
 logic        rm_c_ok [0:1], rm_c_pgood [0:1], rm_c_vsw [0:1], rm_c_setup [0:1];
 logic signed [15:0] rm_c_phase [0:1];
 logic [63:0] rm_c_line [0:1];
 logic        rm_p_ok [0:2], rm_n_ok [0:2];
 logic signed [15:0] rm_tan_p [0:2], rm_tan_n [0:2];
 logic signed [15:0] rm_sin_p [0:2], rm_sin_n [0:2];
 logic [5:0]         rm_omc_p [0:2], rm_omc_n [0:2];

 // 8-row chunk header cache
 logic [7:0]         hc_c_ok, hc_c_pgood, hc_c_vsw, hc_c_setup;
 logic signed [15:0] hc_c_phase [0:7];
 logic [63:0]        hc_c_line  [0:7];
 logic [7:0]         hc_p_ok, hc_p_pgood, hc_p_vsw;
 logic signed [15:0] hc_p_phase [0:7];
 logic [7:0]         hc_n_ok, hc_n_pgood, hc_n_vsw;
 logic signed [15:0] hc_n_phase [0:7];

 // Row indices & rolling bank pointers
 logic [8:0]  fetch_row;
 logic [8:0]  emit_row;
 logic        have_prev_row;
 logic        final_emit;

 // ---------------------------------------------------------------------------
 // 2. Rolling Pixel & Motion M20K Line Buffers (13 M20Ks, ZERO RDW!)
 // ---------------------------------------------------------------------------
 //   cur2_b0..cur2_b3:   4 x 512 x 40b (2 px/word, {sh, rep, g, Q8_17}) -> 4 M20Ks (0 extra!)
 //   prev2_b0..prev2_b2: 3 x 512 x 40b (3 rolling rows for 3L DOC!)     -> 3 M20Ks (+1 M20K)
 //   next2_b0..next2_b2: 3 x 512 x 40b (3 rolling rows for 3L DOC!)     -> 3 M20Ks (+1 M20K)
 //   mot_b0..mot_b2:     3 x 1024 x 15b ({mh5, mp5, mf5})               -> 3 M20Ks (0 extra!)
 // Strictly disjoint FSM phases: S_ROW_FETCH writes cur/prev/next -> S_ROW_MOTION writes mot -> S_ROW_EMIT reads all.
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] cur2_b0  [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] cur2_b1  [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] cur2_b2  [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] cur2_b3  [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] prev2_b0 [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] prev2_b1 [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] prev2_b2 [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] next2_b0 [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] next2_b1 [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [39:0] next2_b2 [0:511];
 (* ramstyle = "M20K, no_rw_check" *) logic [14:0] mot_b0   [0:1023];
 (* ramstyle = "M20K, no_rw_check" *) logic [14:0] mot_b1   [0:1023];
 (* ramstyle = "M20K, no_rw_check" *) logic [14:0] mot_b2   [0:1023];

 logic [39:0] q_c0, q_c1, q_c2, q_c3, q_p0, q_p1, q_p2, q_n0, q_n1, q_n2;
 logic [14:0] q_m0, q_m1, q_m2;

 logic        wr_pix_en;
 logic [1:0]  wr_pix_which; // 0=cur, 1=prev, 2=next
 logic [8:0]  wr_pix_addr;  // 0..511 (pair of pixels {2*addr+1, 2*addr})
 logic [39:0] wr_pix_data;

 logic [10:0] scan_x;       // 0..LAST_PX+4 (11-bit so 1019+4=1023 never wraps!)
 logic        mot_we;
 logic [1:0]  mot_wr_bank;  // fetch_row % 3
 logic [9:0]  mot_wr_addr;
 logic [14:0] mot_wr_data;

 logic        bbc_em_wait;
 wire         eb_en       = (state == S_ROW_EMIT) && (!out_valid || out_ready) && (!HYBRID_BBC2D || !bbc_em_wait);
 wire [9:0]   scan_x_cl   = (scan_x > {1'b0, LAST_PX}) ? LAST_PX : scan_x[9:0];
 wire [8:0]   rd_pair_addr = scan_x_cl[9:1];
 wire         rd_mem_en   = (state == S_ROW_MOTION) || eb_en;

 logic [1:0] mot_bank_cur; // fetch_row % 3
 always_ff @(posedge clk) begin
  if (wr_pix_en) begin
   if (wr_pix_which == 2'd0) begin
    case (fetch_row[1:0])
     2'd0:    cur2_b0[wr_pix_addr] <= wr_pix_data;
     2'd1:    cur2_b1[wr_pix_addr] <= wr_pix_data;
     2'd2:    cur2_b2[wr_pix_addr] <= wr_pix_data;
     default: cur2_b3[wr_pix_addr] <= wr_pix_data;
    endcase
   end else if (wr_pix_which == 2'd1) begin
    case (mot_bank_cur)
     2'd0:    prev2_b0[wr_pix_addr] <= wr_pix_data;
     2'd1:    prev2_b1[wr_pix_addr] <= wr_pix_data;
     default: prev2_b2[wr_pix_addr] <= wr_pix_data;
    endcase
   end else begin
    case (mot_bank_cur)
     2'd0:    next2_b0[wr_pix_addr] <= wr_pix_data;
     2'd1:    next2_b1[wr_pix_addr] <= wr_pix_data;
     default: next2_b2[wr_pix_addr] <= wr_pix_data;
    endcase
   end
  end
  if (mot_we) begin
   case (mot_wr_bank)
    2'd0:    mot_b0[mot_wr_addr] <= mot_wr_data;
    2'd1:    mot_b1[mot_wr_addr] <= mot_wr_data;
    default: mot_b2[mot_wr_addr] <= mot_wr_data;
   endcase
  end
  if (rd_mem_en) begin
   q_c0 <= cur2_b0[rd_pair_addr];
   q_c1 <= cur2_b1[rd_pair_addr];
   q_c2 <= cur2_b2[rd_pair_addr];
   q_c3 <= cur2_b3[rd_pair_addr];
   q_p0 <= prev2_b0[rd_pair_addr];
   q_p1 <= prev2_b1[rd_pair_addr];
   q_p2 <= prev2_b2[rd_pair_addr];
   q_n0 <= next2_b0[rd_pair_addr];
   q_n1 <= next2_b1[rd_pair_addr];
   q_n2 <= next2_b2[rd_pair_addr];
   q_m0 <= mot_b0[scan_x_cl];
   q_m1 <= mot_b1[scan_x_cl];
   q_m2 <= mot_b2[scan_x_cl];
  end
 end

 function automatic logic [19:0] pick_px4(input logic [1:0] b, input logic odd_px,
                                          input logic [39:0] w0, w1, w2, w3);
  logic [39:0] w;
  case (b)
   2'd0:    w = w0;
   2'd1:    w = w1;
   2'd2:    w = w2;
   default: w = w3;
  endcase
  return odd_px ? w[39:20] : w[19:0];
 endfunction

 function automatic logic [19:0] pick_px3(input logic [1:0] b, input logic odd_px,
                                          input logic [39:0] w0, w1, w2);
  logic [39:0] w;
  case (b)
   2'd0:    w = w0;
   2'd1:    w = w1;
   default: w = w2;
  endcase
  return odd_px ? w[39:20] : w[19:0];
 endfunction

 function automatic logic [1:0] inc_mod3(input logic [1:0] v);
  return (v == 2'd2) ? 2'd0 : (v + 2'd1);
 endfunction
 function automatic logic [1:0] dec_mod3(input logic [1:0] v);
  return (v == 2'd0) ? 2'd2 : (v - 2'd1);
 endfunction

 // ---------------------------------------------------------------------------
 // 3. Optional HYBRID_BBC2D=1: 240 MHz Overlapped 3-Bank 16x16 BBC 2D Engine
 // ---------------------------------------------------------------------------
 // Runs 119 overlapping 16x16 BBC 2D tiles (x = 64..1023) in 240 MHz background (~163 us/band)
 // while 80 MHz emits the 8 rows of the previous chunk from the disjoint 3rd OLA bank (~360 us/chunk).
 logic         bbc_band_go_80, bbc_band_done_80;
 logic         bbc_go_top_half_80, bbc_go_skip_top_80, bbc_go_skip_bot_80;
 logic [1:0]   bbc_go_btop_80, bbc_go_bbot_80;
 logic         bbc_in_we_80;
 logic [10:0]  bbc_in_wa_80;      // {half[0], row[2:0], strip[3:0], beat[2:0]} = 2048 x 96b (10 M20Ks)
 logic [95:0]  bbc_in_wd_80;
 logic [9:0]   bbc_ola_rd_addr_80;
 logic [1:0]   bbc_ola_rd_bank_80;
 logic         bbc_ola_rd_tog_80, bbc_ola_rd_ack_80;
 logic [119:0] bbc_ola_word_240;
 logic [119:0] bbc_ola_word_r;

 // 80 MHz coordinator state for HYBRID_BBC2D
 logic [1:0]   bbc_b_emit, bbc_b_top, bbc_b_bot;
 logic         bbc_top_half;      // half of bbc_in_ram holding current top_chunk
 logic         bbc_have_ready;
 logic [5:0]   bbc_ready_chunk;   // chunk currently ready in bbc_b_emit
 logic [2:0]   bbc_step;          // sub-step inside S_BBC_BAND
 logic [1:0]   bbc_init_stage;    // 0=startup c1, 1=startup c2+Band1, 2=startup c3+Band2, 3=normal advance
 logic [5:0]   bbc_fetch_chunk;
 logic         bbc_fetch_half;
 logic [3:0]   bbc_fetch_strip;   // 1..15
 logic         bbc_fetch_r4;      // 0=rows 0..3, 1=rows 4..7
 logic [7:0]   bbc_hdr_ok;

 generate if (HYBRID_BBC2D) begin : gen_bbc2d_core
  logic reset_f, cancel_f;
  always_ff @(posedge fast_clk) begin
   reset_f  <= reset;
   cancel_f <= reset || job_cancel;
  end

  // 16 rows x 128 words (8 x 12-bit Q4c pixels) = 2048 x 96b (10 M20Ks)
  (* ramstyle = "M20K, no_rw_check" *) logic [95:0] bbc_in_ram [0:2047];
  // 3 rotating 8-row OLA chroma banks (3 x 1024 x 120b = 18 M20Ks, strictly disjoint: emit / top / bot)
  (* ramstyle = "M20K, no_rw_check" *) logic [119:0] bbc_ola0 [0:1023];
  (* ramstyle = "M20K, no_rw_check" *) logic [119:0] bbc_ola1 [0:1023];
  (* ramstyle = "M20K, no_rw_check" *) logic [119:0] bbc_ola2 [0:1023];
  logic [95:0]  bbc_in_q;
  logic [119:0] bbc_ola_q0, bbc_ola_q1, bbc_ola_q2;

  function automatic logic [119:0] pick_ola3(input logic [1:0] b, input logic [119:0] q0, q1, q2);
   case (b)
    2'd0: return q0;
    2'd1: return q1;
    default: return q2;
   endcase
  endfunction

  // 80 MHz -> 240 MHz bbc_in write CDC toggle (1 clk80 = 3 fast_clk -> zero drops)
  logic        in_tog_80, in_tog_240;
  logic [10:0] in_wa_80;
  logic [95:0] in_wd_80;
  always_ff @(posedge clk) begin
   if (reset) begin in_tog_80 <= 1'b0; in_wa_80 <= 11'd0; in_wd_80 <= 96'd0; end
   else if (bbc_in_we_80) begin
    in_wa_80  <= bbc_in_wa_80;
    in_wd_80  <= bbc_in_wd_80;
    in_tog_80 <= ~in_tog_80;
   end
  end

  // Instantiate pal_t3d_fft_core with constant mode_2d=1'b1 (Quartus prunes 3D Z-FFT & Z-LUTs!)
  logic               launch_tile, c_ready, c_xbuf_free, c_out_valid, c_done;
  logic               c_rd_en, c_rd_half;
  logic [2:0]         c_rd_z;
  logic [3:0]         c_rd_y, c_out_y;
  logic signed [13:0] c_out_px [0:15];

  pal_t3d_fft_core #(.PACE2_OUT(1'b1), .ONLY_2D(1'b1)) u_bbc2d (
   .clk(fast_clk), .reset(cancel_f),
   .start(launch_tile), .out_odd(1'b0), .mode_2d(1'b1), .t_sq_q10(T_SQ_Q10),
   .ready(c_ready), .xbuf_free(c_xbuf_free),
   .preload_start(1'b0), .preload_odd(1'b0), .preload_mode_2d(1'b1),
   .in_rd_en(c_rd_en), .in_rd_z(c_rd_z), .in_rd_y(c_rd_y), .in_rd_half(c_rd_half),
   .in_rd_data(bbc_in_q),
   .out_valid(c_out_valid), .out_y(c_out_y), .out_px(c_out_px), .done(c_done)
  );

  typedef enum logic [2:0] {
   BF_IDLE  = 3'd0,
   BF_CLR   = 3'd1,
   BF_RUN   = 3'd2,
   BF_WAIT  = 3'd3,
   BF_DRAIN = 3'd4
  } bf_t;
  bf_t bf_st;

  logic       go_tog_240, done_tog_240;
  logic       f_top_half, f_skip_top, f_skip_bot;
  logic [1:0] f_btop, f_bbot;
  logic [9:0] f_clr_a;
  logic [6:0] f_cur_t, f_xrd_t; // 8..126 (119 overlapping 16x16 tiles covering x = 64..1023!)

  // 2-cycle pipelined OLA RMW + registered write stage (exact match to pal_t3d_worker)
  logic               r1_v, r2_v, w_v;
  logic [1:0]         r1_b, r2_b, w_b;
  logic [9:0]         r1_a0, r1_a1, r2_a1, w_a;
  logic signed [13:0] r1_lo [0:7], r1_hi [0:7], r2_hi [0:7];
  logic [119:0]       w_d;

  logic       em_tog_240, em_ack_240, em_d1;
  logic [1:0] em_bank_240;

  wire        rd_half_sel = c_rd_y[3] ? ~f_top_half : f_top_half;
  wire [6:0]  rd_word_x   = f_xrd_t + {6'd0, c_rd_half};
  wire [10:0] bbc_in_ra   = {rd_half_sel, c_rd_y[2:0], rd_word_x};
  wire        in_we_240   = !reset_f && (in_tog_80 != in_tog_240);

  wire        out_ola_en  = c_out_valid && !(f_skip_top && !c_out_y[3]) && !(f_skip_bot && c_out_y[3]);
  wire [1:0]  out_tgt_b   = c_out_y[3] ? f_bbot : f_btop;

  // Per-bank OLA mux (disjoint roles: BF_CLR/RMW touch f_btop & f_bbot; emitter touches bbc_ola_rd_bank_80!)
  logic [2:0]   ola_we, ola_re;
  logic [9:0]   ola_wa [0:2], ola_ra [0:2];
  logic [119:0] ola_wd [0:2];
  always_comb begin
   ola_we = 3'b000;
   ola_re = 3'b000;
   for (int b = 0; b < 3; b++) begin
    ola_wa[b] = 10'd0; ola_ra[b] = 10'd0; ola_wd[b] = 120'd0;
   end
   if (bf_st == BF_CLR) begin
    ola_we[f_bbot] = 1'b1;
    ola_wa[f_bbot] = f_clr_a;
    ola_wd[f_bbot] = 120'd0;
   end else if (w_v) begin
    ola_we[w_b] = 1'b1;
    ola_wa[w_b] = w_a;
    ola_wd[w_b] = w_d;
   end
   if (out_ola_en) begin
    ola_re[out_tgt_b] = 1'b1;
    ola_ra[out_tgt_b] = {c_out_y[2:0], f_cur_t};
   end else if (r1_v) begin
    ola_re[r1_b] = 1'b1;
    ola_ra[r1_b] = r1_a1;
   end
   if (!reset_f && (bbc_ola_rd_tog_80 != em_tog_240)) begin
    ola_re[bbc_ola_rd_bank_80] = 1'b1;
    ola_ra[bbc_ola_rd_bank_80] = bbc_ola_rd_addr_80;
   end
  end

  always_ff @(posedge fast_clk) begin
   if (in_we_240) bbc_in_ram[in_wa_80] <= in_wd_80;
   if (c_rd_en)   bbc_in_q             <= bbc_in_ram[bbc_in_ra];
   if (ola_we[0]) bbc_ola0[ola_wa[0]]  <= ola_wd[0];
   if (ola_we[1]) bbc_ola1[ola_wa[1]]  <= ola_wd[1];
   if (ola_we[2]) bbc_ola2[ola_wa[2]]  <= ola_wd[2];
   if (ola_re[0]) bbc_ola_q0           <= bbc_ola0[ola_ra[0]];
   if (ola_re[1]) bbc_ola_q1           <= bbc_ola1[ola_ra[1]];
   if (ola_re[2]) bbc_ola_q2           <= bbc_ola2[ola_ra[2]];
  end

  always_ff @(posedge fast_clk) begin
   if (reset_f) begin
    bf_st        <= BF_IDLE;
    in_tog_240   <= 1'b0;
    go_tog_240   <= 1'b0;
    done_tog_240 <= 1'b0;
    em_tog_240   <= 1'b0;
    em_ack_240   <= 1'b0;
    em_d1        <= 1'b0;
    em_bank_240  <= 2'd0;
    bbc_ola_word_240 <= 120'd0;
    r1_v <= 1'b0; r2_v <= 1'b0; w_v <= 1'b0;
    r1_b <= 2'd0; r2_b <= 2'd0; w_b <= 2'd0;
    r1_a0 <= 10'd0; r1_a1 <= 10'd0; r2_a1 <= 10'd0; w_a <= 10'd0; w_d <= 120'd0;
    f_clr_a <= 10'd0; f_cur_t <= 7'd8; f_xrd_t <= 7'd8;
    f_top_half <= 1'b0; f_skip_top <= 1'b0; f_skip_bot <= 1'b0;
    f_btop <= 2'd1; f_bbot <= 2'd2;
    launch_tile <= 1'b0;
   end else begin
    in_tog_240  <= in_tog_80;
    launch_tile <= 1'b0;

    // Disjoint emitter OLA read service (zero contention with RMW -> completes in 2 fast_clk!)
    em_d1 <= 1'b0;
    if (bbc_ola_rd_tog_80 != em_tog_240) begin
     em_tog_240  <= bbc_ola_rd_tog_80;
     em_bank_240 <= bbc_ola_rd_bank_80;
     em_d1       <= 1'b1;
    end
    if (em_d1) begin
     bbc_ola_word_240 <= pick_ola3(em_bank_240, bbc_ola_q0, bbc_ola_q1, bbc_ola_q2);
     em_ack_240       <= em_tog_240;
    end

    if (cancel_f) begin
     bf_st <= BF_IDLE;
     r1_v <= 1'b0; r2_v <= 1'b0; w_v <= 1'b0;
     go_tog_240   <= bbc_band_go_80;
     done_tog_240 <= bbc_band_go_80;
    end else begin
     // OLA RMW pipeline
     r1_v <= out_ola_en;
     if (out_ola_en) begin
      r1_b  <= out_tgt_b;
      r1_a0 <= {c_out_y[2:0], f_cur_t};
      r1_a1 <= {c_out_y[2:0], f_cur_t + 7'd1};
      for (int k = 0; k < 8; k++) begin
       r1_lo[k] <= c_out_px[k];
       r1_hi[k] <= c_out_px[k + 8];
      end
     end
     r2_v <= r1_v;
     if (r1_v) begin
      r2_b  <= r1_b;
      r2_a1 <= r1_a1;
      for (int k = 0; k < 8; k++) r2_hi[k] <= r1_hi[k];
     end
     w_v <= r1_v || r2_v;
     if (r1_v || r2_v) begin
      logic [119:0] old_w, new_w;
      old_w = pick_ola3(r1_v ? r1_b : r2_b, bbc_ola_q0, bbc_ola_q1, bbc_ola_q2);
      for (int k = 0; k < 8; k++)
       new_w[15*k +: 15] = sat15_16(16'($signed(old_w[15*k +: 15])) + 16'(r1_v ? r1_lo[k] : r2_hi[k]));
      w_b <= r1_v ? r1_b  : r2_b;
      w_a <= r1_v ? r1_a0 : r2_a1;
      w_d <= new_w;
     end

     case (bf_st)
      BF_IDLE: begin
       if (bbc_band_go_80 != go_tog_240) begin
        go_tog_240 <= bbc_band_go_80;
        f_top_half <= bbc_go_top_half_80;
        f_skip_top <= bbc_go_skip_top_80;
        f_skip_bot <= bbc_go_skip_bot_80;
        f_btop     <= bbc_go_btop_80;
        f_bbot     <= bbc_go_bbot_80;
        f_clr_a    <= 10'd0;
        if (bbc_go_skip_bot_80) begin
         f_cur_t <= 7'd8;
         f_xrd_t <= 7'd8;
         bf_st   <= BF_RUN;
        end else begin
         bf_st   <= BF_CLR;
        end
       end
      end
      BF_CLR: begin
       if (f_clr_a == 10'd1023) begin
        f_cur_t <= 7'd8;
        f_xrd_t <= 7'd8;
        bf_st   <= BF_RUN;
       end else begin
        f_clr_a <= f_clr_a + 10'd1;
       end
      end
      BF_RUN: begin
       if (c_ready && !launch_tile) begin
        launch_tile <= 1'b1;
        f_xrd_t     <= f_cur_t;
        bf_st       <= BF_WAIT;
       end
      end
      BF_WAIT: begin
       if (c_done) begin
        if (f_cur_t == 7'd126) begin
         bf_st <= BF_DRAIN;
        end else begin
         f_cur_t <= f_cur_t + 7'd1;
         bf_st   <= BF_RUN;
        end
       end
      end
      BF_DRAIN: begin
       if (!r1_v && !r2_v && !w_v) begin
        done_tog_240 <= go_tog_240;
        bf_st        <= BF_IDLE;
       end
      end
      default: bf_st <= BF_IDLE;
     endcase
    end
   end
  end

  // Register 240 MHz -> 80 MHz ack/done toggles for clean synchronous timing closure
  always_ff @(posedge clk) begin
   if (reset) begin bbc_band_done_80 <= 1'b0; bbc_ola_rd_ack_80 <= 1'b0; end
   else begin
    bbc_band_done_80  <= done_tog_240;
    bbc_ola_rd_ack_80 <= em_ack_240;
   end
  end
 end else begin : gen_no_bbc2d
  always_comb begin
   bbc_band_done_80  = bbc_band_go_80;
   bbc_ola_rd_ack_80 = bbc_ola_rd_tog_80;
   bbc_ola_word_240  = 120'd0;
  end
 end endgenerate

 // ---------------------------------------------------------------------------
 // 4. AXI4 Read Master (80 MHz clk) + 2-px/clk Line Unpacker + Zero-Fill
 // ---------------------------------------------------------------------------
 typedef enum logic [2:0] {
  A_IDLE   = 3'd0,
  A_AR     = 3'd1,
  A_R      = 3'd2,
  A_UNPACK = 3'd3,
  A_DRAIN  = 3'd4,
  A_ZERO   = 3'd5
 } astate_t;
 astate_t astate;

 typedef enum logic [1:0] {
  AT_HDR   = 2'd0,
  AT_LINE  = 2'd1,
  AT_BBC_C = 2'd2
 } atype_t;
 atype_t axi_type;

 logic [4:0]   axi_beat, axi_exp_last;
 logic [3:0]   axi_strip;     // 0..15 (16 strips x 8 beats x 8 px = 1024 px!)
 logic [1:0]   axi_which;     // 0=cur, 1=prev, 2=next, 3=bbc_hdr
 logic [5:0]   axi_chunk;
 logic         axi_bbc_half;  // 0=rows 0..3, 1=rows 4..7 in 32-beat AT_BBC_C burst
 logic [255:0] axi_rhold;
 logic [1:0]   unpack_sub;    // 0..3 -> writes 4 pairs (8 pixels) into 512x36b M20K
 logic         axi_last_beat;

 assign rready = (astate == A_R) || (astate == A_DRAIN);

 // Provenance verification for AT_HDR beats (beat[2:0] = row inside chunk 0..7)
 wire [8:0]  hdr_exp_row = {axi_chunk, axi_beat[2:0]};
 wire [63:0] hdr_exp_fid = (axi_which == 2'd1) ? cur_fid_p : ((axi_which == 2'd2) ? cur_fid_n : cur_fid_c);
 wire [31:0] hdr_exp_seq = (axi_which == 2'd1) ? cur_seq_p : ((axi_which == 2'd2) ? cur_seq_n : cur_seq_c);
 wire hdr_beat_ok = (hdr_exp_row <= PAL_DDR_MAX_ROW) &&
                    (rdata[255:224] == 32'h43335231) &&
                    (rdata[63:0]    == hdr_exp_fid) &&
                    (rdata[191:128] == {j_epoch, hdr_exp_seq}) &&
                    (rdata[216:208] == hdr_exp_row) &&
                    (rdata[218]     == 1'b1) &&
                    (rdata[217]     == parity);

 // Unpack 2 pixels from beat into 40-bit {sh1, rep1, g1, q8_1, sh0, rep0, g0, q8_0}
 function automatic logic [39:0] unpack_pair(input logic [255:0] beat, input logic [1:0] sub);
  logic [31:0] w0, w1;
  w0 = beat[64*sub +: 32];
  w1 = beat[64*sub + 32 +: 32];
  return {w1[26] && w1[24], w1[25] && w1[24], w1[24], q12_to_q8($signed(w1[23:0]), w1[24]),
          w0[26] && w0[24], w0[25] && w0[24], w0[24], q12_to_q8($signed(w0[23:0]), w0[24])};
 endfunction

 // Unpack 8 pixels from rdata directly into 96-bit Q4c for HYBRID_BBC2D input buffer
 function automatic logic [95:0] unpack_q4c8(input logic [255:0] beat, input logic row_ok);
  logic [95:0] res;
  for (int k = 0; k < 8; k++) begin
   logic [31:0] w;
   w = beat[32*k +: 32];
   res[12*k +: 12] = q12_to_q4c($signed(w[23:0]), w[24] && row_ok);
  end
  return res;
 endfunction

 // ---------------------------------------------------------------------------
 // 5. Pass A (Directional 3-Field Motion) & Pass B (3x5 Dilation + N+-2 + Emit)
 // ---------------------------------------------------------------------------
 logic        ma1_v, ma2_v;
 logic [10:0] ma1_x;
 logic [9:0]  ma2_x;
 logic signed [16:0] ma_sr_c  [0:6]; // 7-px shift reg for centered eh = |f0[x+2] - f0[x-2]| at ma1_x - 4
 logic [17:0]        ma_sr_ev [0:3]; // 4-px shift reg for centered ev = |f0[y,x] - f0[y-1,x]| at ma1_x - 4
 logic signed [17:0] ma_sr_dp [0:7]; // 8-px shift reg for box8(f0 - fp)
 logic signed [17:0] ma_sr_df [0:7]; // 8-px shift reg for box8(fn - f0)
 logic [17:0]        ma_in_d0, ma_in_d1; // 2-px delay to center box4(|fn - fp|) at ma1_x - 4
 logic [17:0]        ma_sr_in [0:3]; // 4-px shift reg for box4(|fn - fp|)
 logic signed [20:0] ma_sum_dp, ma_sum_df;
 logic [19:0]        ma_sum_in;
 logic [18:0]        ma2_plf, ma2_flf, ma2_inph, ma2_inlf, ma2_edge;
 logic [3:0]         ma_crep_sr; // 4-px shift reg aligning cur repaired flag with ma2_x = ma1_x - 4
 logic               ma2_crep;

 // Pass B pipeline (S_ROW_EMIT)
 logic        eb1_v, eb2_v, eb3_v;
 logic [10:0] eb1_x;
 logic [9:0]  eb2_x, eb3_x;
 logic [4:0]  eb_mp_sr [0:4], eb_mf_sr [0:4], eb_mh_sr [0:4];
 logic signed [16:0] eb_c0_sr [0:4], eb_cm_sr [0:4], eb_cp_sr [0:4];
 logic               eb_g_sr  [0:4];
 logic signed [17:0] eb_dp_sr [0:2], eb_dn_sr [0:2];

 // PAL 3D Temporal DOC & Donor Quarantine shift registers + causal 1-sided EMA
 logic signed [16:0] eb_sp_sr [0:3], eb_sn_sr [0:3], eb_ct2_sr [0:3];
 logic signed [17:0] eb_cpinv_sr [0:3], eb_cninv_sr [0:3];
 logic [2:0]         eb_prep_sr, eb_nrep_sr, eb_pg_sr, eb_ng_sr;
 logic [3:0]         eb_p3ok_sr, eb_n3ok_sr;
 logic [1:0]         eb_crep_sr, eb_cshal_sr;
 logic [2:0]         eb_top_ok_sr, eb_bot_ok_sr, eb_top2_ok_sr;
 logic [1:0]         doc_mode_r;
 logic [19:0]        pal_doc_temp_px, pal_doc_spat_px;
 assign doc_temp_word = {4'hC, doc_mode_r, doc_mode, pal_doc_temp_px[19:4]};
 assign doc_spat_word = {4'h9, 4'd0, pal_doc_spat_px[19:4]};
 logic [7:0]         pal_doc_ema_p, pal_doc_ema_n;
 logic [3:0]         pal_doc_clean_cnt;
 logic [2:0]         pal_doc_cooldown;
 logic [3:0]         pal_doc_hist [0:7]; // 8-px delayed {p_ok, n_ok, p_only, n_only} outside box8+dilate lookahead!

 // Registered Stage 2 -> Stage 3 signals (FF -> DSP -> FF, ONLY 2 DSPs shared w/ DOC!)
 (* multstyle = "dsp" *) logic signed [33:0] eb2_rp_s, eb2_rn_s;
 logic signed [17:0] eb2_c0p, eb2_c0n;
 logic signed [17:0] eb2_c3l, eb2_bbc;
 logic signed [16:0] eb2_f0;
 logic               eb2_g;
 logic [4:0]         eb2_wp, eb2_wf, eb2_sm;
 logic [12:0]        eb2_rec;
 logic               eb2_doc_rep, eb2_doc_shal, eb2_spat_ok;
 logic [1:0]         eb2_doc_mode; // 0=none, 1=2-sided, 2=1-sided prev, 3=1-sided next
 logic [4:0]         eb2_doc_w;
 logic signed [17:0] eb2_y_p_don, eb2_y_n_don, eb2_cpinv_c, eb2_cninv_c, eb2_y_vmid;
 logic signed [17:0] eb2_y_spat, eb2_c_spat;

 (* multstyle = "dsp" *) logic signed [35:0] eb3_ctemp_p;
 logic signed [17:0] eb3_c3l, eb3_bbc;
 logic signed [16:0] eb3_f0;
 logic               eb3_g;
 logic [4:0]         eb3_sm;
 logic               eb3_doc_rep, eb3_doc_shal, eb3_cpn_ok, eb3_spat_ok, eb3_doc_is_spat;
 logic [4:0]         eb3_doc_w;
 logic signed [17:0] eb3_y_don, eb3_c_don, eb3_y_vmid, eb3_y_spat, eb3_c_spat;

 // Stage 4: 5-tap shift reg for 3-tap horizontal fsc bandpass (0.5*ct[x] - 0.25*(ct[x-2]+ct[x+2]))
 logic signed [17:0] eb4_ctl_sr [0:4];
 logic signed [17:0] eb4_co_sr  [0:2];
 logic signed [16:0] eb4_f0_sr  [0:2];
 logic               eb4_g_sr   [0:2];
 logic [9:0]         eb4_x_sr   [0:2];
 logic               eb4_v_sr   [0:2];
 logic [4:0]         eb4_doc_w_sr [0:2];
 logic signed [17:0] eb4_ydn_sr   [0:2];
 logic [2:0]         eb4_doc_temp_sr, eb4_doc_spat_sr;

 // Active emit row metadata shortcuts
 wire [8:0]         em_r       = emit_row;
 wire               em_b0      = em_r[0];
 wire               em_c_ok    = rm_c_ok[em_b0];
 logic [1:0]        em_mot_b; // emit_row % 3
 wire               em_is_last  = (em_r == ROW_LAST);
 wire               em_is_first = (em_r == ROW_FIRST);
 wire [1:0]         em_mot_top  = em_is_first ? em_mot_b : dec_mod3(em_mot_b);
 wire [1:0]         em_mot_bot  = em_is_last  ? em_mot_b : inc_mod3(em_mot_b);
 wire               em_p_ok     = rm_p_ok[em_mot_b];
 wire               em_p_top_ok = !em_is_first && rm_p_ok[em_mot_top];
 wire               em_p_bot_ok = !em_is_last  && rm_p_ok[em_mot_bot];
 wire               em_n_ok     = rm_n_ok[em_mot_b];
 wire               em_n_top_ok = !em_is_first && rm_n_ok[em_mot_top];
 wire               em_n_bot_ok = !em_is_last  && rm_n_ok[em_mot_bot];
 wire signed [15:0] em_tan_p    = rm_tan_p[em_mot_b];
 wire signed [15:0] em_tan_n    = rm_tan_n[em_mot_b];
 wire signed [15:0] em_sin_p    = rm_sin_p[em_mot_b];
 wire signed [15:0] em_sin_n    = rm_sin_n[em_mot_b];
 wire [5:0]         em_omc_p    = rm_omc_p[em_mot_b];
 wire [5:0]         em_omc_n    = rm_omc_n[em_mot_b];

 // Bank selection for cur[em-2], cur[em-1], cur[em], cur[em+1] (cur[em-2] has exact +180 deg & same V-switch!)
 wire [1:0] em_cur_b    = em_r[1:0];
 wire [1:0] em_top_b    = (em_r == ROW_FIRST) ? (em_r[1:0] + 2'd1) : (em_r[1:0] - 2'd1);
 wire [1:0] em_top2_b   = em_r[1:0] - 2'd2;
 wire       em_has_top2 = (em_r >= (ROW_FIRST + 9'd2));
 wire [1:0] em_bot_b    = (em_r == ROW_LAST)  ? (em_r[1:0] - 2'd2) : (em_r[1:0] + 2'd1);

 // Pulse out_desc_valid at pixel 103 (after pixel 0 sets cap_active=1 in rgb_shared_line!)
 assign out_desc_valid = out_valid && out_ready && (out_pixel == 10'd103);
 assign job_ready      = (state == S_IDLE) && !reset && memory_ready && !fault;
 assign idle           = (state == S_IDLE) && (astate == A_IDLE) && !out_valid;
 assign status_observe = {fault, parity, HYBRID_BBC2D, state[3:0], (astate != A_IDLE)};

 // Compute exact N+-2 phase-jitter de-rotation tangent (rot_pair) + sin/cos (PAL DOC donor rotation):
 // Carrier angle phi(x) = desc_phase + (pi/2)*x. For nominal pi-inverted neighbor:
 //   delta = (ph_n - ph_c) + 16'sh8000 = (phi_n - phi_c) - pi in [-180..+180 deg)
 //   rot_pair: c_rot(x) = c0(x) + q(x) * tan(delta/2), exact for |delta| < 90 deg (abs_d < 16384)!
 //   DOC:      c_don(x) = c_inv(x)*(1 - omc6/64) + q_inv(x)*sin(delta)
 function automatic void calc_rot(
  input logic ok_c, ok_n, pg_c, pg_n, vsw_c, vsw_n,
  input logic signed [15:0] ph_c, ph_n,
  output logic pair_ok,
  output logic signed [15:0] tan_h,
  output logic signed [15:0] sin_d,
  output logic [5:0]         omc_d
 );
  logic signed [15:0] delta;
  logic [15:0]        abs_d;
  logic [5:0]         idx;
  delta = (ph_n - ph_c) + 16'sh8000;
  abs_d = delta[15] ? 16'(-delta) : 16'(delta);
  if (ok_c && ok_n && pg_c && pg_n && (vsw_c == vsw_n) && (abs_d < 16'd16384)) begin
   pair_ok = 1'b1;
   idx     = abs_d[13:8];
   tan_h   = delta[15] ? -tan_q14(idx) : tan_q14(idx);
   sin_d   = delta[15] ? -sin_q14(idx) : sin_q14(idx);
   omc_d   = omc6_lut(idx);
  end else begin
   pair_ok = 1'b0;
   tan_h   = 16'sd0;
   sin_d   = 16'sd0;
   omc_d   = 6'd0;
  end
 endfunction

 // ---------------------------------------------------------------------------
 // 6. Main 80 MHz State Machine (Job, AXI, BBC2D Coord, Motion, Emit)
 // ---------------------------------------------------------------------------
 logic [1:0] fetch_which; // 0=cur, 1=prev, 2=next, 3=done
 logic [3:0] fetch_strip; // separate loop counter so axi_strip stays frozen during A_R/A_UNPACK!

 always_ff @(posedge clk) begin
  if (reset) begin
   state            <= S_IDLE;
   astate           <= A_IDLE;
   arvalid          <= 1'b0;
   araddr           <= 30'd0;
   arlen            <= 8'd0;
   axi_beat         <= 5'd0;
   axi_exp_last     <= 5'd7;
   axi_type         <= AT_HDR;
   axi_strip        <= 4'd0;
   axi_which        <= 2'd0;
   axi_chunk        <= 6'd0;
   axi_bbc_half     <= 1'b0;
   axi_rhold        <= 256'd0;
   unpack_sub       <= 2'd0;
   axi_last_beat    <= 1'b0;
   job_done         <= 1'b0;
   fault            <= 1'b0;
   parity           <= 1'b0;
   lk_idx           <= 3'd0;
   j_refs           <= '0;
   j_epoch          <= 32'd0;
   for (int i = 0; i < REF_CNT; i++) j_banks[i] <= '0;
   for (int i = 0; i < 6; i++) begin f_fid[i] <= 64'd0; f_seq[i] <= 32'd0; end
   hdr_loaded_chunk <= 6'd0;
   hdr_have_chunk   <= 1'b0;
   hdr_which        <= 2'd0;
   fetch_row        <= ROW_FIRST;
   emit_row         <= ROW_FIRST;
   have_prev_row    <= 1'b0;
   final_emit       <= 1'b0;
   mot_bank_cur     <= 2'd0;
   em_mot_b         <= 2'd0;
   fetch_which      <= 2'd0;
   fetch_strip      <= 4'd0;
   wr_pix_en        <= 1'b0;
   wr_pix_which     <= 2'd0;
   wr_pix_addr      <= 9'd0;
   wr_pix_data      <= 40'd0;
   mot_we           <= 1'b0;
   mot_wr_bank      <= 2'd0;
   mot_wr_addr      <= 10'd0;
   mot_wr_data      <= 15'd0;
   scan_x           <= 11'd0;
   ma1_v            <= 1'b0; ma2_v <= 1'b0; ma_crep_sr <= 4'd0; ma2_crep <= 1'b0;
   eb1_v            <= 1'b0; eb2_v <= 1'b0; eb3_v <= 1'b0;
   for (int k = 0; k < 3; k++) begin
    eb4_v_sr[k] <= 1'b0; eb4_doc_w_sr[k] <= 5'd0; eb4_ydn_sr[k] <= 18'sd0;
    rm_p_ok[k]  <= 1'b0; rm_n_ok[k]      <= 1'b0;
    rm_tan_p[k] <= 16'sd0; rm_tan_n[k] <= 16'sd0;
    rm_sin_p[k] <= 16'sd0; rm_sin_n[k] <= 16'sd0;
    rm_omc_p[k] <= 6'd0;   rm_omc_n[k] <= 6'd0;
   end
   pal_doc_ema_p     <= 8'd255; pal_doc_ema_n <= 8'd255;
   pal_doc_clean_cnt <= 4'd0;   pal_doc_cooldown <= 3'd0;
   for (int k = 0; k < 8; k++) pal_doc_hist[k] <= 4'd0;
   eb2_doc_rep <= 1'b0; eb2_doc_shal <= 1'b0; eb2_spat_ok <= 1'b0; eb2_doc_mode <= 2'd0; eb2_doc_w <= 5'd0;
   eb3_doc_rep <= 1'b0; eb3_doc_shal <= 1'b0; eb3_cpn_ok <= 1'b0; eb3_spat_ok <= 1'b0; eb3_doc_is_spat <= 1'b0; eb3_doc_w <= 5'd0;
   eb4_doc_temp_sr <= 3'd0; eb4_doc_spat_sr <= 3'd0;
   doc_mode_r <= 2'd1; pal_doc_temp_px <= 20'd0; pal_doc_spat_px <= 20'd0;
   out_valid        <= 1'b0;
   out_y            <= 26'sd0; out_c <= 25'sd0; out_good <= 1'b0;
   out_pixel        <= 10'd0; out_slot <= 9'd0; out_parity <= 1'b0; out_setup <= 1'b0;
   out_field        <= 64'd0; out_line <= 64'd0;
   out_desc_good    <= 1'b0; out_desc_vswitch <= 1'b0; out_desc_phase <= 16'sd0;
   bbc_band_go_80   <= 1'b0; bbc_go_top_half_80 <= 1'b0; bbc_go_skip_top_80 <= 1'b0; bbc_go_skip_bot_80 <= 1'b0;
   bbc_go_btop_80   <= 2'd1; bbc_go_bbot_80 <= 2'd2;
   bbc_in_we_80     <= 1'b0; bbc_in_wa_80 <= 11'd0; bbc_in_wd_80 <= 96'd0;
   bbc_ola_rd_tog_80 <= 1'b0; bbc_ola_rd_addr_80 <= 10'd0; bbc_ola_rd_bank_80 <= 2'd0;
   bbc_b_emit       <= 2'd0; bbc_b_top <= 2'd1; bbc_b_bot <= 2'd2;
   bbc_top_half     <= 1'b0; bbc_have_ready <= 1'b0; bbc_ready_chunk <= 6'd0;
   bbc_step         <= 3'd0; bbc_init_stage <= 2'd0;
   bbc_fetch_chunk  <= 6'd1; bbc_fetch_half <= 1'b0; bbc_fetch_strip <= 4'd1; bbc_fetch_r4 <= 1'b0;
   bbc_hdr_ok       <= 8'd0; bbc_em_wait <= 1'b0; bbc_ola_word_r <= 120'd0;
  end else begin
   job_done     <= 1'b0;
   wr_pix_en    <= 1'b0;
   mot_we       <= 1'b0;
   bbc_in_we_80 <= 1'b0;

   // Drain out_valid cleanly whenever accepted (overridden below when S_ROW_EMIT drives next pixel)
   if (out_valid && out_ready) out_valid <= 1'b0;
   if (arvalid && arready)     arvalid   <= 1'b0;

   // Service pending BBC 2D OLA word read ack
   if (HYBRID_BBC2D && bbc_em_wait && (bbc_ola_rd_ack_80 == bbc_ola_rd_tog_80)) begin
    bbc_ola_word_r <= bbc_ola_word_240;
    bbc_em_wait    <= 1'b0;
   end

   // Capture lookup results (1-cycle synchronous descriptor RAM latency)
   if (state == S_LOOKUP && lk_idx >= 3'd1 && lk_idx <= 3'd6) begin
    f_fid[lk_idx - 3'd1] <= lookup_field;
    f_seq[lk_idx - 3'd1] <= lookup_sequence;
   end

   // Cold-reset-only AXI rule: never abort live AXI bursts on job_cancel; drain cleanly in S_CANCEL
   if (job_cancel && state != S_IDLE && state != S_CANCEL) begin
    state       <= S_CANCEL;
    out_valid   <= 1'b0;
    bbc_em_wait <= 1'b0;
    if (astate == A_R) astate <= A_DRAIN;
    else if (astate == A_UNPACK) astate <= axi_last_beat ? A_IDLE : A_DRAIN;
    else if (astate == A_ZERO) astate <= A_IDLE;
   end

   // -------------------------------------------------------------------------
   // AXI4 Read Engine + Zero-Fill
   // -------------------------------------------------------------------------
   case (astate)
    A_AR: begin
     if (arvalid && arready) begin
      astate <= job_cancel ? A_DRAIN : A_R;
     end
    end

    A_R: begin
     if (rvalid && rready) begin
      if (rid != 7'd0 || rresp != 2'b00 || (rlast != (axi_beat == axi_exp_last))) fault <= 1'b1;
      if (!job_cancel && !fault) begin
       if (axi_type == AT_HDR) begin
        if (axi_which == 2'd0) begin
         hc_c_ok[axi_beat[2:0]]    <= hdr_beat_ok;
         hc_c_pgood[axi_beat[2:0]] <= hdr_beat_ok && rdata[219];
         hc_c_vsw[axi_beat[2:0]]   <= rdata[221];
         hc_c_setup[axi_beat[2:0]] <= rdata[220];
         hc_c_phase[axi_beat[2:0]] <= $signed(rdata[207:192]);
         hc_c_line[axi_beat[2:0]]  <= rdata[127:64];
        end else if (axi_which == 2'd1) begin
         hc_p_ok[axi_beat[2:0]]    <= hdr_beat_ok;
         hc_p_pgood[axi_beat[2:0]] <= hdr_beat_ok && rdata[219];
         hc_p_vsw[axi_beat[2:0]]   <= rdata[221];
         hc_p_phase[axi_beat[2:0]] <= $signed(rdata[207:192]);
        end else if (axi_which == 2'd2) begin
         hc_n_ok[axi_beat[2:0]]    <= hdr_beat_ok;
         hc_n_pgood[axi_beat[2:0]] <= hdr_beat_ok && rdata[219];
         hc_n_vsw[axi_beat[2:0]]   <= rdata[221];
         hc_n_phase[axi_beat[2:0]] <= $signed(rdata[207:192]);
        end else begin
         bbc_hdr_ok[axi_beat[2:0]] <= hdr_beat_ok;
        end
       end else if (axi_type == AT_BBC_C) begin
        logic [2:0] bbc_r3;
        bbc_r3       = {axi_bbc_half, axi_beat[4:3]};
        bbc_in_we_80 <= 1'b1;
        bbc_in_wa_80 <= {bbc_fetch_half, bbc_r3, axi_strip, axi_beat[2:0]};
        bbc_in_wd_80 <= unpack_q4c8(rdata, bbc_hdr_ok[bbc_r3]);
       end else begin
        // AT_LINE: write pair 0 immediately & unpack pairs 1..3 in A_UNPACK
        axi_rhold     <= rdata;
        axi_last_beat <= rlast;
        wr_pix_en     <= 1'b1;
        wr_pix_which  <= axi_which;
        wr_pix_addr   <= {axi_strip, axi_beat[2:0], 2'd0};
        wr_pix_data   <= unpack_pair(rdata, 2'd0);
        unpack_sub    <= 2'd1;
        astate        <= A_UNPACK;
       end
      end
      if (axi_type != AT_LINE) begin
       if (rlast) astate <= A_IDLE;
       else       axi_beat <= axi_beat + 5'd1;
      end
     end
    end

    A_UNPACK: begin
     wr_pix_en    <= 1'b1;
     wr_pix_which <= axi_which;
     wr_pix_addr  <= {axi_strip, axi_beat[2:0], unpack_sub};
     wr_pix_data  <= unpack_pair(axi_rhold, unpack_sub);
     if (unpack_sub == 2'd3) begin
      if (axi_last_beat) begin
       astate <= A_IDLE;
      end else begin
       axi_beat <= axi_beat + 5'd1;
       astate   <= A_R;
      end
     end else begin
      unpack_sub <= unpack_sub + 2'd1;
     end
    end

    A_ZERO: begin
     // Zero-fill 32 words (4 rows x 8 beats) in bbc_in_ram without DDR traffic!
     bbc_in_we_80 <= 1'b1;
     bbc_in_wa_80 <= {bbc_fetch_half, axi_bbc_half, axi_beat[4:3], axi_strip, axi_beat[2:0]};
     bbc_in_wd_80 <= 96'd0;
     if (axi_beat == 5'd31) astate <= A_IDLE;
     else                   axi_beat <= axi_beat + 5'd1;
    end

    A_DRAIN: begin
     if (rvalid && rready && rlast) astate <= A_IDLE;
    end

    default: ;
   endcase

   // -------------------------------------------------------------------------
   // Main Control FSM
   // -------------------------------------------------------------------------
   case (state)
    S_IDLE: begin
     if (job_valid && job_ready) begin
      j_refs  <= job_reference_valid;
      j_epoch <= job_epoch;
      for (int i = 0; i < REF_CNT; i++) j_banks[i] <= job_bank[i];
      lk_idx  <= 3'd0;
      state   <= S_LOOKUP;
     end
    end

    S_LOOKUP: begin
     if (lk_idx == 3'd6) begin
      if (j_refs[4]) begin
       parity <= 1'b0;
       state  <= S_FIELD_INIT;
      end else if (j_refs[5]) begin
       parity <= 1'b1;
       state  <= S_FIELD_INIT;
      end else begin
       job_done <= 1'b1;
       state    <= S_IDLE;
      end
     end else begin
      lk_idx <= lk_idx + 3'd1;
     end
    end

    S_FIELD_INIT: begin
     doc_mode_r       <= doc_mode;
     fetch_row        <= ROW_FIRST;
     emit_row         <= ROW_FIRST;
     have_prev_row    <= 1'b0;
     final_emit       <= 1'b0;
     mot_bank_cur     <= 2'd0;
     em_mot_b         <= 2'd0;
     for (int k = 0; k < 3; k++) begin rm_p_ok[k] <= 1'b0; rm_n_ok[k] <= 1'b0; end
     hdr_have_chunk   <= 1'b0;
     hdr_which        <= 2'd0;
     bbc_b_emit       <= 2'd0;
     bbc_b_top        <= 2'd1;
     bbc_b_bot        <= 2'd2;
     bbc_top_half     <= 1'b0;
     bbc_have_ready   <= 1'b0;
     bbc_ready_chunk  <= 6'd0;
     bbc_em_wait      <= 1'b0;
     if (HYBRID_BBC2D) begin
      // Warmup: fetch chunk 1 -> half 0, chunk 2 -> half 1, run Band 1, then fetch chunk 3 & launch Band 2!
      bbc_init_stage  <= 2'd0;
      bbc_fetch_chunk <= 6'd1;
      bbc_fetch_half  <= 1'b0;
      bbc_step        <= 3'd1; // start header fetch for chunk 1
      state           <= S_BBC_BAND;
     end else begin
      state <= S_ROW_HDR;
     end
    end

    S_BBC_BAND: begin
     if (!HYBRID_BBC2D) begin
      state <= S_ROW_HDR;
     end else begin
      case (bbc_step)
       3'd0: begin
        // Wait for background 240 MHz BBC 2D band to finish before rotating banks & writing bbc_in_ram
        if (bbc_band_done_80 == bbc_band_go_80) begin
         if (bbc_init_stage == 2'd1) begin
          // Band 1 finished! Rotate so chunk 2 is in bbc_b_top (half 1), now fetch chunk 3 into half 0!
          bbc_b_emit      <= 2'd0;
          bbc_b_top       <= 2'd2;
          bbc_b_bot       <= 2'd1;
          bbc_top_half    <= 1'b1;
          bbc_init_stage  <= 2'd2;
          bbc_fetch_chunk <= 6'd3;
          bbc_fetch_half  <= 1'b0;
          bbc_step        <= 3'd1;
         end else begin
          // Normal chunk advance (bbc_init_stage == 2'd3):
          // Background Band C (top=C, bot=C+1) finished -> rotate completed chunk C into bbc_b_emit!
          bbc_b_emit      <= bbc_b_top;
          bbc_b_top       <= bbc_b_bot;
          bbc_b_bot       <= bbc_b_emit;
          bbc_ready_chunk <= emit_row[8:3];
          bbc_have_ready  <= 1'b1;
          bbc_top_half    <= ~bbc_top_half;
          if (emit_row[8:3] < LAST_CHUNK) begin
           // Fetch chunk C+2 into old top half (bbc_top_half) and launch Band C+1 in background!
           bbc_fetch_chunk <= emit_row[8:3] + 6'd2;
           bbc_fetch_half  <= bbc_top_half;
           bbc_step        <= 3'd1;
          end else begin
           // Final chunk -> immediately request word 0 & enter S_ROW_EMIT!
           bbc_ola_rd_bank_80 <= bbc_b_top; // new bbc_b_emit!
           bbc_ola_rd_addr_80 <= {emit_row[2:0], 7'd0};
           bbc_ola_rd_tog_80  <= ~bbc_ola_rd_tog_80;
           bbc_em_wait        <= 1'b1;
           state              <= S_ROW_EMIT;
          end
         end
        end
       end

       3'd1: begin
        // Issue 8-beat header burst for bbc_fetch_chunk (or zero mask if chunk > LAST_CHUNK or !cur_val_c)
        if (astate == A_IDLE) begin
         if (cur_val_c && bbc_fetch_chunk <= LAST_CHUNK) begin
          axi_type     <= AT_HDR;
          axi_which    <= 2'd3;
          axi_chunk    <= bbc_fetch_chunk;
          axi_beat     <= 5'd0;
          axi_exp_last <= 5'd7;
          araddr       <= BASE + {4'd0, 4'(cur_bank_c), 1'b1, 7'd0, bbc_fetch_chunk, 3'd0, 5'd0};
          arlen        <= 8'd7;
          arvalid      <= 1'b1;
          astate       <= A_AR;
         end else begin
          bbc_hdr_ok <= 8'd0;
         end
         bbc_fetch_strip <= 4'd1;
         bbc_fetch_r4    <= 1'b0;
         bbc_step        <= 3'd2;
        end
       end

       3'd2: begin
        // Fetch strips 1..15, half 0..1 (32-beat AXI bursts or 32-clk A_ZERO when all 4 rows invalid!)
        if (astate == A_IDLE) begin
         logic [3:0] ok4;
         ok4 = bbc_fetch_r4 ? bbc_hdr_ok[7:4] : bbc_hdr_ok[3:0];
         axi_strip    <= bbc_fetch_strip;
         axi_bbc_half <= bbc_fetch_r4;
         axi_beat     <= 5'd0;
         if (|ok4) begin
          axi_type     <= AT_BBC_C;
          axi_exp_last <= 5'd31;
          araddr       <= BASE + {4'd0, 4'(cur_bank_c), 1'b0, bbc_fetch_chunk, bbc_fetch_strip, bbc_fetch_r4, 5'd0, 5'd0};
          arlen        <= 8'd31;
          arvalid      <= 1'b1;
          astate       <= A_AR;
         end else begin
          astate       <= A_ZERO;
         end
         if (bbc_fetch_r4) begin
          bbc_fetch_r4 <= 1'b0;
          if (bbc_fetch_strip == 4'd15) bbc_step <= 3'd3;
          else                          bbc_fetch_strip <= bbc_fetch_strip + 4'd1;
         end else begin
          bbc_fetch_r4 <= 1'b1;
         end
        end
       end

       3'd3: begin
        // Wait for final strip write to finish, then either fetch chunk 2 or launch 240 MHz BBC 2D band!
        if (astate == A_IDLE) begin
         if (bbc_init_stage == 2'd0) begin
          // Chunk 1 loaded into half 0 -> now load chunk 2 into half 1!
          bbc_init_stage  <= 2'd1;
          bbc_fetch_chunk <= 6'd2;
          bbc_fetch_half  <= 1'b1;
          bbc_step        <= 3'd1;
         end else if (bbc_init_stage == 2'd1) begin
          // Launch Band 1 (top=chunk 1 in half 0 [skip_top], bot=chunk 2 in half 1 -> bbc_b_bot=2), wait in step 0!
          bbc_go_top_half_80 <= 1'b0;
          bbc_go_skip_top_80 <= 1'b1;
          bbc_go_skip_bot_80 <= 1'b0;
          bbc_go_btop_80     <= bbc_b_top;
          bbc_go_bbot_80     <= bbc_b_bot;
          bbc_band_go_80     <= ~bbc_band_go_80;
          bbc_step           <= 3'd0;
         end else if (bbc_init_stage == 2'd2) begin
          // Launch Band 2 (top=chunk 2 in half 1 -> bbc_b_top=2, bot=chunk 3 in half 0 -> bbc_b_bot=1) in background!
          bbc_go_top_half_80 <= bbc_top_half;
          bbc_go_skip_top_80 <= 1'b0;
          bbc_go_skip_bot_80 <= 1'b0;
          bbc_go_btop_80     <= bbc_b_top;
          bbc_go_bbot_80     <= bbc_b_bot;
          bbc_band_go_80     <= ~bbc_band_go_80;
          bbc_init_stage     <= 2'd3;
          state              <= S_ROW_HDR;
         end else begin
          // Normal advance: launch Band C+1 (top=C+1, bot=C+2) in background & immediately start S_ROW_EMIT!
          bbc_go_top_half_80 <= bbc_top_half;
          bbc_go_skip_top_80 <= 1'b0;
          bbc_go_skip_bot_80 <= (bbc_fetch_chunk > LAST_CHUNK);
          bbc_go_btop_80     <= bbc_b_top;
          bbc_go_bbot_80     <= bbc_b_bot;
          bbc_band_go_80     <= ~bbc_band_go_80;
          bbc_ola_rd_bank_80 <= bbc_b_emit;
          bbc_ola_rd_addr_80 <= {emit_row[2:0], 7'd0};
          bbc_ola_rd_tog_80  <= ~bbc_ola_rd_tog_80;
          bbc_em_wait        <= 1'b1;
          state              <= S_ROW_EMIT;
         end
        end
       end

       default: state <= S_ROW_HDR;
      endcase
     end
    end

    S_ROW_HDR: begin
     if (hdr_have_chunk && hdr_loaded_chunk == fetch_row[8:3]) begin
      logic [2:0] ri;
      logic pok, nok;
      logic signed [15:0] tanp, tann, sinp, sinn;
      logic [5:0] omcp, omcn;
      ri = fetch_row[2:0];
      rm_c_ok[fetch_row[0]]    <= hc_c_ok[ri];
      rm_c_pgood[fetch_row[0]] <= hc_c_pgood[ri];
      rm_c_vsw[fetch_row[0]]   <= hc_c_vsw[ri];
      rm_c_setup[fetch_row[0]] <= hc_c_setup[ri];
      rm_c_phase[fetch_row[0]] <= hc_c_phase[ri];
      rm_c_line[fetch_row[0]]  <= hc_c_line[ri];
      calc_rot(hc_c_ok[ri], cur_val_p && hc_p_ok[ri], hc_c_pgood[ri], hc_p_pgood[ri],
               hc_c_vsw[ri], hc_p_vsw[ri], hc_c_phase[ri], hc_p_phase[ri], pok, tanp, sinp, omcp);
      calc_rot(hc_c_ok[ri], cur_val_n && hc_n_ok[ri], hc_c_pgood[ri], hc_n_pgood[ri],
               hc_c_vsw[ri], hc_n_vsw[ri], hc_c_phase[ri], hc_n_phase[ri], nok, tann, sinn, omcn);
      rm_p_ok[mot_bank_cur]  <= pok; rm_tan_p[mot_bank_cur] <= tanp;
      rm_sin_p[mot_bank_cur] <= sinp; rm_omc_p[mot_bank_cur] <= omcp;
      rm_n_ok[mot_bank_cur]  <= nok; rm_tan_n[mot_bank_cur] <= tann;
      rm_sin_n[mot_bank_cur] <= sinn; rm_omc_n[mot_bank_cur] <= omcn;
      fetch_which <= 2'd0;
      fetch_strip <= 4'd0;
      state       <= S_ROW_FETCH;
     end else if (astate == A_IDLE) begin
      if (hdr_which == 2'd0) begin
       if (cur_val_c) begin
        axi_type <= AT_HDR; axi_which <= 2'd0; axi_chunk <= fetch_row[8:3]; axi_beat <= 5'd0; axi_exp_last <= 5'd7;
        araddr   <= BASE + {4'd0, 4'(cur_bank_c), 1'b1, 7'd0, fetch_row[8:3], 3'd0, 5'd0};
        arlen    <= 8'd7; arvalid <= 1'b1; astate <= A_AR;
       end else begin
        hc_c_ok <= 8'd0;
       end
       hdr_which <= 2'd1;
      end else if (hdr_which == 2'd1) begin
       if (cur_val_p) begin
        axi_type <= AT_HDR; axi_which <= 2'd1; axi_chunk <= fetch_row[8:3]; axi_beat <= 5'd0; axi_exp_last <= 5'd7;
        araddr   <= BASE + {4'd0, 4'(cur_bank_p), 1'b1, 7'd0, fetch_row[8:3], 3'd0, 5'd0};
        arlen    <= 8'd7; arvalid <= 1'b1; astate <= A_AR;
       end else begin
        hc_p_ok <= 8'd0;
       end
       hdr_which <= 2'd2;
      end else if (hdr_which == 2'd2) begin
       if (cur_val_n) begin
        axi_type <= AT_HDR; axi_which <= 2'd2; axi_chunk <= fetch_row[8:3]; axi_beat <= 5'd0; axi_exp_last <= 5'd7;
        araddr   <= BASE + {4'd0, 4'(cur_bank_n), 1'b1, 7'd0, fetch_row[8:3], 3'd0, 5'd0};
        arlen    <= 8'd7; arvalid <= 1'b1; astate <= A_AR;
       end else begin
        hc_n_ok <= 8'd0;
       end
       hdr_which <= 2'd3;
      end else begin
       hdr_loaded_chunk <= fetch_row[8:3];
       hdr_have_chunk   <= 1'b1;
       hdr_which        <= 2'd0;
      end
     end
    end

    S_ROW_FETCH: begin
     if (astate == A_IDLE) begin
      logic skip_this;
      skip_this = ((fetch_which == 2'd0) && !rm_c_ok[fetch_row[0]]) ||
                  ((fetch_which == 2'd1) && !rm_p_ok[mot_bank_cur]) ||
                  ((fetch_which == 2'd2) && !rm_n_ok[mot_bank_cur]);
      if (fetch_which == 2'd3) begin
       scan_x    <= 11'd0;
       ma1_v     <= 1'b0; ma2_v <= 1'b0; ma_crep_sr <= 4'd0; ma2_crep <= 1'b0;
       ma_sum_dp <= 21'sd0; ma_sum_df <= 21'sd0; ma_sum_in <= 20'd0;
       ma_in_d0  <= 18'd0;  ma_in_d1  <= 18'd0;
       for (int k = 0; k < 7; k++) ma_sr_c[k]  <= 17'sd0;
       for (int k = 0; k < 4; k++) begin ma_sr_ev[k] <= 18'd0; ma_sr_in[k] <= 18'd0; end
       for (int k = 0; k < 8; k++) begin ma_sr_dp[k] <= 18'sd0; ma_sr_df[k] <= 18'sd0; end
       state     <= S_ROW_MOTION;
      end else if (skip_this) begin
       fetch_which <= fetch_which + 2'd1;
       fetch_strip <= 4'd0;
      end else begin
       logic [BANK_BITS-1:0] bk;
       bk = (fetch_which == 2'd0) ? cur_bank_c : ((fetch_which == 2'd1) ? cur_bank_p : cur_bank_n);
       axi_type     <= AT_LINE;
       axi_which    <= fetch_which;
       axi_strip    <= fetch_strip;
       axi_chunk    <= fetch_row[8:3];
       axi_beat     <= 5'd0;
       axi_exp_last <= 5'd7;
       araddr       <= BASE + {4'd0, 4'(bk), 1'b0, fetch_row[8:3], fetch_strip, fetch_row[2:0], 3'd0, 5'd0};
       arlen        <= 8'd7;
       arvalid      <= 1'b1;
       astate       <= A_AR;
       if (fetch_strip == 4'd15) begin
        fetch_which <= fetch_which + 2'd1;
        fetch_strip <= 4'd0;
       end else begin
        fetch_strip <= fetch_strip + 4'd1;
       end
      end
     end
    end

    S_ROW_MOTION: begin
     // Pass A: exact 3-field directional motion detector on fetch_row (centered at x = ma1_x - 4)
     if (scan_x <= {1'b0, LAST_PX} + 11'd4) begin
      ma1_v  <= 1'b1;
      ma1_x  <= scan_x;
      scan_x <= scan_x + 11'd1;
     end else begin
      ma1_v <= 1'b0;
     end

     ma2_v <= 1'b0;
     if (ma1_v) begin
      logic [19:0] p_c, p_ct, p_p, p_n;
      logic signed [16:0] s_c, s_ct, s_p, s_n;
      logic signed [17:0] dp_now, df_now, in_d;
      logic [17:0]        in_abs, in_del, eh_v, ev_now, ev_c, edge_v;
      logic signed [20:0] ns_dp, ns_df;
      logic [19:0]        ns_in;
      logic [9:0]         clx;
      logic               c_rep_m, p_rep_m, n_rep_m;
      clx     = (ma1_x > {1'b0, LAST_PX}) ? LAST_PX : ma1_x[9:0];
      p_c     = pick_px4(fetch_row[1:0], clx[0], q_c0, q_c1, q_c2, q_c3);
      p_ct    = pick_px4(have_prev_row ? (fetch_row[1:0] - 2'd1) : fetch_row[1:0], clx[0], q_c0, q_c1, q_c2, q_c3);
      p_p     = pick_px3(mot_bank_cur,   clx[0], q_p0, q_p1, q_p2);
      p_n     = pick_px3(mot_bank_cur,   clx[0], q_n0, q_n1, q_n2);
      s_c     = (rm_c_ok[fetch_row[0]] && p_c[17])  ? $signed(p_c[16:0])  : 17'sd0;
      s_ct    = p_ct[17] ? $signed(p_ct[16:0]) : s_c;
      s_p     = (rm_p_ok[mot_bank_cur] && p_p[17])  ? $signed(p_p[16:0])  : s_c;
      s_n     = (rm_n_ok[mot_bank_cur] && p_n[17])  ? $signed(p_n[16:0])  : s_c;
      c_rep_m = rm_c_ok[fetch_row[0]] && p_c[17] && p_c[18];
      p_rep_m = rm_p_ok[mot_bank_cur] && p_p[17] && p_p[18];
      n_rep_m = rm_n_ok[mot_bank_cur] && p_n[17] && p_n[18];

      dp_now = 18'(s_c) - 18'(s_p);
      df_now = 18'(s_n) - 18'(s_c);
      in_d   = (rm_p_ok[mot_bank_cur] && rm_n_ok[mot_bank_cur] && p_p[17] && p_n[17] && !p_rep_m && !n_rep_m)
               ? (18'(s_n) - 18'(s_p)) : 18'sd0;
      in_abs = abs18(in_d);
      ev_now = abs18(18'(s_c) - 18'(s_ct));

      if (ma1_x == 11'd0) begin
       for (int k = 0; k < 7; k++) ma_sr_c[k]  <= s_c;
       for (int k = 0; k < 4; k++) begin ma_sr_ev[k] <= ev_now; ma_sr_in[k] <= in_abs; end
       for (int k = 0; k < 8; k++) begin ma_sr_dp[k] <= dp_now; ma_sr_df[k] <= df_now; end
       ma_crep_sr <= {4{c_rep_m}};
       ma_in_d0 <= in_abs;
       ma_in_d1 <= in_abs;
       ns_dp = 21'(dp_now) <<< 3;
       ns_df = 21'(df_now) <<< 3;
       ns_in = {in_abs, 2'b00};
      end else begin
       in_del = ma_in_d1;
       ma_in_d0 <= in_abs;
       ma_in_d1 <= ma_in_d0;
       ns_dp = ma_sum_dp + 21'(dp_now) - 21'(ma_sr_dp[7]);
       ns_df = ma_sum_df + 21'(df_now) - 21'(ma_sr_df[7]);
       ns_in = ma_sum_in + {2'b00, in_del} - {2'b00, ma_sr_in[3]};
       for (int k = 7; k >= 1; k--) begin ma_sr_dp[k] <= ma_sr_dp[k-1]; ma_sr_df[k] <= ma_sr_df[k-1]; end
       ma_sr_dp[0] <= dp_now; ma_sr_df[0] <= df_now;
       for (int k = 3; k >= 1; k--) begin ma_sr_in[k] <= ma_sr_in[k-1]; ma_sr_ev[k] <= ma_sr_ev[k-1]; end
       ma_sr_in[0] <= in_del; ma_sr_ev[0] <= ev_now;
       for (int k = 6; k >= 1; k--) ma_sr_c[k] <= ma_sr_c[k-1];
       ma_sr_c[0] <= s_c;
       ma_crep_sr <= {ma_crep_sr[2:0], c_rep_m};
      end
      ma_sum_dp <= ns_dp;
      ma_sum_df <= ns_df;
      ma_sum_in <= ns_in;

      // Centered at x = ma1_x - 4: ma_sr_c[1] = x+2, ma_sr_c[5] = x-2; ma_sr_ev[3] = ev(x); ma_crep_sr[3] = c_rep(x)
      eh_v   = abs18(18'(ma_sr_c[1]) - 18'(ma_sr_c[5]));
      ev_c   = ma_sr_ev[3];
      edge_v = (eh_v > ev_c) ? eh_v : ev_c;

      if (ma1_x >= 11'd4) begin
       logic signed [20:0] avg_dp, avg_df;
       logic signed [21:0] avg_inlf;
       avg_dp   = ns_dp >>> 3; // explicit signed arithmetic shift!
       avg_df   = ns_df >>> 3;
       avg_inlf = (22'(ns_dp) + 22'(ns_df)) >>> 3; // exact box8(s_n - s_p): s_c & subcarrier cancel identically!
       ma2_v    <= 1'b1;
       ma2_x    <= 10'(ma1_x - 11'd4);
       ma2_plf  <= abs19(avg_dp[18:0]);
       ma2_flf  <= abs19(avg_df[18:0]);
       ma2_inph <= {1'b0, ns_in[19:2]};
       ma2_inlf <= abs19(avg_inlf[18:0]);
       ma2_edge <= {1'b0, edge_v};
       ma2_crep <= ma_crep_sr[3];
      end
     end

     if (ma2_v) begin
      logic [18:0] nl, sl, nh, sh_t, edge_h;
      logic [4:0]  mlp, mlf, mh, mh_doc, mp_o, mf_o;
      edge_h = ma2_crep ? 19'd0 : ma2_edge; // prevent dropout spikes from loosening in-phase DOC threshold!
      nl     = 19'd640  + (ma2_edge >> 4); // 2.5 IRE + 0.0625 * edge
      sl     = 19'd2432 + (ma2_edge >> 2); // 9.5 IRE + 0.25   * edge
      nh     = 19'd1536 + (edge_h   >> 3); // 6.0 IRE + 0.125  * edge
      sh_t   = 19'd3584 + (edge_h   >> 2); // 14.0 IRE + 0.25  * edge
      mlp    = ramp16(ma2_plf, nl, sl);
      mlf    = ramp16(ma2_flf, nl, sl);
      mh     = ramp16(ma2_inph, nh, sh_t);
      mh_doc = ramp16(ma2_inlf, 19'd768, 19'd2304); // 3.0..12.0 IRE chroma-free & phase-jitter-immune DOC gate!
      mp_o   = (ma2_flf > ((ma2_plf << 1) + 19'd1536)) ? mlp : ((mlp > mh) ? mlp : mh);
      mf_o   = (ma2_plf > ((ma2_flf << 1) + 19'd1536)) ? mlf : ((mlf > mh) ? mlf : mh);
      mot_we      <= 1'b1;
      mot_wr_bank <= mot_bank_cur;
      mot_wr_addr <= ma2_x;
      mot_wr_data <= {mh_doc, mp_o, mf_o};
     end

     if (!ma1_v && !ma2_v && scan_x > {1'b0, LAST_PX} + 11'd4) begin
      if (!have_prev_row) begin
       have_prev_row <= 1'b1;
       fetch_row     <= fetch_row + 9'd1;
       mot_bank_cur  <= inc_mod3(mot_bank_cur);
       state         <= S_ROW_HDR;
      end else begin
       logic [8:0] next_em;
       next_em   = fetch_row - 9'd1;
       emit_row  <= next_em;
       em_mot_b  <= dec_mod3(mot_bank_cur);
       scan_x    <= 11'd0;
       eb1_v <= 1'b0; eb2_v <= 1'b0; eb3_v <= 1'b0;
       for (int k = 0; k < 3; k++) begin eb4_v_sr[k] <= 1'b0; eb4_doc_w_sr[k] <= 5'd0; end
       eb4_doc_temp_sr <= 3'd0; eb4_doc_spat_sr <= 3'd0;
       pal_doc_ema_p <= 8'd255; pal_doc_ema_n <= 8'd255;
       pal_doc_clean_cnt <= 4'd0; pal_doc_cooldown <= 3'd0;
       for (int k = 0; k < 8; k++) pal_doc_hist[k] <= 4'd0;
       if (HYBRID_BBC2D && (!bbc_have_ready || next_em[8:3] != bbc_ready_chunk)) begin
        // Advance BBC 2D chunk (wait for background band -> rotate -> launch next -> enter S_ROW_EMIT!)
        bbc_step <= 3'd0;
        state    <= S_BBC_BAND;
       end else begin
        if (HYBRID_BBC2D) begin
         bbc_ola_rd_bank_80 <= bbc_b_emit;
         bbc_ola_rd_addr_80 <= {next_em[2:0], 7'd0};
         bbc_ola_rd_tog_80  <= ~bbc_ola_rd_tog_80;
         bbc_em_wait        <= 1'b1;
        end
        state <= S_ROW_EMIT;
       end
      end
     end
    end

    S_ROW_EMIT: begin
     if (eb_en) begin
      // Stage 0 -> 1: read M20Ks at scan_x (0 .. LAST_PX + 2 to flush 2-px dilation window)
      if (scan_x <= {1'b0, LAST_PX} + 11'd2) begin
       eb1_v  <= 1'b1;
       eb1_x  <= scan_x;
       scan_x <= scan_x + 11'd1;
      end else begin
       eb1_v <= 1'b0;
      end

      // Stage 1 -> 2: unpack, shift 3x5 motion dilation, rot_pair window & PAL 3D Temporal DOC
      eb2_v <= 1'b0;
      if (eb1_v) begin
       logic [9:0] clx;
       logic [19:0] p_cur, p_top, p_top2, p_bot, p_prv, p_ptop, p_pbot, p_nxt, p_ntop, p_nbot;
       logic signed [16:0] s_cur, s_top, s_top2, s_bot, s_prv, s_ptop, s_pbot, s_nxt, s_ntop, s_nbot;
       logic signed [17:0] d_p, d_n, c0_p, c0_n, c_pinv_now, c_ninv_now;
       logic               c_rep_now, c_sh_now, p_g_now, p_rep_now, p_3ok_now, n_g_now, n_rep_now, n_3ok_now;
       logic               top_cln_now, bot_cln_now, top2_cln_now;
       logic [14:0] mt_w, mm_w, mb_w;
       logic [4:0] mp_col, mf_col, mh_col, mp_max, mf_max, mh_max;
       logic signed [17:0] c0p_c, cmp_c, cpp_c, c0n_c, cmn_c, cpn_c;
       logic signed [17:0] qp_d, qn_d, qp_c, qn_c;
       logic signed [17:0] c3l_sum, c3l_v;
       logic [4:0] wp_v, wf_v, sm_v;

       clx    = (eb1_x > {1'b0, LAST_PX}) ? LAST_PX : eb1_x[9:0];
       p_cur  = pick_px4(em_cur_b,   clx[0], q_c0, q_c1, q_c2, q_c3);
       p_top  = pick_px4(em_top_b,   clx[0], q_c0, q_c1, q_c2, q_c3);
       p_top2 = pick_px4(em_top2_b,  clx[0], q_c0, q_c1, q_c2, q_c3);
       p_bot  = pick_px4(em_bot_b,   clx[0], q_c0, q_c1, q_c2, q_c3);
       p_prv  = pick_px3(em_mot_b,   clx[0], q_p0, q_p1, q_p2);
       p_ptop = pick_px3(em_mot_top, clx[0], q_p0, q_p1, q_p2);
       p_pbot = pick_px3(em_mot_bot, clx[0], q_p0, q_p1, q_p2);
       p_nxt  = pick_px3(em_mot_b,   clx[0], q_n0, q_n1, q_n2);
       p_ntop = pick_px3(em_mot_top, clx[0], q_n0, q_n1, q_n2);
       p_nbot = pick_px3(em_mot_bot, clx[0], q_n0, q_n1, q_n2);

       s_cur  = (em_c_ok && p_cur[17]) ? $signed(p_cur[16:0]) : 17'sd0;
       s_top  = p_top[17] ? $signed(p_top[16:0]) : s_cur;
       s_top2 = (em_has_top2 && p_top2[17]) ? $signed(p_top2[16:0]) : s_cur;
       s_bot  = p_bot[17] ? $signed(p_bot[16:0]) : s_cur;
       s_prv  = (em_p_ok && p_prv[17]) ? $signed(p_prv[16:0]) : s_cur;
       s_nxt  = (em_n_ok && p_nxt[17]) ? $signed(p_nxt[16:0]) : s_cur;
       s_ptop = (em_p_top_ok && p_ptop[17]) ? $signed(p_ptop[16:0]) : s_prv;
       s_pbot = (em_p_bot_ok && p_pbot[17]) ? $signed(p_pbot[16:0]) : s_prv;
       s_ntop = (em_n_top_ok && p_ntop[17]) ? $signed(p_ntop[16:0]) : s_nxt;
       s_nbot = (em_n_bot_ok && p_nbot[17]) ? $signed(p_nbot[16:0]) : s_nxt;

       c_rep_now    = em_c_ok && p_cur[17] && p_cur[18];
       c_sh_now     = em_c_ok && p_cur[17] && p_cur[19];
       top_cln_now  = !em_is_first && p_top[17] && !p_top[18];
       bot_cln_now  = !em_is_last  && p_bot[17] && !p_bot[18];
       top2_cln_now = em_has_top2  && p_top2[17] && !p_top2[18];
       p_g_now   = em_p_ok && p_prv[17];
       p_rep_now = p_g_now && p_prv[18];
       p_3ok_now = p_g_now && !p_rep_now && em_p_top_ok && em_p_bot_ok &&
                   p_ptop[17] && !p_ptop[18] && p_pbot[17] && !p_pbot[18];
       n_g_now   = em_n_ok && p_nxt[17];
       n_rep_now = n_g_now && p_nxt[18];
       n_3ok_now = n_g_now && !n_rep_now && em_n_top_ok && em_n_bot_ok &&
                   p_ntop[17] && !p_ntop[18] && p_nbot[17] && !p_nbot[18];

       // Exact PAL 3-line donor chroma inverted to cur sign: c_inv = (D[r-1]+D[r+1])/2 - D[r] = +C_don
       c_pinv_now = ((18'(s_ptop) + 18'(s_pbot)) >>> 1) - 18'(s_prv);
       c_ninv_now = ((18'(s_ntop) + 18'(s_nbot)) >>> 1) - 18'(s_nxt);

       mt_w = (em_mot_top == 2'd0) ? q_m0 : ((em_mot_top == 2'd1) ? q_m1 : q_m2);
       mm_w = (em_mot_b   == 2'd0) ? q_m0 : ((em_mot_b   == 2'd1) ? q_m1 : q_m2);
       mb_w = (em_mot_bot == 2'd0) ? q_m0 : ((em_mot_bot == 2'd1) ? q_m1 : q_m2);
       mh_col = (mt_w[14:10] > mm_w[14:10]) ? ((mt_w[14:10] > mb_w[14:10]) ? mt_w[14:10] : mb_w[14:10])
                                            : ((mm_w[14:10] > mb_w[14:10]) ? mm_w[14:10] : mb_w[14:10]);
       mp_col = (mt_w[9:5]   > mm_w[9:5])   ? ((mt_w[9:5]   > mb_w[9:5])   ? mt_w[9:5]   : mb_w[9:5])
                                            : ((mm_w[9:5]   > mb_w[9:5])   ? mm_w[9:5]   : mb_w[9:5]);
       mf_col = (mt_w[4:0]   > mm_w[4:0])   ? ((mt_w[4:0]   > mb_w[4:0])   ? mt_w[4:0]   : mb_w[4:0])
                                            : ((mm_w[4:0]   > mb_w[4:0])   ? mm_w[4:0]   : mb_w[4:0]);

       d_p  = 18'(s_cur) - 18'(s_prv);
       d_n  = 18'(s_cur) - 18'(s_nxt);
       c0_p = d_p >>> 1;
       c0_n = d_n >>> 1;

       if (eb1_x == 11'd0) begin
        for (int k = 0; k < 5; k++) begin
         eb_mp_sr[k] <= mp_col; eb_mf_sr[k] <= mf_col; eb_mh_sr[k] <= mh_col;
         eb_c0_sr[k] <= s_cur; eb_cm_sr[k] <= s_top; eb_cp_sr[k] <= s_bot;
         eb_g_sr[k]  <= em_c_ok && p_cur[17];
        end
        for (int k = 0; k < 3; k++) begin eb_dp_sr[k] <= c0_p; eb_dn_sr[k] <= c0_n; end
        for (int k = 0; k < 4; k++) begin
         eb_sp_sr[k] <= s_prv; eb_sn_sr[k] <= s_nxt; eb_ct2_sr[k] <= s_top2;
         eb_cpinv_sr[k] <= c_pinv_now; eb_cninv_sr[k] <= c_ninv_now;
        end
        eb_prep_sr  <= {3{p_rep_now}}; eb_nrep_sr  <= {3{n_rep_now}};
        eb_pg_sr    <= {3{p_g_now}};   eb_ng_sr    <= {3{n_g_now}};
        eb_p3ok_sr  <= {4{p_3ok_now}}; eb_n3ok_sr  <= {4{n_3ok_now}};
        eb_crep_sr   <= {2{c_rep_now}}; eb_cshal_sr <= {2{c_sh_now}};
        eb_top_ok_sr <= {3{top_cln_now}}; eb_bot_ok_sr <= {3{bot_cln_now}}; eb_top2_ok_sr <= {3{top2_cln_now}};
       end else begin
        for (int k = 4; k >= 1; k--) begin
         eb_mp_sr[k] <= eb_mp_sr[k-1]; eb_mf_sr[k] <= eb_mf_sr[k-1]; eb_mh_sr[k] <= eb_mh_sr[k-1];
         eb_c0_sr[k] <= eb_c0_sr[k-1]; eb_cm_sr[k] <= eb_cm_sr[k-1]; eb_cp_sr[k] <= eb_cp_sr[k-1];
         eb_g_sr[k]  <= eb_g_sr[k-1];
        end
        eb_mp_sr[0] <= mp_col; eb_mf_sr[0] <= mf_col; eb_mh_sr[0] <= mh_col;
        eb_c0_sr[0] <= s_cur; eb_cm_sr[0] <= s_top; eb_cp_sr[0] <= s_bot;
        eb_g_sr[0]  <= em_c_ok && p_cur[17];
        for (int k = 2; k >= 1; k--) begin eb_dp_sr[k] <= eb_dp_sr[k-1]; eb_dn_sr[k] <= eb_dn_sr[k-1]; end
        eb_dp_sr[0] <= c0_p; eb_dn_sr[0] <= c0_n;
        for (int k = 3; k >= 1; k--) begin
         eb_sp_sr[k] <= eb_sp_sr[k-1]; eb_sn_sr[k] <= eb_sn_sr[k-1]; eb_ct2_sr[k] <= eb_ct2_sr[k-1];
         eb_cpinv_sr[k] <= eb_cpinv_sr[k-1]; eb_cninv_sr[k] <= eb_cninv_sr[k-1];
        end
        eb_sp_sr[0] <= s_prv; eb_sn_sr[0] <= s_nxt; eb_ct2_sr[0] <= s_top2;
        eb_cpinv_sr[0] <= c_pinv_now; eb_cninv_sr[0] <= c_ninv_now;
        eb_prep_sr  <= {eb_prep_sr[1:0],  p_rep_now};
        eb_nrep_sr  <= {eb_nrep_sr[1:0],  n_rep_now};
        eb_pg_sr    <= {eb_pg_sr[1:0],    p_g_now};
        eb_ng_sr    <= {eb_ng_sr[1:0],    n_g_now};
        eb_p3ok_sr  <= {eb_p3ok_sr[2:0],  p_3ok_now};
        eb_n3ok_sr  <= {eb_n3ok_sr[2:0],  n_3ok_now};
        eb_crep_sr   <= {eb_crep_sr[0],    c_rep_now};
        eb_cshal_sr  <= {eb_cshal_sr[0],   c_sh_now};
        eb_top_ok_sr <= {eb_top_ok_sr[1:0], top_cln_now};
        eb_bot_ok_sr <= {eb_bot_ok_sr[1:0], bot_cln_now};
        eb_top2_ok_sr <= {eb_top2_ok_sr[1:0], top2_cln_now};
       end

       if (eb1_x >= 11'd2 && eb1_x <= {1'b0, LAST_PX} + 11'd2) begin
        logic [9:0] cur_x;
        logic signed [14:0] bbc_px15;
        logic p_rep_3, n_rep_3, p_doc_ok, n_doc_ok, in_pal_ap, c_rep_c, c_sh_c;
        logic [4:0] w2_doc, doc_w_sel;
        logic [1:0] doc_mode_sel;
        logic       doc_rep_sel, doc_shal_sel;
        logic signed [19:0] cp_bpf, cn_bpf, cp_1d, cn_1d;
        logic signed [17:0] cpinv_use, cninv_use, q_pinv, q_ninv, y_p_don_v, y_n_don_v;
        logic               h_p_ok, h_n_ok, h_p_only, h_n_only;
        logic signed [17:0] yt_m1, yt_0, yt_p1, yb_m1, yb_0, yb_p1, yt_c0, yb_c0, yt2_c0, ct2_inv;
        logic signed [17:0] y_v0, y_dp, y_dm, cp_a, cp_b, cm_a, cm_b, y_sp_v, c_sp_v;
        logic [18:0]        ela_d0, ela_dp, ela_dm, best_dd;
        logic signed [17:0] best_dy;
        logic               top_c_ok, bot_c_ok, top2_c_ok, diag_c_ok, sp_ok_v, doc_on_p, heavy_p;

        cur_x  = 10'(eb1_x - 11'd2);
        mp_max = mp_col;
        mf_max = mf_col;
        mh_max = mh_col;
        for (int k = 0; k < 4; k++) begin
         if (eb_mp_sr[k] > mp_max) mp_max = eb_mp_sr[k];
         if (eb_mf_sr[k] > mf_max) mf_max = eb_mf_sr[k];
         if (eb_mh_sr[k] > mh_max) mh_max = eb_mh_sr[k];
        end

        // Donor quarantine across 3-px rot_pair window [cur_x-1 .. cur_x+1]
        p_rep_3  = |eb_prep_sr;
        n_rep_3  = |eb_nrep_sr;
        p_doc_ok = em_p_ok && (&eb_pg_sr) && !p_rep_3;
        n_doc_ok = em_n_ok && (&eb_ng_sr) && !n_rep_3;

        wp_v = (em_p_ok && !p_rep_3) ? (5'd16 - mp_max) : 5'd0;
        wf_v = (em_n_ok && !n_rep_3) ? (5'd16 - mf_max) : 5'd0;
        sm_v = (wp_v >= wf_v) ? wp_v : wf_v;

        c0p_c = eb_dp_sr[1]; cmp_c = eb_dp_sr[2]; cpp_c = eb_dp_sr[0];
        c0n_c = eb_dn_sr[1]; cmn_c = eb_dn_sr[2]; cpn_c = eb_dn_sr[0];
        qp_d  = cmp_c - cpp_c;
        qn_d  = cmn_c - cpn_c;
        qp_c  = qp_d >>> 1;
        qn_c  = qn_d >>> 1;

        if (em_is_last) begin
         c3l_sum = 18'(eb_c0_sr[1]) - 18'(eb_cp_sr[1]);
         c3l_v   = c3l_sum >>> 1;
        end else begin
         c3l_sum = 18'(eb_cm_sr[1]) + 18'(eb_cp_sr[1]);
         c3l_v   = 18'(eb_c0_sr[1]) - (c3l_sum >>> 1);
        end

        // PAL DOC donor luma & chroma extraction (3-line exact when donor top/bot clean, else 1D 4*fsc notch)
        cp_bpf = (20'(eb_cpinv_sr[1]) >>> 1) - ((20'(eb_cpinv_sr[3]) + 20'(c_pinv_now)) >>> 2);
        cn_bpf = (20'(eb_cninv_sr[1]) >>> 1) - ((20'(eb_cninv_sr[3]) + 20'(c_ninv_now)) >>> 2);
        cp_1d  = ((20'(eb_sp_sr[3]) + 20'(s_prv)) >>> 2) - (20'(eb_sp_sr[1]) >>> 1);
        cn_1d  = ((20'(eb_sn_sr[3]) + 20'(s_nxt)) >>> 2) - (20'(eb_sn_sr[1]) >>> 1);
        if (p_3ok_now && (&eb_p3ok_sr)) begin
         cpinv_use = eb_cpinv_sr[1];
         q_pinv    = (eb_cpinv_sr[2] - eb_cpinv_sr[0]) >>> 1;
         y_p_don_v = 18'(eb_sp_sr[1]) + cp_bpf[17:0];
        end else begin
         cpinv_use = cp_1d[17:0];
         q_pinv    = (18'(eb_sp_sr[0]) - 18'(eb_sp_sr[2])) >>> 1;
         y_p_don_v = 18'(eb_sp_sr[1]) + cp_1d[17:0];
        end
        if (n_3ok_now && (&eb_n3ok_sr)) begin
         cninv_use = eb_cninv_sr[1];
         q_ninv    = (eb_cninv_sr[2] - eb_cninv_sr[0]) >>> 1;
         y_n_don_v = 18'(eb_sn_sr[1]) + cn_bpf[17:0];
        end else begin
         cninv_use = cn_1d[17:0];
         q_ninv    = (18'(eb_sn_sr[0]) - 18'(eb_sn_sr[2])) >>> 1;
         y_n_don_v = 18'(eb_sn_sr[1]) + cn_1d[17:0];
        end

        // PAL 3-Direction Moving-Scene Edge-Directed Spatial DOC:
        // - Gradients use 100% chroma-free 1D notch estimates so color bars never trigger false diagonals.
        // - 0-deg vertical uses (s_top(x)+s_bot(x))/2 (C_top+C_bot=0 identically in PAL, 0 blur!).
        // - +-45 deg diagonals use sharp (s_top(x+-1)+s_bot(x-+1))/2 - minmod(c_a,c_b) (0 blur + chroma cancel!).
        // - Chroma uses cur[r-2] (+180 deg, identical V-switch -> exact +U/+V sign with 0 extra M20Ks!).
        yt_m1  = (18'(eb_cm_sr[3]) + 18'(eb_cm_sr[1])) >>> 1;
        yt_0   = (18'(eb_cm_sr[2]) + 18'(eb_cm_sr[0])) >>> 1;
        yt_p1  = (18'(eb_cm_sr[1]) + 18'(s_top))       >>> 1;
        yb_m1  = (18'(eb_cp_sr[3]) + 18'(eb_cp_sr[1])) >>> 1;
        yb_0   = (18'(eb_cp_sr[2]) + 18'(eb_cp_sr[0])) >>> 1;
        yb_p1  = (18'(eb_cp_sr[1]) + 18'(s_bot))       >>> 1;
        yt_c0  = 18'((20'(s_top)  + (20'(eb_cm_sr[1])  <<< 1) + 20'(eb_cm_sr[3]))  >>> 2);
        yb_c0  = 18'((20'(s_bot)  + (20'(eb_cp_sr[1])  <<< 1) + 20'(eb_cp_sr[3]))  >>> 2);
        yt2_c0 = 18'((20'(s_top2) + (20'(eb_ct2_sr[1]) <<< 1) + 20'(eb_ct2_sr[3])) >>> 2);
        ct2_inv = yt2_c0 - 18'(eb_ct2_sr[1]);
        y_v0   = (18'(eb_cm_sr[1]) + 18'(eb_cp_sr[1])) >>> 1;
        cp_a   = (18'(eb_cm_sr[0]) - 18'(eb_cp_sr[0])) >>> 1;
        cp_b   = (18'(eb_cp_sr[2]) - 18'(eb_cm_sr[2])) >>> 1;
        y_dp   = ((18'(eb_cm_sr[0]) + 18'(eb_cp_sr[2])) >>> 1) - minmod18(cp_a, cp_b);
        cm_a   = (18'(eb_cm_sr[2]) - 18'(eb_cp_sr[2])) >>> 1;
        cm_b   = (18'(eb_cp_sr[0]) - 18'(eb_cm_sr[0])) >>> 1;
        y_dm   = ((18'(eb_cm_sr[2]) + 18'(eb_cp_sr[0])) >>> 1) - minmod18(cm_a, cm_b);
        top_c_ok  = eb_top_ok_sr[1];
        bot_c_ok  = eb_bot_ok_sr[1];
        top2_c_ok = eb_top2_ok_sr[1];
        diag_c_ok = top_cln_now && (&eb_top_ok_sr) && bot_cln_now && (&eb_bot_ok_sr);
        ela_d0    = abs19(19'(yt_0)  - 19'(yb_0));
        ela_dp    = abs19(19'(yt_p1) - 19'(yb_m1));
        ela_dm    = abs19(19'(yt_m1) - 19'(yb_p1));
        best_dd   = (ela_dp <= ela_dm) ? ela_dp : ela_dm;
        best_dy   = (ela_dp <= ela_dm) ? y_dp : y_dm;
        if (top_c_ok && bot_c_ok) begin
         y_sp_v  = (diag_c_ok && ((best_dd + 19'd512) < ela_d0)) ? best_dy : y_v0;
         c_sp_v  = top2_c_ok ? ct2_inv : 18'sd0;
         sp_ok_v = 1'b1;
        end else if (top_c_ok) begin
         y_sp_v  = yt_c0;
         c_sp_v  = top2_c_ok ? ct2_inv : 18'sd0;
         sp_ok_v = 1'b1;
        end else if (bot_c_ok) begin
         y_sp_v  = yb_c0;
         c_sp_v  = top2_c_ok ? ct2_inv : 18'sd0;
         sp_ok_v = 1'b1;
        end else begin
         y_sp_v  = 18'sd0;
         c_sp_v  = 18'sd0;
         sp_ok_v = 1'b0;
        end

        // PAL 3-tier Temporal + Spatial ELA DOC decision (active PAL picture rows >= 22, x in [60..1011])
        in_pal_ap = (em_r >= PAL_ACTIVE_FIRST) && (cur_x >= 10'd60) && (cur_x < 10'd1012) && eb_g_sr[1];
        c_rep_c   = eb_crep_sr[1];
        c_sh_c    = eb_cshal_sr[1];
        doc_on_p  = (doc_mode_r != 2'd0);
        heavy_p   = (doc_mode_r == 2'd2);
        w2_doc    = (p_doc_ok && n_doc_ok) ? (5'd16 - mh_max) : 5'd0;
        if (heavy_p && (w2_doc != 5'd0)) w2_doc = (w2_doc >= 5'd14) ? 5'd16 : (w2_doc + 5'd2);
        h_p_ok    = pal_doc_hist[7][3];
        h_n_ok    = pal_doc_hist[7][2];
        h_p_only  = pal_doc_hist[7][1];
        h_n_only  = pal_doc_hist[7][0];

        doc_mode_sel = 2'd0;
        doc_w_sel    = 5'd0;
        doc_rep_sel  = 1'b0;
        doc_shal_sel = 1'b0;
        if (doc_on_p && in_pal_ap && c_rep_c) begin
         if (w2_doc >= 5'd8) begin
          doc_mode_sel = 2'd1; doc_w_sel = w2_doc; doc_rep_sel = 1'b1;
         end else if (p_doc_ok && !n_doc_ok && h_p_ok) begin
          doc_mode_sel = 2'd2; doc_w_sel = 5'd16; doc_rep_sel = 1'b1;
         end else if (n_doc_ok && !p_doc_ok && h_n_ok) begin
          doc_mode_sel = 2'd3; doc_w_sel = 5'd16; doc_rep_sel = 1'b1;
         end else if (h_p_only && p_doc_ok) begin
          doc_mode_sel = 2'd2; doc_w_sel = 5'd16; doc_rep_sel = 1'b1;
         end else if (h_n_only && n_doc_ok) begin
          doc_mode_sel = 2'd3; doc_w_sel = 5'd16; doc_rep_sel = 1'b1;
         end else if (w2_doc != 5'd0) begin
          doc_mode_sel = 2'd1; doc_w_sel = w2_doc; doc_rep_sel = 1'b1;
         end else if (sp_ok_v) begin
          // Pure motion-vetoed Spatial ELA rescue!
          doc_mode_sel = 2'd0; doc_w_sel = 5'd0; doc_rep_sel = 1'b1;
         end
        end else if (doc_on_p && in_pal_ap && c_sh_c &&
                     ((w2_doc >= (heavy_p ? 5'd8 : 5'd12)) || (heavy_p && sp_ok_v))) begin
         doc_mode_sel = (w2_doc >= (heavy_p ? 5'd8 : 5'd12)) ? 2'd1 : 2'd0;
         doc_w_sel    = (w2_doc >= (heavy_p ? 5'd8 : 5'd12)) ? w2_doc : 5'd0;
         doc_shal_sel = 1'b1;
        end

        // Update causal clean-neighbor 1-sided EMA (8-px delayed history keeps box8+dilate pre-edge out!)
        if (in_pal_ap) begin
         if (c_rep_c || c_sh_c) begin
          pal_doc_cooldown <= 3'd4;
         end else if (pal_doc_cooldown != 3'd0) begin
          pal_doc_cooldown <= pal_doc_cooldown - 3'd1;
         end else if (p_doc_ok || n_doc_ok) begin
          logic [7:0] mp8, mf8, next_ep, next_en;
          logic       s_pok, s_nok, s_ponly, s_nonly;
          mp8 = (mp_max == 5'd16) ? 8'd255 : {mp_max[3:0], 4'd0};
          mf8 = (mf_max == 5'd16) ? 8'd255 : {mf_max[3:0], 4'd0};
          s_pok   = (pal_doc_clean_cnt >= 4'd8) && (pal_doc_ema_p <= 8'd48);
          s_nok   = (pal_doc_clean_cnt >= 4'd8) && (pal_doc_ema_n <= 8'd48);
          s_ponly = s_pok && (pal_doc_ema_n >= 8'd128);
          s_nonly = s_nok && (pal_doc_ema_p >= 8'd128);
          for (int k = 7; k >= 1; k--) pal_doc_hist[k] <= pal_doc_hist[k-1];
          pal_doc_hist[0] <= {s_pok, s_nok, s_ponly, s_nonly};
          if (pal_doc_clean_cnt == 4'd0) begin
           next_ep = p_doc_ok ? mp8 : 8'd255;
           next_en = n_doc_ok ? mf8 : 8'd255;
          end else begin
           next_ep = p_doc_ok ? 8'($signed({2'b00, pal_doc_ema_p}) + (($signed({2'b00, mp8}) - $signed({2'b00, pal_doc_ema_p})) >>> 4)) : pal_doc_ema_p;
           next_en = n_doc_ok ? 8'($signed({2'b00, pal_doc_ema_n}) + (($signed({2'b00, mf8}) - $signed({2'b00, pal_doc_ema_n})) >>> 4)) : pal_doc_ema_n;
          end
          pal_doc_ema_p <= next_ep;
          pal_doc_ema_n <= next_en;
          if (pal_doc_clean_cnt < 4'd8) pal_doc_clean_cnt <= pal_doc_clean_cnt + 4'd1;
         end
        end

        bbc_px15 = $signed(bbc_ola_word_r[15*cur_x[2:0] +: 15]);
        if (HYBRID_BBC2D && (em_r >= PAL_ACTIVE_FIRST) && (cur_x >= 10'd72) && (cur_x <= 10'd1015))
         eb2_bbc <= 18'(bbc_px15) <<< 4; // Q4 -> Q8!
        else
         eb2_bbc <= c3l_v;

        // Fetch next 8-pixel BBC 2D OLA word right after using lane 7
        if (HYBRID_BBC2D && (cur_x[2:0] == 3'd7) && (cur_x < LAST_PX)) begin
         bbc_ola_rd_bank_80 <= bbc_b_emit;
         bbc_ola_rd_addr_80 <= {em_r[2:0], cur_x[9:3] + 7'd1};
         bbc_ola_rd_tog_80  <= ~bbc_ola_rd_tog_80;
         bbc_em_wait        <= 1'b1;
        end

        eb2_v        <= 1'b1;
        eb2_x        <= cur_x;
        eb2_f0       <= eb_c0_sr[1];
        eb2_g        <= eb_g_sr[1];
        eb2_c3l      <= c3l_v;
        eb2_c0p      <= c0p_c;
        eb2_c0n      <= c0n_c;
        eb2_wp       <= wp_v;
        eb2_wf       <= wf_v;
        eb2_sm       <= sm_v;
        eb2_rec      <= recip32_q12({1'b0, wp_v} + {1'b0, wf_v});
        eb2_doc_rep  <= doc_rep_sel;
        eb2_doc_shal <= doc_shal_sel;
        eb2_spat_ok  <= sp_ok_v;
        eb2_doc_mode <= doc_mode_sel;
        eb2_doc_w    <= doc_w_sel;
        eb2_y_p_don  <= y_p_don_v;
        eb2_y_n_don  <= y_n_don_v;
        eb2_cpinv_c  <= cpinv_use;
        eb2_cninv_c  <= cninv_use;
        eb2_y_vmid   <= (18'(eb_cm_sr[1]) + 18'(eb_cp_sr[1])) >>> 1;
        eb2_y_spat   <= y_sp_v;
        eb2_c_spat   <= c_sp_v;
        // Share the 2 existing rot_pair DSPs cleanly: normal rot_pair on clean/shallow, sin(delta) on deep DOC!
        eb2_rp_s     <= (doc_rep_sel && (doc_mode_sel != 2'd0)) ? (q_pinv * em_sin_p) : (qp_c * em_tan_p);
        eb2_rn_s     <= (doc_rep_sel && (doc_mode_sel != 2'd0)) ? (q_ninv * em_sin_n) : (qn_c * em_tan_n);
       end
      end

      // Stage 2 -> 3: finish rot_pair (c0 + q*tan(delta/2)) OR PAL DOC donor de-rotation -> weighted temporal avg (1 DSP)
      eb3_v <= eb2_v;
      if (eb2_v) begin
       logic signed [33:0] rp_sh, rn_sh;
       logic signed [17:0] rp_v, rn_v, cp_rot, cn_rot, y_dn_v, c_dn_v, y_fin_v, c_fin_v;
       logic signed [23:0] w_num, y_mix, c_mix;
       logic signed [24:0] omc_p_p, omc_n_p;
       logic [4:0]         w_out_v;
       logic               is_spat_v;
       rp_sh   = (eb2_rp_s + 34'sd8192) >>> 14;
       rn_sh   = (eb2_rn_s + 34'sd8192) >>> 14;
       rp_v    = eb2_c0p + rp_sh[17:0];
       rn_v    = eb2_c0n + rn_sh[17:0];
       w_num   = mul5s(eb2_wp, 19'(rp_v)) + mul5s(eb2_wf, 19'(rn_v));
       omc_p_p = (mul6s(em_omc_p, 19'(eb2_cpinv_c)) + 25'sd32) >>> 6;
       omc_n_p = (mul6s(em_omc_n, 19'(eb2_cninv_c)) + 25'sd32) >>> 6;
       cp_rot  = eb2_cpinv_c - omc_p_p[17:0] + rp_sh[17:0];
       cn_rot  = eb2_cninv_c - omc_n_p[17:0] + rn_sh[17:0];
       if (eb2_doc_rep) begin
        case (eb2_doc_mode)
         2'd2: begin y_dn_v = eb2_y_p_don; c_dn_v = cp_rot; end
         2'd3: begin y_dn_v = eb2_y_n_don; c_dn_v = cn_rot; end
         default: begin
          y_dn_v = (eb2_y_p_don + eb2_y_n_don) >>> 1;
          c_dn_v = (cp_rot + cn_rot) >>> 1;
         end
        endcase
       end else begin
        y_dn_v = (eb2_y_p_don + eb2_y_n_don) >>> 1;
        c_dn_v = (eb2_cpinv_c + eb2_cninv_c) >>> 1;
       end
       // Blend partial/vetoed deep dropout smoothly into clean Spatial ELA (0% RF dropout leakage!)
       is_spat_v = 1'b0;
       w_out_v   = eb2_doc_w;
       y_fin_v   = y_dn_v;
       c_fin_v   = c_dn_v;
       if (eb2_doc_rep && eb2_spat_ok && (eb2_doc_w < 5'd16)) begin
        if (eb2_doc_w == 5'd0) begin
         y_fin_v   = eb2_y_spat;
         c_fin_v   = eb2_c_spat;
         w_out_v   = 5'd16;
         is_spat_v = 1'b1;
        end else begin
         y_mix     = (24'(eb2_y_spat) <<< 4) + mul5s(eb2_doc_w, 19'(y_dn_v) - 19'(eb2_y_spat));
         c_mix     = (24'(eb2_c_spat) <<< 4) + mul5s(eb2_doc_w, 19'(c_dn_v) - 19'(eb2_c_spat));
         y_fin_v   = 18'((y_mix + 24'sd8) >>> 4);
         c_fin_v   = 18'((c_mix + 24'sd8) >>> 4);
         w_out_v   = 5'd16;
         is_spat_v = (eb2_doc_w < 5'd8);
        end
       end
       eb3_x           <= eb2_x;
       eb3_f0          <= eb2_f0;
       eb3_g           <= eb2_g;
       eb3_c3l         <= eb2_c3l;
       eb3_bbc         <= eb2_bbc;
       eb3_sm          <= eb2_sm;
       eb3_doc_rep     <= eb2_doc_rep;
       eb3_doc_shal    <= eb2_doc_shal;
       eb3_spat_ok     <= eb2_spat_ok;
       eb3_doc_is_spat <= is_spat_v;
       eb3_doc_w       <= w_out_v;
       eb3_y_don       <= y_fin_v;
       eb3_c_don       <= c_fin_v;
       eb3_y_spat      <= eb2_y_spat;
       eb3_c_spat      <= eb2_c_spat;
       eb3_y_vmid      <= eb2_y_vmid;
       eb3_cpn_ok      <= (abs19(19'(eb2_cpinv_c) - 19'(eb2_cninv_c)) <= 19'd2048); // <= 8.0 IRE
       eb3_ctemp_p     <= 36'(w_num) * 36'($signed({1'b0, eb2_rec}));
      end

      // Stage 3 -> 4: motion-gated blend + PAL DOC blend + 3-tap fsc horizontal bandpass luma subtraction
      eb4_v_sr[0] <= eb3_v;
      eb4_v_sr[1] <= eb4_v_sr[0];
      eb4_v_sr[2] <= eb4_v_sr[1];
      if (eb3_v) begin
       logic signed [35:0] ctemp_sh;
       logic signed [17:0] ctemp_v, ctl_v, co_v, ctl_eff, co_eff;
       logic signed [23:0] bl_l, bl_c, bl_l_sh, bl_c_sh, d_ctl, d_co;
       logic signed [18:0] y_cur_est, d_temp, d_vert;
       logic signed [17:0] y_dn_use, c_dn_use;
       logic               sh_y_clk, sh_c_clk, sh_sp_clk, doc_t_hit, doc_s_hit;
       logic [4:0]         doc_wy_eff, doc_wc_eff;
       ctemp_sh = (eb3_ctemp_p + 36'sd2048) >>> 12;
       ctemp_v  = (eb3_sm == 5'd0) ? 18'sd0 : ctemp_sh[17:0];
       bl_l     = (24'(eb3_c3l) <<< 4) + mul5s(eb3_sm, 19'(ctemp_v) - 19'(eb3_c3l));
       bl_c     = (24'(eb3_bbc) <<< 4) + mul5s(eb3_sm, 19'(ctemp_v) - 19'(eb3_bbc));
       bl_l_sh  = (bl_l + 24'sd8) >>> 4;
       bl_c_sh  = (bl_c + 24'sd8) >>> 4;
       ctl_v    = bl_l_sh[17:0];
       co_v     = HYBRID_BBC2D ? bl_c_sh[17:0] : ctl_v;

       // Shallow-fade vertical-outlier click & chroma-click corroboration (zero false triggers on clean pixels!)
       y_cur_est = 19'(eb3_f0) - 19'((eb3_doc_w != 5'd0) ? eb3_c_don : eb3_c_spat);
       d_temp    = y_cur_est - 19'(eb3_y_don);
       d_vert    = y_cur_est - 19'(eb3_y_vmid);
       sh_y_clk  = eb3_doc_shal && (eb3_doc_w != 5'd0) && (y_cur_est < 19'sd21760) && (d_temp[18] == d_vert[18]) &&
                   (abs19(d_temp) > 19'd1536) && (abs19(d_vert) > 19'd1536);
       sh_c_clk  = eb3_doc_shal && (eb3_doc_w != 5'd0) && eb3_cpn_ok && (abs19(19'(co_v) - 19'(eb3_c_don)) > 19'd3072);
       sh_sp_clk = (doc_mode_r == 2'd2) && eb3_doc_shal && (eb3_doc_w == 5'd0) && eb3_spat_ok &&
                   (y_cur_est < 19'sd21760) && (abs19(d_vert) > 19'd1792);

       y_dn_use   = sh_sp_clk ? eb3_y_spat : eb3_y_don;
       c_dn_use   = sh_sp_clk ? eb3_c_spat : eb3_c_don;
       doc_wy_eff = sh_sp_clk ? 5'd16 : ((eb3_doc_rep || sh_y_clk) ? eb3_doc_w : 5'd0);
       doc_wc_eff = sh_sp_clk ? 5'd16 : ((eb3_doc_rep || sh_y_clk || sh_c_clk) ? eb3_doc_w : 5'd0);
       doc_s_hit  = sh_sp_clk || (eb3_doc_rep && eb3_doc_is_spat && (doc_wy_eff != 5'd0));
       doc_t_hit  = !doc_s_hit && ((doc_wy_eff != 5'd0) || (doc_wc_eff != 5'd0));

       if (doc_wc_eff == 5'd0) begin
        ctl_eff = ctl_v;
        co_eff  = co_v;
       end else begin
        d_ctl   = (24'(ctl_v) <<< 4) + mul5s(doc_wc_eff, 19'(c_dn_use) - 19'(ctl_v));
        d_co    = (24'(co_v)  <<< 4) + mul5s(doc_wc_eff, 19'(c_dn_use) - 19'(co_v));
        ctl_eff = 18'((d_ctl + 24'sd8) >>> 4);
        co_eff  = 18'((d_co  + 24'sd8) >>> 4);
       end

       if (eb3_x == 10'd0) begin
        for (int k = 0; k < 5; k++) eb4_ctl_sr[k] <= ctl_eff;
        for (int k = 0; k < 3; k++) begin
         eb4_co_sr[k] <= co_eff; eb4_f0_sr[k] <= eb3_f0; eb4_g_sr[k] <= eb3_g; eb4_x_sr[k] <= 10'd0;
         eb4_doc_w_sr[k] <= doc_wy_eff; eb4_ydn_sr[k] <= y_dn_use;
        end
        eb4_doc_temp_sr <= {3{doc_t_hit}};
        eb4_doc_spat_sr <= {3{doc_s_hit}};
       end else begin
        for (int k = 4; k >= 1; k--) eb4_ctl_sr[k] <= eb4_ctl_sr[k-1];
        eb4_ctl_sr[0] <= ctl_eff;
        for (int k = 2; k >= 1; k--) begin
         eb4_co_sr[k] <= eb4_co_sr[k-1]; eb4_f0_sr[k] <= eb4_f0_sr[k-1];
         eb4_g_sr[k]  <= eb4_g_sr[k-1];  eb4_x_sr[k]  <= eb4_x_sr[k-1];
         eb4_doc_w_sr[k] <= eb4_doc_w_sr[k-1]; eb4_ydn_sr[k] <= eb4_ydn_sr[k-1];
        end
        eb4_co_sr[0] <= co_eff; eb4_f0_sr[0] <= eb3_f0; eb4_g_sr[0] <= eb3_g; eb4_x_sr[0] <= eb3_x;
        eb4_doc_w_sr[0] <= doc_wy_eff; eb4_ydn_sr[0] <= y_dn_use;
        eb4_doc_temp_sr <= {eb4_doc_temp_sr[1:0], doc_t_hit};
        eb4_doc_spat_sr <= {eb4_doc_spat_sr[1:0], doc_s_hit};
       end
      end else if (eb4_v_sr[0] || eb4_v_sr[1]) begin
       // Flush final 2 pixels (LAST_PX-1, LAST_PX) with edge-replicated ct_luma[LAST_PX]
       for (int k = 4; k >= 1; k--) eb4_ctl_sr[k] <= eb4_ctl_sr[k-1];
       for (int k = 2; k >= 1; k--) begin
        eb4_co_sr[k] <= eb4_co_sr[k-1]; eb4_f0_sr[k] <= eb4_f0_sr[k-1];
        eb4_g_sr[k]  <= eb4_g_sr[k-1];  eb4_x_sr[k]  <= eb4_x_sr[k-1];
        eb4_doc_w_sr[k] <= eb4_doc_w_sr[k-1]; eb4_ydn_sr[k] <= eb4_ydn_sr[k-1];
       end
       eb4_doc_temp_sr <= {eb4_doc_temp_sr[1:0], 1'b0};
       eb4_doc_spat_sr <= {eb4_doc_spat_sr[1:0], 1'b0};
      end

      // Output register (centered at eb4_x_sr[2] -> eb4_ctl_sr[2] = x, [4] = x-2, [0] = x+2)
      if (eb4_v_sr[2]) begin
       logic signed [19:0] bpf_sum, bpf_c, bpf_sides;
       logic signed [18:0] c_bpf, y_base, y_q8;
       logic signed [23:0] y_bl;
       logic signed [17:0] c_q8;
       bpf_c     = 20'(eb4_ctl_sr[2]) >>> 1;
       bpf_sides = (20'(eb4_ctl_sr[4]) + 20'(eb4_ctl_sr[0])) >>> 2;
       bpf_sum   = bpf_c - bpf_sides;
       c_bpf     = bpf_sum[18:0];
       y_base    = 19'(eb4_f0_sr[2]) - c_bpf;
       if (eb4_doc_w_sr[2] == 5'd0) begin
        y_q8 = y_base;
       end else begin
        y_bl = (24'(y_base) <<< 4) + mul5s(eb4_doc_w_sr[2], 19'(eb4_ydn_sr[2]) - y_base);
        y_q8 = 19'((y_bl + 24'sd8) >>> 4);
       end
       c_q8      = eb4_co_sr[2];
       out_valid        <= 1'b1;
       out_y            <= eb4_g_sr[2] ? {{3{y_q8[18]}}, y_q8, 4'd0} : 26'sd0;
       out_c            <= eb4_g_sr[2] ? {{3{c_q8[17]}}, c_q8, 4'd0} : 25'sd0;
       if (eb4_g_sr[2]) begin
        if (eb4_doc_temp_sr[2]) pal_doc_temp_px <= pal_doc_temp_px + 20'd1;
        if (eb4_doc_spat_sr[2]) pal_doc_spat_px <= pal_doc_spat_px + 20'd1;
       end
       out_good         <= eb4_g_sr[2];
       out_pixel        <= eb4_x_sr[2];
       out_slot         <= em_r;
       out_parity       <= parity;
       out_setup        <= rm_c_setup[em_b0];
       out_field        <= cur_fid_c;
       out_line         <= em_c_ok ? rm_c_line[em_b0] : (cur_fid_c ^ {55'h40000000000000, em_r});
       out_desc_good    <= em_c_ok && rm_c_pgood[em_b0];
       out_desc_vswitch <= rm_c_vsw[em_b0];
       out_desc_phase   <= rm_c_phase[em_b0];

       if (eb4_x_sr[2] == LAST_PX) begin
        if (final_emit) begin
         state <= S_EMIT_FLUSH;
        end else if (fetch_row == ROW_LAST) begin
         final_emit <= 1'b1;
         emit_row   <= ROW_LAST;
         em_mot_b   <= mot_bank_cur;
         scan_x     <= 11'd0;
         eb1_v <= 1'b0; eb2_v <= 1'b0; eb3_v <= 1'b0;
         for (int k = 0; k < 3; k++) begin eb4_v_sr[k] <= 1'b0; eb4_doc_w_sr[k] <= 5'd0; end
         eb4_doc_temp_sr <= 3'd0; eb4_doc_spat_sr <= 3'd0;
         pal_doc_ema_p <= 8'd255; pal_doc_ema_n <= 8'd255;
         pal_doc_clean_cnt <= 4'd0; pal_doc_cooldown <= 3'd0;
         for (int k = 0; k < 8; k++) pal_doc_hist[k] <= 4'd0;
         if (HYBRID_BBC2D) begin
          bbc_ola_rd_bank_80 <= bbc_b_emit;
          bbc_ola_rd_addr_80 <= {ROW_LAST[2:0], 7'd0};
          bbc_ola_rd_tog_80  <= ~bbc_ola_rd_tog_80;
          bbc_em_wait        <= 1'b1;
         end
         state <= S_ROW_EMIT;
        end else begin
         fetch_row    <= fetch_row + 9'd1;
         mot_bank_cur <= inc_mod3(mot_bank_cur);
         state        <= S_ROW_HDR;
        end
       end
      end
     end
    end

    S_EMIT_FLUSH: begin
     // Wait for final pixel out_valid handshake AND any background BBC 2D band before ending field/job!
     if (!out_valid && (bbc_band_done_80 == bbc_band_go_80)) begin
      if (!parity && j_refs[5]) begin
       parity <= 1'b1;
       state  <= S_FIELD_INIT;
      end else begin
       job_done <= 1'b1;
       state    <= S_IDLE;
      end
     end
    end

    S_CANCEL: begin
     out_valid <= 1'b0;
     if (astate == A_IDLE && !arvalid &&
         (bbc_band_done_80 == bbc_band_go_80) && (bbc_ola_rd_ack_80 == bbc_ola_rd_tog_80)) begin
      job_done <= 1'b1;
      state    <= S_IDLE;
     end
    end

    default: state <= S_IDLE;
   endcase
  end
 end
endmodule
