// SPDX-License-Identifier: GPL-3.0-or-later
// Closed-loop TI AMC6821 temperature-to-RPM fan controller over the shared I2C master.
// Tachometer targets follow the TI AMC6821 datasheet (SBAS386C) count formula
// 6,000,000 / (3,000 + 127 * idx) across the DE25-Nano thermal curve.
module amc6821_fan #(parameter integer POLL_CYCLES=50000000)(
 input wire clk,reset,
 output logic request,read_cmd,output logic[7:0] reg_address,write_data,
 input wire accept,done,input wire[1:0] error,input wire[7:0] read_data,
 output logic configured,temperature_valid,fault,
 output logic signed[8:0] fpga_temperature,board_temperature,
 output logic[15:0] measured_tach,output logic[10:0] target_tach
);
 typedef enum logic[4:0] {ID,ID_CHECK,CONFIG_WRITE,CONFIG_READ,CONFIG_CHECK,
  LOCAL_READ,LOCAL_KEEP,FRAC_READ,REMOTE_READ,REMOTE_KEEP,TACH_LOW,TACH_KEEP,TACH_HIGH,SAMPLE,
  APPLY_LOW_ZERO,APPLY_HIGH,APPLY_LOW,WAIT_POLL,FAIL_MODE,FAIL_PWM,RETRY,REQUEST,RESPONSE} state_t;
 state_t state,resume_state;
 logic[$clog2(POLL_CYCLES+1)-1:0] timer;
 logic[3:0] config_index;logic[15:0] config_word;
 logic[7:0] result,local_sample,remote_sample,tach_low;
 logic emergency,identified;
 logic[2:0] startup_wait;
 logic signed[8:0] policy_temperature;
 wire signed[8:0] local_value={local_sample[7],local_sample};
 wire signed[8:0] remote_value=$signed({remote_sample[7],remote_sample})-9'sd21;
 wire signed[8:0] hottest=local_value>remote_value?local_value:remote_value;
 logic[5:0] curve_index;logic[10:0] curve_tach;
 always_comb begin
  if(hottest<=9'sd35)curve_index=1;
  else if(hottest>=9'sd90)curve_index=55;
  else curve_index=6'(hottest-9'sd35);
  case(curve_index)
   6'd1:curve_tach=11'd1918;
   6'd2:curve_tach=11'd1843;
   6'd3:curve_tach=11'd1774;
   6'd4:curve_tach=11'd1710;
   6'd5:curve_tach=11'd1650;
   6'd6:curve_tach=11'd1594;
   6'd7:curve_tach=11'd1542;
   6'd8:curve_tach=11'd1494;
   6'd9:curve_tach=11'd1448;
   6'd10:curve_tach=11'd1405;
   6'd11:curve_tach=11'd1364;
   6'd12:curve_tach=11'd1326;
   6'd13:curve_tach=11'd1290;
   6'd14:curve_tach=11'd1255;
   6'd15:curve_tach=11'd1223;
   6'd16:curve_tach=11'd1192;
   6'd17:curve_tach=11'd1163;
   6'd18:curve_tach=11'd1135;
   6'd19:curve_tach=11'd1108;
   6'd20:curve_tach=11'd1083;
   6'd21:curve_tach=11'd1058;
   6'd22:curve_tach=11'd1035;
   6'd23:curve_tach=11'd1013;
   6'd24:curve_tach=11'd992;
   6'd25:curve_tach=11'd971;
   6'd26:curve_tach=11'd952;
   6'd27:curve_tach=11'd933;
   6'd28:curve_tach=11'd915;
   6'd29:curve_tach=11'd897;
   6'd30:curve_tach=11'd881;
   6'd31:curve_tach=11'd864;
   6'd32:curve_tach=11'd849;
   6'd33:curve_tach=11'd834;
   6'd34:curve_tach=11'd819;
   6'd35:curve_tach=11'd805;
   6'd36:curve_tach=11'd792;
   6'd37:curve_tach=11'd779;
   6'd38:curve_tach=11'd766;
   6'd39:curve_tach=11'd754;
   6'd40:curve_tach=11'd742;
   6'd41:curve_tach=11'd731;
   6'd42:curve_tach=11'd719;
   6'd43:curve_tach=11'd709;
   6'd44:curve_tach=11'd698;
   6'd45:curve_tach=11'd688;
   6'd46:curve_tach=11'd678;
   6'd47:curve_tach=11'd668;
   6'd48:curve_tach=11'd659;
   6'd49:curve_tach=11'd650;
   6'd50:curve_tach=11'd641;
   6'd51:curve_tach=11'd633;
   6'd52:curve_tach=11'd624;
   6'd53:curve_tach=11'd616;
   6'd54:curve_tach=11'd608;
   6'd55:curve_tach=11'd600;
   default:curve_tach=11'd600;
  endcase
  case(config_index)
   0:config_word=16'h3f82; // Keep independent THERM full-speed override enabled.
   1:config_word=16'h009f; // Software duty mode during initialization.
   2:config_word=16'h22ff; // Full duty until all configuration and samples pass.
   3:config_word=16'h0498; // Demo: required mode bit, two pulses/rev, OVR enabled.
   4:config_word=16'h013f; // TACH enabled, continuous tach mode, PWM enabled.
   5:config_word=16'h203d; // Demo PWM frequency/spin-up characteristics.
   6:config_word=16'h1f02; // Full-speed target 600 = 10,000 RPM.
   7:config_word=16'h1e58;
   8:config_word=16'h00bf; // Demo closed-loop software RPM mode.
   default:config_word=16'h009f;
  endcase
 end
 task automatic issue(input logic rd,input logic[7:0] regnum,data,input state_t next_state,input logic failure_path);
  begin request<=1;read_cmd<=rd;reg_address<=regnum;write_data<=data;resume_state<=next_state;emergency<=failure_path;state<=REQUEST;end
 endtask
 always_ff @(posedge clk or posedge reset)begin
  if(reset)begin
   state<=ID;resume_state<=ID;request<=0;read_cmd<=0;reg_address<=0;write_data<=0;
   configured<=0;temperature_valid<=0;fault<=0;identified<=0;startup_wait<=0;timer<=0;config_index<=0;result<=0;
   local_sample<=8'h80;remote_sample<=8'h80;tach_low<=0;measured_tach<=0;
   fpga_temperature<=0;board_temperature<=0;policy_temperature<=9'sd90;target_tach<=11'd600;emergency<=0;
  end else case(state)
   REQUEST:if(accept)begin request<=0;state<=RESPONSE;end
   RESPONSE:if(done)begin
    result<=read_data;
    if(error!=0&&!emergency)begin
     fault<=1;configured<=0;temperature_valid<=0;target_tach<=600;timer<=0;
     state<=identified?FAIL_MODE:RETRY;
    end else state<=resume_state;
   end
   ID:issue(1,8'h3d,0,ID_CHECK,0);
   ID_CHECK:if(result==8'h21)begin identified<=1;config_index<=0;state<=CONFIG_WRITE;end
    else begin fault<=1;configured<=0;temperature_valid<=0;timer<=0;state<=RETRY;end
   CONFIG_WRITE:issue(0,config_word[15:8],config_word[7:0],CONFIG_READ,0);
   CONFIG_READ:issue(1,config_word[15:8],0,CONFIG_CHECK,0);
   CONFIG_CHECK:if((config_index==0 ? (result&8'h80) : result)!=(config_index==0 ? 8'h80 : config_word[7:0]))begin
     fault<=1;configured<=0;temperature_valid<=0;timer<=0;state<=FAIL_MODE;
    end else if(config_index==8)begin configured<=1;target_tach<=600;startup_wait<=4;timer<=0;state<=WAIT_POLL;end
    else begin config_index<=config_index+1'b1;state<=CONFIG_WRITE;end
   WAIT_POLL:if(timer==POLL_CYCLES-1)begin timer<=0;state<=LOCAL_READ;end else timer<=timer+1'b1;
   LOCAL_READ:issue(1,8'h0a,0,LOCAL_KEEP,0);
   LOCAL_KEEP:begin local_sample<=result;state<=FRAC_READ;end
   FRAC_READ:issue(1,8'h06,0,REMOTE_READ,0); // Latches the corresponding remote high byte.
   REMOTE_READ:issue(1,8'h0b,0,REMOTE_KEEP,0);
   REMOTE_KEEP:begin remote_sample<=result;state<=TACH_LOW;end
   TACH_LOW:issue(1,8'h08,0,TACH_KEEP,0);
   TACH_KEEP:begin tach_low<=result;state<=TACH_HIGH;end
   TACH_HIGH:issue(1,8'h09,0,SAMPLE,0);
   SAMPLE:begin
    measured_tach<={result,tach_low};
    if(local_sample==8'h80||remote_sample==8'h80||{result,tach_low}==16'hffff||{result,tach_low}==16'h0000)begin
     temperature_valid<=0;target_tach<=600;timer<=0;
     // The demo's spin-up lasts two seconds; tach monitoring starts afterward.
     // Permit four incomplete startup samples at full speed, without restarting.
     if(startup_wait!=0)begin startup_wait<=startup_wait-1'b1;state<=WAIT_POLL;end
     else begin fault<=1;configured<=0;state<=FAIL_MODE;end
    end else begin
     startup_wait<=0;
     fpga_temperature<=remote_value;board_temperature<=local_value;temperature_valid<=1;fault<=0;
     if(!temperature_valid||hottest>=90||hottest>policy_temperature+9'sd1||hottest<policy_temperature-9'sd1)begin
      target_tach<=curve_tach;policy_temperature<=hottest;state<=APPLY_LOW_ZERO;
     end else begin timer<=0;state<=WAIT_POLL;end
    end
   end
   // Zero low byte first: intermediate target never requests a slower speed
   // than either endpoint when crossing a high-byte boundary.
   APPLY_LOW_ZERO:issue(0,8'h1e,0,APPLY_HIGH,0);
   APPLY_HIGH:issue(0,8'h1f,{5'd0,target_tach[10:8]},APPLY_LOW,0);
   APPLY_LOW:begin issue(0,8'h1e,target_tach[7:0],WAIT_POLL,0);timer<=0;end
   FAIL_MODE:issue(0,8'h00,8'h9f,FAIL_PWM,1);
   FAIL_PWM:begin issue(0,8'h22,8'hff,RETRY,1);timer<=0;end
   RETRY:if(timer==POLL_CYCLES-1)begin timer<=0;state<=ID;end else timer<=timer+1'b1;
   default:begin request<=0;configured<=0;temperature_valid<=0;fault<=1;timer<=0;state<=FAIL_MODE;end
  endcase
 end
endmodule
