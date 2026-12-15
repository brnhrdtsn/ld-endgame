// Two command clients, one physical I2C master. HDMI has one queued pulse;
// fan uses a held request. Ownership lasts through completion, including errors.
module i2c_command_share(
 input wire clk,reset,
 input wire h_start,h_read,input wire[6:0] h_address,input wire[7:0] h_reg,h_data,
 output logic h_done,output logic[1:0] h_error,output logic[7:0] h_result,
 input wire f_request,f_read,input wire[7:0] f_reg,f_data,
 output wire f_accept,output logic f_done,output logic[1:0] f_error,output logic[7:0] f_result,
 output logic start,read_cmd,output logic[6:0] address,output logic[7:0] reg_address,write_data,
 input wire busy,done,input wire[1:0] error,input wire[7:0] read_data
);
 logic pending,queued_read,active,owner_f,last_f;
 logic[6:0] queued_address;logic[7:0] queued_reg,queued_data;
 wire idle=!active&&!busy&&!start;
 wire grant_f=idle&&f_request&&(!pending||!last_f);
 assign f_accept=grant_f&&!reset;
 always_ff @(posedge clk or posedge reset) begin
  if(reset)begin
   pending<=0;queued_read<=0;queued_address<=0;queued_reg<=0;queued_data<=0;
   active<=0;owner_f<=0;last_f<=1;start<=0;read_cmd<=0;address<=0;reg_address<=0;write_data<=0;
   h_done<=0;h_error<=0;h_result<=0;f_done<=0;f_error<=0;f_result<=0;
  end else begin
   start<=0;h_done<=0;f_done<=0;
   if(h_start)begin pending<=1;queued_read<=h_read;queued_address<=h_address;queued_reg<=h_reg;queued_data<=h_data;end
   if(idle)begin
    if(grant_f)begin
     start<=1;active<=1;owner_f<=1;last_f<=1;
     read_cmd<=f_read;address<=7'h2e;reg_address<=f_reg;write_data<=f_data;
    end else if(pending)begin
     start<=1;active<=1;owner_f<=0;last_f<=0;pending<=0;
     read_cmd<=queued_read;address<=queued_address;reg_address<=queued_reg;write_data<=queued_data;
    end
   end
   if(active&&done)begin
    active<=0;
    if(owner_f)begin f_done<=1;f_error<=error;f_result<=read_data;end
    else begin h_done<=1;h_error<=error;h_result<=read_data;end
   end
  end
 end
 // synthesis translate_off
 always @(posedge clk)if(!reset)begin
  if(h_start&&pending)$fatal(1,"HDMI issued a second outstanding command");
  if(start&&busy)$fatal(1,"I2C command collision");
 end
 // synthesis translate_on
endmodule
