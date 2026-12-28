// Fixed 480p RGB video-only profile. One outstanding register transaction.
// ready means configuration/readback + supported EDID + current HPD/PLL checks;
// it is not proof of TMDS reception at the television.
module adv7513_control #(
 parameter integer POLL_CYCLES=500000, RETRY_CYCLES=50000000, EDID_POLLS=100,
 parameter bit AUDIO_ENABLE=0,
 parameter integer AUDIO_RATE_HZ=48000,
 // Some capture sinks withdraw clock termination while acquiring video.
 // HPD, EDID, readback and PLL checks remain mandatory in compatibility mode.
 parameter bit REQUIRE_MONITOR_SENSE=1,
 parameter bit DIRECT_480=1'b0,
 parameter bit PAL_MODE=1'b0
)(
 input logic clk,reset,irq_n,
 output logic start,read_cmd,output logic [6:0] address,
 output logic [7:0] reg_address,write_data,
 input logic done,input logic [1:0] bus_error,input logic [7:0] read_data,
 output logic ready,fault,output logic [3:0] fault_code,
 // Runtime audio mode: bit 0 = 48 kHz (vs 44.1 kHz), bit 1 = Non-PCM IEC 61937 (vs LPCM).
 input logic [1:0] audio_mode=(AUDIO_RATE_HZ==48000)?2'b01:2'b00,
 output logic [1:0] audio_mode_applied,
 output logic audio_mode_busy,
 output logic audio_clk_48k,
 // Runtime HDMI AVI InfoFrame active-format aspect (0 = 4:3 pillarboxed, 1 = 16:9 full-frame).
 input logic video_aspect_wide=1'b0,
 output logic video_aspect_applied,
 // Runtime DIRECT_480 / PAL SD scan mode (0 = progressive 480p/576p, 1 = interlaced 480i/576i 2x PR).
 input logic video_interlaced=1'b0,
 output logic video_interlaced_applied,
 // Runtime PAL Direct 576 SD mode (0 = 720p50 VIC 19 @ 74.25 MHz, 1 = 576p/576i @ 27.00 MHz).
 input logic video_sd=1'b0,
 output logic video_sd_applied
);
 (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] irq_sync;
 always_ff @(posedge clk or posedge reset)
  if(reset) irq_sync<=3;else irq_sync<={irq_sync[0],irq_n};
 typedef enum logic [5:0] {DELAY,POLL,POLL_DONE,QUIET,POWER,CLEAR_IRQ,EDID_ADDR,EDID_TRIES,EDID_SEG,
 EDID_DELAY,EDID_STATUS,EDID_STATUS_DONE,EDID_READ,EDID_BYTE,EDID_NEXT,PARSE_WAIT,
 CFG_WRITE,CFG_READ,CFG_CHECK,HPD,HPD_DONE,IRQ,IRQ_DONE,PLL,PLL_DONE,ENABLE,ENABLE_READ,ENABLE_CHECK,
 ACTIVE,AUDIO_MUTE,AUDIO_MUTE_READ,AUDIO_MUTE_CHECK,MODE_WAIT,FAIL_MUTE,RETRY,WAIT_BUS} state_t;
 state_t state,resume_state;
 logic [1:0] active_mode;
 logic reconfig_audio,active_wide,active_interlaced,active_sd,reconfig_avi;
 wire eff_sd = DIRECT_480 || (PAL_MODE && active_sd);
 logic [$clog2(RETRY_CYCLES+1)-1:0] timer;
 logic [7:0] edid_index;
 logic [$clog2(EDID_POLLS+1)-1:0] polls;
 logic [5:0] config_index;
 logic [15:0] config_word;
 logic edid_start,edid_byte_valid,edid_done,edid_valid,edid_supported;
 logic edid_audio;
 logic [7:0] edid_byte;
 localparam logic [7:0] CONNECTION_MASK=REQUIRE_MONITOR_SENSE?8'h60:8'h40;
 localparam logic [7:0] CONNECTION_IRQ_MASK=REQUIRE_MONITOR_SENSE?8'hc0:8'h80;
 // synthesis translate_off
 initial if(AUDIO_RATE_HZ!=48000 && AUDIO_RATE_HZ!=44100)$fatal(1,"unsupported HDMI audio rate");
 // synthesis translate_on
 edid_480p_check #(.AUDIO_RATE_HZ(AUDIO_RATE_HZ),.DIRECT_480(DIRECT_480),.PAL_MODE(PAL_MODE)) check_edid(.clk,.reset,.start(edid_start),.byte_valid(edid_byte_valid),.byte_data(edid_byte),
  .busy(),.done(edid_done),.valid_edid(edid_valid),.supported(edid_supported),.audio_supported(edid_audio));
 always_comb begin
  case(config_index)
   0: config_word=16'h9803;
   1: config_word=16'h9ae0;
   2: config_word=16'h9c30;
   3: config_word=16'h9d61;
   4: config_word=16'ha2a4;
   5: config_word=16'ha3a4;
   6: config_word=16'he0d0;
   7: config_word=16'hf900;
   8: config_word=16'h1500;
   9: config_word=16'h1630;
   10: config_word=16'h1700;
   11: config_word=16'h1846;
   12: config_word=16'h4000;
   13: config_word=16'h4401;
   14: config_word=16'h4ac0;
   15: config_word=(eff_sd && active_interlaced) ? 16'h3bc2 : 16'h3bc0;
   16: config_word=eff_sd ? (PAL_MODE ? (active_interlaced ? (active_wide ? 16'h3c16 : 16'h3c15)
                                                           : (active_wide ? 16'h3c12 : 16'h3c11))
                                      : (active_interlaced ? (active_wide ? 16'h3c07 : 16'h3c06)
                                                           : (active_wide ? 16'h3c03 : 16'h3c02)))
                          : (PAL_MODE ? 16'h3c13 : 16'h3c04);
   17: config_word=16'h5510;
   // AVI PB2: C=01 (ITU-R BT.601 / SMPTE 170M).
   //   720p:    M=10 (16:9 frame), AFD R=1010 (16:9) or R=1001 (4:3 pillarbox).
   //   480/576: M=10 R=1010 (0x6A) for 16:9 Anamorphic, M=01 R=1001 (0x59) for true 4:3.
   18: config_word=eff_sd ? (active_wide ? 16'h566a : 16'h5659)
                          : (active_wide ? 16'h566a : 16'h5669);
   19: config_word=16'h5704;
   20: config_word=16'h4a80;
   21: config_word=16'h4411;
   22: config_word=16'haf06;
   23: config_word=16'hba60;
   24: config_word={8'h94,CONNECTION_IRQ_MASK};
   25: config_word=16'h9500;
   // Opt-in 44.1/48 kHz 16-bit LPCM or IEC 61937 Non-PCM, standard I2S0, 256fs MCLK.
   // Audio packets stay disabled until all metadata has been read back.
   26: config_word=16'h0100;
   27: config_word=16'h0218;
   28: config_word=active_mode[0] ? 16'h0300 : 16'h0380; // N=6144 (48k) / 6272 (44.1k)
   29: config_word=16'h0a01;
   30: config_word=16'h0b2e;
   31: config_word=16'h0c84;
   32: config_word=16'h0e01;
   33: config_word=active_mode[1] ? 16'h1280 : 16'h1200; // CS bit 1: Non-PCM vs LPCM
   34: config_word=16'h1300;
   35: config_word=16'h1402;
   36: config_word=active_mode[0] ? 16'h1520 : 16'h1500; // 48 kHz vs 44.1 kHz
   37: config_word=16'h4aa0;
   38: config_word=active_mode[1] ? 16'h7300 : 16'h7301; // InfoFrame: Refer to Stream vs 2ch LPCM
   39: config_word=16'h7400;
   40: config_word=16'h7500;
   41: config_word=16'h7600;
   42: config_word=16'h7700;
   43: config_word=16'h4a80;
   44: config_word=16'h4479;
   default:config_word=16'h4411;
  endcase
 end
 task automatic issue(input logic rd,input logic [6:0] dev,input logic [7:0] regnum,value,input state_t next_state);
  start<=1;read_cmd<=rd;address<=dev;reg_address<=regnum;write_data<=value;
  resume_state<=next_state;state<=WAIT_BUS;
 endtask
 task automatic fail(input logic [3:0] why);
  ready<=0;fault<=1;fault_code<=why;reconfig_audio<=0;reconfig_avi<=0;audio_mode_busy<=0;state<=FAIL_MUTE;
 endtask
 always_ff @(posedge clk or posedge reset) begin
  if(reset) begin
   state<=DELAY;resume_state<=DELAY;timer<=0;polls<=0;edid_index<=0;config_index<=0;
   start<=0;read_cmd<=0;address<=7'h39;reg_address<=0;write_data<=0;
   ready<=0;fault<=0;fault_code<=0;edid_start<=0;edid_byte_valid<=0;edid_byte<=0;
   active_mode<=(AUDIO_RATE_HZ==48000)?2'b01:2'b00;
   audio_mode_applied<=(AUDIO_RATE_HZ==48000)?2'b01:2'b00;
   audio_clk_48k<=(AUDIO_RATE_HZ==48000)?1'b1:1'b0;
   audio_mode_busy<=0;reconfig_audio<=0;
   active_wide<=1'b0;video_aspect_applied<=1'b0;
   active_interlaced<=1'b0;video_interlaced_applied<=1'b0;
   active_sd<=1'b0;video_sd_applied<=1'b0;
   reconfig_avi<=1'b0;
  end else begin
   start<=0;edid_start<=0;edid_byte_valid<=0;
   // A latched HPD/monitor interrupt revokes video immediately after the
   // input synchronizer, even while a health-check transaction is in flight.
   if(ready && !irq_sync[1]) ready<=0;
   case(state)
    WAIT_BUS:if(done) begin
     if(bus_error!=0) begin ready<=0;fault<=1;fault_code<=bus_error==1?4'd3:4'd4;reconfig_audio<=0;reconfig_avi<=0;audio_mode_busy<=0;timer<=0;state<=RETRY;end
     else state<=resume_state;
    end
    DELAY:if(timer==POLL_CYCLES-1) begin timer<=0;state<=POLL;end else timer<=timer+1'b1;
    POLL:issue(1,7'h39,8'h42,0,POLL_DONE);
    POLL_DONE:if((read_data & CONNECTION_MASK)==CONNECTION_MASK) begin ready<=0;state<=QUIET;end
      else begin active_mode<=audio_mode;audio_clk_48k<=audio_mode[0];audio_mode_applied<=audio_mode;active_sd<=PAL_MODE && video_sd;video_sd_applied<=PAL_MODE && video_sd;state<=DELAY;end
    QUIET:issue(0,7'h39,8'ha1,8'h3c,POWER);
    POWER:issue(0,7'h39,8'h41,8'h10,CLEAR_IRQ);
    CLEAR_IRQ:issue(0,7'h39,8'h96,8'hc0,EDID_ADDR);
    EDID_ADDR:issue(0,7'h39,8'h43,8'h7e,EDID_TRIES);
    EDID_TRIES:issue(0,7'h39,8'hc9,8'h03,EDID_SEG);
    EDID_SEG:begin polls<=0;timer<=0;issue(0,7'h39,8'hc4,0,EDID_DELAY);end
    EDID_DELAY:if(timer==POLL_CYCLES-1) begin timer<=0;state<=EDID_STATUS;end else timer<=timer+1'b1;
    EDID_STATUS:issue(1,7'h39,8'h96,0,EDID_STATUS_DONE);
    EDID_STATUS_DONE:begin
     if((read_data & CONNECTION_IRQ_MASK)!=0) fail(6);
     else if(read_data[2]) begin edid_start<=1;edid_index<=0;state<=EDID_READ;end
     else if(polls==EDID_POLLS-1) fail(2);
     else begin polls<=polls+1;state<=EDID_DELAY;end
    end
    EDID_READ:issue(1,7'h3f,edid_index,0,EDID_BYTE);
    EDID_BYTE:begin edid_byte<=read_data;edid_byte_valid<=1;state<=EDID_NEXT;end
    EDID_NEXT:if(edid_index==255) state<=PARSE_WAIT;
      else begin edid_index<=edid_index+1'b1;state<=EDID_READ;end
    PARSE_WAIT:if(edid_done) begin
     if(!edid_valid || !edid_supported) fail(1);
     else begin active_mode<=audio_mode;audio_clk_48k<=audio_mode[0];active_wide<=video_aspect_wide;active_sd<=PAL_MODE && video_sd;active_interlaced<=(DIRECT_480 || (PAL_MODE && video_sd)) && video_interlaced;reconfig_audio<=0;reconfig_avi<=0;audio_mode_busy<=0;config_index<=0;state<=CFG_WRITE;end
    end
    CFG_WRITE:issue(0,7'h39,config_word[15:8],config_word[7:0],CFG_READ);
    CFG_READ:issue(1,7'h39,config_word[15:8],0,CFG_CHECK);
    CFG_CHECK:if(read_data!=config_word[7:0]) fail(5);
      else if(reconfig_avi && config_index==20) begin
       reconfig_avi<=0;
       video_aspect_applied<=active_wide;
       video_interlaced_applied<=active_interlaced;
       video_sd_applied<=active_sd;
       timer<=0;
       state<=ready?ACTIVE:HPD;
      end else if(config_index==44) begin
       audio_mode_applied<=active_mode;
       video_aspect_applied<=active_wide;
       video_interlaced_applied<=active_interlaced;
       video_sd_applied<=active_sd;
       audio_mode_busy<=0;
       if(reconfig_audio) begin
        reconfig_audio<=0;
        timer<=0;
        state<=ready?ACTIVE:HPD;
       end else state<=HPD;
      end else if(config_index==25 && !(AUDIO_ENABLE && edid_audio)) begin
       audio_mode_applied<=active_mode;
       video_aspect_applied<=active_wide;
       video_interlaced_applied<=active_interlaced;
       video_sd_applied<=active_sd;
       state<=HPD;
      end else begin config_index<=config_index+1'b1;state<=CFG_WRITE;end
    HPD:issue(1,7'h39,8'h42,0,HPD_DONE);
    HPD_DONE:if((read_data & CONNECTION_MASK)!=CONNECTION_MASK) fail(6);else state<=IRQ;
    IRQ:issue(1,7'h39,8'h96,0,IRQ_DONE);
    IRQ_DONE:if((read_data & CONNECTION_IRQ_MASK)!=0) fail(6);else state<=PLL;
    PLL:issue(1,7'h39,8'h9e,0,PLL_DONE);
    PLL_DONE:if(!read_data[4]) fail(7);
      else if(ready) begin timer<=0;state<=ACTIVE;end else state<=ENABLE;
    ENABLE:issue(0,7'h39,8'ha1,0,ENABLE_READ);
    ENABLE_READ:issue(1,7'h39,8'ha1,0,ENABLE_CHECK);
    ENABLE_CHECK:if(!irq_sync[1]) fail(6);
      else if(read_data!=0) fail(5);
      else begin ready<=1;fault<=0;fault_code<=0;timer<=0;state<=ACTIVE;end
    ACTIVE:if(!irq_sync[1]) begin timer<=0;state<=HPD;end
      else if(audio_mode!=audio_mode_applied) begin
       if(AUDIO_ENABLE && edid_audio) begin
        active_mode<=audio_mode;reconfig_audio<=1;audio_mode_busy<=1;state<=AUDIO_MUTE;
       end else begin
        active_mode<=audio_mode;audio_clk_48k<=audio_mode[0];audio_mode_applied<=audio_mode;
       end
      end else if(PAL_MODE && (video_sd!=video_sd_applied)) begin
       // Clock-frequency switch (74.25 <-> 27.00 MHz): mute TMDS, let ADV7513 PLL settle,
       // reprogram VIC/PR/AVI, then verify HPD+PLL before re-enabling TMDS cleanly.
       ready<=1'b0;active_sd<=video_sd;active_wide<=video_aspect_wide;
       active_interlaced<=video_sd && video_interlaced;
       reconfig_avi<=1'b1;config_index<=6'd14;timer<=0;
       issue(0,7'h39,8'ha1,8'h3c,MODE_WAIT);
      end else if((video_aspect_wide!=video_aspect_applied) || (eff_sd && (video_interlaced!=video_interlaced_applied))) begin
       active_wide<=video_aspect_wide;active_interlaced<=eff_sd && video_interlaced;reconfig_avi<=1;config_index<=6'd14;state<=CFG_WRITE;
      end else if(timer==POLL_CYCLES-1) begin timer<=0;state<=HPD;end
      else timer<=timer+1'b1;
    MODE_WAIT:if(timer==POLL_CYCLES-1) begin timer<=0;state<=CFG_WRITE;end else timer<=timer+1'b1;
    // Runtime audio rate/format switch: mute audio packets (keep AVI InfoFrame 0x11)
    // before reprogramming N, Channel Status, and Audio InfoFrame without blanking video.
    AUDIO_MUTE:issue(0,7'h39,8'h44,8'h11,AUDIO_MUTE_READ);
    AUDIO_MUTE_READ:issue(1,7'h39,8'h44,0,AUDIO_MUTE_CHECK);
    AUDIO_MUTE_CHECK:if(read_data!=8'h11) fail(5);
      else begin audio_clk_48k<=active_mode[0];config_index<=6'd26;state<=CFG_WRITE;end
    FAIL_MUTE:begin timer<=0;issue(0,7'h39,8'ha1,8'h3c,RETRY);end
    RETRY:begin
     active_mode<=audio_mode;audio_clk_48k<=audio_mode[0];audio_mode_applied<=audio_mode;
     active_sd<=PAL_MODE && video_sd;video_sd_applied<=PAL_MODE && video_sd;
     if(timer==RETRY_CYCLES-1) begin timer<=0;state<=POLL;end else timer<=timer+1'b1;
    end
    default:fail(4);
   endcase
  end
 end
endmodule
