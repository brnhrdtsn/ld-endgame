// Fully pipelined vectoring CORDIC. Phase wraps at one 24-bit turn.
module ntsc_fm_phase #(parameter logic [36:0] RF_POWER_MIN=37'd6028210)(
 input logic clk,reset,en,in_valid,in_good,
 input logic signed [17:0] in_i,in_q,
 input logic [63:0] in_index,
 output logic out_valid,out_good,out_supported,
 output logic signed [23:0] out_phase,
 output wire[36:0] out_power,output logic [63:0] out_index
, output wire drain_idle
);

 function automatic logic signed [24:0] angle(input integer k);
  case(k)
   0: angle=25'sd2097152;
   1: angle=25'sd1238021;
   2: angle=25'sd654136;
   3: angle=25'sd332050;
   4: angle=25'sd166669;
   5: angle=25'sd83416;
   6: angle=25'sd41718;
   7: angle=25'sd20860;
   8: angle=25'sd10430;
   9: angle=25'sd5215;
   10: angle=25'sd2608;
   11: angle=25'sd1304;
   12: angle=25'sd652;
   13: angle=25'sd326;
   14: angle=25'sd163;
   15: angle=25'sd81;
   default:angle=0;
  endcase
 endfunction
 logic signed [21:0] x[0:16],y[0:16];
 logic signed [24:0] z[0:16];
 logic [16:0] valid_pipe,good_pipe,support_pipe;
 logic [63:0] indices[0:16];
 (* ramstyle="M20K" *) logic[36:0] powers[0:31];logic[4:0] power_write;logic[36:0] power_out;
 // Input magnitude is tested before the CORDIC gain, in ADC half-codes Q4.
 wire [35:0] ii=$signed(in_i)*$signed(in_i),qq=$signed(in_q)*$signed(in_q);
 wire [36:0] power={1'b0,ii}+{1'b0,qq};
 always_ff @(posedge clk)begin
  if(en&&!reset)begin powers[power_write]<=power;power_out<=powers[5'(power_write-5'd16)];end
 end
 always_ff @(posedge clk)begin if(reset)power_write<=0;else if(en)power_write<=power_write+1'b1;end
 always_ff @(posedge clk) begin
  if(reset) begin valid_pipe<=0;good_pipe<=0;support_pipe<=0;end
  else if(en) begin
   valid_pipe<={valid_pipe[15:0],in_valid};
   good_pipe<={good_pipe[15:0],in_good && power>=RF_POWER_MIN};
   support_pipe<={support_pipe[15:0],in_good};
   indices[0]<=in_index;
   x[0]<=in_i[17]?-22'($signed(in_i)):22'($signed(in_i));
   y[0]<=in_i[17]?-22'($signed(in_q)):22'($signed(in_q));
   z[0]<=in_i[17]?(in_q[17]?-25'sd8388608:25'sd8388608):25'sd0;
   for(int k=0;k<16;k++) begin
    indices[k+1]<=indices[k];
    if(y[k]>=0) begin
     x[k+1]<=x[k]+(y[k]>>>k);y[k+1]<=y[k]-(x[k]>>>k);z[k+1]<=z[k]+angle(k);
    end else begin
     x[k+1]<=x[k]-(y[k]>>>k);y[k+1]<=y[k]+(x[k]>>>k);z[k+1]<=z[k]-angle(k);
    end
   end
  end
 end
 assign out_valid=valid_pipe[16] && !reset;
 assign out_good=good_pipe[16];
 assign out_supported=support_pipe[16];
 assign out_phase=24'(z[16]);
 assign out_index=indices[16];assign out_power=power_out;
assign drain_idle=!(|valid_pipe);
endmodule
