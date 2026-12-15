module efm_equalizer_240 #(parameter COEFF_FILE="efm_equalizer.hex")(
 input logic fast_clk,clk,reset,in_valid,input logic signed [15:0] in_sample,input logic [63:0] in_index,
 output logic out_valid,overrun,output logic signed [15:0] out_sample,output logic [63:0] out_index,output wire idle);
 logic [2:0] step;logic busy,finish;logic [63:0] job_index;
 // Row r holds the eleven most recent samples whose sequence number is r modulo six.
 // On acceptance the old head row supplies delays 6..60. The other five
 // rows supply delays p, p+6, ... on phase p. No history duplication is needed.
 logic [2:0] head, job_head, read_pointer;
 logic [5:0] initialized;
 logic row_valid;
 logic signed [15:0] input_hold;
 logic [175:0] row_data;
 (* ramstyle="M20K, no_rw_check" *) logic [175:0] history [0:5];
 wire accepting = in_valid && !busy && !finish;
 wire [2:0] read_address = accepting ? head : read_pointer;
 wire [175:0] old_row = row_valid ? row_data : 176'd0;
 assign idle=!reset&&!busy&&!finish&&!in_valid&&!out_valid&&!overrun;

 function automatic logic [2:0] previous_row(input logic [2:0] address);
  return address == 0 ? 3'd5 : address - 3'd1;
 endfunction

 always_ff @(posedge clk) begin
  row_data <= history[read_address];
  if (!reset && busy && step == 0)
   history[job_head] <= {old_row[159:0], input_hold};
 end
 always_ff @(posedge clk) begin
  if (reset) begin
   head <= 0;
   job_head <= 0;
   read_pointer <= 0;
   initialized <= 0;
   row_valid <= 0;
   input_hold <= 0;
  end else begin
   row_valid <= initialized[read_address];
   if (accepting) begin
    job_head <= head;
    head <= head == 5 ? 3'd0 : head + 3'd1;
    read_pointer <= previous_row(head);
    input_hold <= in_sample;
   end else if (busy) begin
    read_pointer <= previous_row(read_pointer);
    if (step == 0) initialized[job_head] <= 1'b1;
   end
  end
 end
 logic signed [17:0] coeff[0:64];
 logic signed [15:0] sample_lane[0:11];
 logic signed [17:0] tap_lane[0:11];
 assign sample_lane[11]=0;
 assign tap_lane[11]=0;
 // On phase zero lane ten handles the direct sample. All other products
 // use their fixed 16-bit slice on every phase, including phase zero.
 for(genvar lane=0;lane<11;lane++)begin: fixed_lane_select
  localparam int FIRST = lane == 10 ? 0 : 6*(lane+1);
  localparam int BASE = 6*lane;
  localparam int LAST = lane == 10 ? 0 : BASE+5;
  assign sample_lane[lane] = (lane == 10 && step == 0) ?
                              input_hold : $signed(old_row[16*lane +: 16]);
  always_comb begin
   case(step)
    0: tap_lane[lane]=coeff[FIRST];
    1: tap_lane[lane]=coeff[BASE+1];
    2: tap_lane[lane]=coeff[BASE+2];
    3: tap_lane[lane]=coeff[BASE+3];
    4: tap_lane[lane]=coeff[BASE+4];
    5: tap_lane[lane]=lane == 10 ? 18'sd0 : coeff[LAST];
    default: tap_lane[lane]=0;
   endcase
  end
 end
 initial $readmemh(COEFF_FILE,coeff);
 // Four independent products per fast slot consume the complete wide RAM row.
 wire [1:0] slot;
 fast_slots schedule(.clk,.fast_clk,.slot);
 logic issue, accumulate;
 always_ff @(posedge fast_clk) begin
    issue <= busy && !reset;
    accumulate <= step!=0 || slot!=0;
 end
 wire [63:0] partial[0:1];
 for(genvar k=0;k<2;k++) begin: macs
    logic signed [17:0] x[0:1], weight[0:1];
    for(genvar j=0;j<2;j++) begin: operands
        localparam int LANE=2*k+j;
        always_ff @(posedge fast_clk) begin
            case(slot)
                0: begin x[j]<=18'(sample_lane[LANE]); weight[j]<=tap_lane[LANE]; end
                1: begin x[j]<=18'(sample_lane[4+LANE]); weight[j]<=tap_lane[4+LANE]; end
                default: begin x[j]<=18'(sample_lane[8+LANE]); weight[j]<=tap_lane[8+LANE]; end
            endcase
        end
    end
    rf_native_mac mac(.clk(fast_clk),.ena({2'b0,issue}),.accumulate,
        .ax(weight[0]),.ay(x[0]),.az(18'd0),.bx(weight[1]),.by(x[1]),.bz(18'd0),.resulta(partial[k]));
 end
 wire signed [39:0] total=40'($signed(partial[0]))+40'($signed(partial[1]));
 wire signed [39:0] rounded=(total+40'sd65536)>>>17;
 always_ff @(posedge clk)begin
  out_valid<=0;
  if(reset)begin
   step<=0;busy<=0;finish<=0;overrun<=0;out_sample<=0;job_index<=0;out_index<=0;
  end else begin
   if(busy)begin
    if(step==5)begin busy<=0;finish<=1;end else step<=step+1'b1;
   end
   if(finish)begin finish<=0;out_valid<=!overrun;out_sample<=16'(rounded);out_index<=job_index;
    if(rounded!=$signed(16'(rounded)))overrun<=1;
   end
   if(in_valid)begin
    if(busy||finish)overrun<=1;
    else begin
     step<=0;busy<=1;job_index<=in_index;
    end
   end
  end
 end
endmodule
