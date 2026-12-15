// Single-master, one-byte register access. Open-drain outputs only.
// QUARTER=125 at 50 MHz gives conservative <=100 kHz SCL.
module i2c_register_master #(
 parameter integer QUARTER=125, TIMEOUT_CYCLES=250000,
 parameter bit BUS_CLEAR=0
)(
 input logic clk,reset,start,read_cmd,
 input logic [6:0] address,
 input logic [7:0] reg_address,write_data,
 input logic scl_in,sda_in,
 output logic scl_low,sda_low,busy,done,
 output logic [1:0] error, // 0 success, 1 NACK, 2 bus timeout
 output wire [1:0] bus_levels,
 output logic recovery_attempted,recovery_failed,
 output logic [7:0] read_data
);
 (* altera_attribute="-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS" *) logic [1:0] scl_sync,sda_sync;
 assign bus_levels={scl_sync[1],sda_sync[1]};
 always_ff @(posedge clk or posedge reset)
  if(reset) begin scl_sync<=3;sda_sync<=3;end
  else begin scl_sync<={scl_sync[0],scl_in};sda_sync<={sda_sync[0],sda_in};end
 typedef enum logic [5:0] {IDLE,FREE,START,START_HOLD,TX_SET,TX_RISE,TX_HIGH,TX_FALL,
 ACK_SET,ACK_RISE,ACK_HIGH,ACK_FALL,REP_SET,REP_RISE,REP_HIGH,
 RX_SET,RX_RISE,RX_HIGH,RX_FALL,NACK_SET,NACK_RISE,NACK_HIGH,NACK_FALL,
 STOP_SET,STOP_RISE,STOP_HIGH,STOP_RELEASE,STOP_DONE,CLEAR_LOW,CLEAR_RISE,CLEAR_HIGH,CLEAR_FALL} state_t;
 state_t state;
 logic [$clog2(QUARTER+1)-1:0] divider;
 logic [$clog2(TIMEOUT_CYCLES+1)-1:0] watchdog;
 logic [7:0] tx,subaddr,data_latched;
 logic [6:0] addr_latched;
 logic reading,nack,clearing;
 logic [3:0] clear_count;
 logic [1:0] stage;
 logic [2:0] bit_index;
 always_ff @(posedge clk or posedge reset) begin
  if(reset) begin
   state<=IDLE;scl_low<=0;sda_low<=0;busy<=0;done<=0;error<=0;read_data<=0;
   divider<=0;watchdog<=0;tx<=0;subaddr<=0;data_latched<=0;addr_latched<=0;
   reading<=0;nack<=0;stage<=0;bit_index<=7;
   clearing<=0;clear_count<=0;recovery_attempted<=0;recovery_failed<=0;
  end else begin
   done<=0;
   if(!busy) begin
    divider<=0;watchdog<=0;
    if(start) begin
     busy<=1;error<=0;read_data<=0;state<=FREE;tx<={address,1'b0};
     subaddr<=reg_address;data_latched<=write_data;addr_latched<=address;
     reading<=read_cmd;stage<=0;bit_index<=7;nack<=0;
     clearing<=0;clear_count<=0;recovery_attempted<=0;recovery_failed<=0;
    end
   end else if(watchdog==TIMEOUT_CYCLES-1) begin
    scl_low<=0;sda_low<=0;busy<=0;done<=1;error<=2;state<=IDLE;
    recovery_failed<=recovery_attempted;
   end else begin
    watchdog<=watchdog+1'b1;
    if(divider==QUARTER-1) begin
     divider<=0;
     case(state)
      FREE: if(scl_sync[1] && sda_sync[1]) state<=START;
       else if(BUS_CLEAR && scl_sync[1] && !sda_sync[1] && !recovery_attempted) begin
        recovery_attempted<=1;clearing<=1;clear_count<=0;state<=CLEAR_LOW;
       end
      // Single-master bus clear; never drive either bus line high.
      // At most nine pulses per command, all within the original watchdog.
      CLEAR_LOW: begin scl_low<=1;sda_low<=0;state<=CLEAR_RISE;end
      CLEAR_RISE: begin scl_low<=0;state<=CLEAR_HIGH;end
      CLEAR_HIGH: if(scl_sync[1]) state<=CLEAR_FALL;
      CLEAR_FALL: begin
       scl_low<=1;clear_count<=clear_count+1'b1;
       if(sda_sync[1] || clear_count==8) state<=STOP_SET;
       else state<=CLEAR_LOW;
      end
      START: begin sda_low<=1;state<=START_HOLD;end
      START_HOLD: begin scl_low<=1;state<=TX_SET;end
      TX_SET: begin sda_low<=!tx[bit_index];state<=TX_RISE;end
      TX_RISE: begin scl_low<=0;state<=TX_HIGH;end
      TX_HIGH: if(scl_sync[1]) state<=TX_FALL;
      TX_FALL: begin
       scl_low<=1;
       if(bit_index==0) state<=ACK_SET;
       else begin bit_index<=bit_index-1'b1;state<=TX_SET;end
      end
      ACK_SET: begin sda_low<=0;state<=ACK_RISE;end
      ACK_RISE: begin scl_low<=0;state<=ACK_HIGH;end
      ACK_HIGH: if(scl_sync[1]) begin nack<=sda_sync[1];state<=ACK_FALL;end
      ACK_FALL: begin
       scl_low<=1;bit_index<=7;
       if(nack) begin error<=1;state<=STOP_SET;end
       else case(stage)
        0:begin tx<=subaddr;stage<=1;state<=TX_SET;end
        1:if(reading) begin stage<=3;state<=REP_SET;end
          else begin tx<=data_latched;stage<=2;state<=TX_SET;end
        2:state<=STOP_SET;
        3:state<=RX_SET;
       endcase
      end
      REP_SET: begin sda_low<=0;state<=REP_RISE;end
      REP_RISE: begin scl_low<=0;state<=REP_HIGH;end
      REP_HIGH: if(scl_sync[1]) begin tx<={addr_latched,1'b1};state<=START;end
      RX_SET: begin sda_low<=0;state<=RX_RISE;end
      RX_RISE: begin scl_low<=0;state<=RX_HIGH;end
      RX_HIGH: if(scl_sync[1]) begin read_data[bit_index]<=sda_sync[1];state<=RX_FALL;end
      RX_FALL: begin
       scl_low<=1;
       if(bit_index==0) state<=NACK_SET;
       else begin bit_index<=bit_index-1'b1;state<=RX_SET;end
      end
      NACK_SET: begin sda_low<=0;state<=NACK_RISE;end
      NACK_RISE: begin scl_low<=0;state<=NACK_HIGH;end
      NACK_HIGH: if(scl_sync[1]) state<=NACK_FALL;
      NACK_FALL: begin scl_low<=1;state<=STOP_SET;end
      STOP_SET: begin sda_low<=1;state<=STOP_RISE;end
      STOP_RISE: begin scl_low<=0;state<=STOP_HIGH;end
      STOP_HIGH: if(scl_sync[1]) state<=STOP_RELEASE;
      STOP_RELEASE: begin sda_low<=0;state<=STOP_DONE;end
      STOP_DONE: if(scl_sync[1] && sda_sync[1]) begin
       if(clearing) begin clearing<=0;state<=FREE;end
       else begin busy<=0;done<=1;state<=IDLE;end
      end
      default:begin error<=2;scl_low<=0;sda_low<=0;busy<=0;done<=1;state<=IDLE;end
     endcase
    end else divider<=divider+1'b1;
   end
  end
 end
endmodule
