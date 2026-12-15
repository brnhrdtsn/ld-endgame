// Lossless until overflow; never silently compress the RF timeline.
// Only sample data is stored. The implicit index is valid because a single
// lost sample quarantines the epoch until its coordinated reset.
module rf_adc_fifo #(
 parameter integer DEPTH=256, AW=$clog2(DEPTH),parameter bit WITH_INDEX=1,
 parameter logic [63:0] ORIGIN=64'd39900000
)(
 input wire clk,reset,sample_valid,input wire [9:0] sample_data,
 output wire out_valid,input wire out_ready,
 output wire [9:0] out_data,output logic [63:0] out_index,
 output logic overflow,output logic [AW:0] used,high_water
);
 (* ramstyle="M20K" *) logic [9:0] memory[0:DEPTH-1];
 logic [AW-1:0] rd,wr;
 logic [9:0] ram_head,forward_data;logic forward;
 assign out_valid=!reset&&!overflow&&used!=0;
 assign out_data=forward?forward_data:ram_head;
 wire pop=out_valid&&out_ready;
 wire push=!reset&&!overflow&&sample_valid&&(used<DEPTH||pop);
 wire [AW-1:0] next_rd=rd+AW'(pop);
 always_ff @(posedge clk)begin
  if(push)memory[wr]<=sample_data;
  ram_head<=memory[next_rd];
  forward<=push&&wr==next_rd;
  if(push)forward_data<=sample_data;
 end
 always_ff @(posedge clk)begin
  if(reset)begin rd<=0;wr<=0;used<=0;high_water<=0;overflow<=0;out_index<=ORIGIN;end
  else begin
   if(sample_valid&&!push)overflow<=1;
   if(push)wr<=wr+1'b1;
   if(pop)begin rd<=next_rd;if(WITH_INDEX)begin out_index<=out_index+1'b1;if(&out_index)overflow<=1;end end
   case({push,pop})
    2'b10:begin used<=used+1'b1;if(used+1'b1>high_water)high_water<=used+1'b1;end
    2'b01:used<=used-1'b1;
    default:;
   endcase
  end
 end
 // synthesis translate_off
 initial if(DEPTH<2||(1<<AW)!=DEPTH)$fatal(1,"ADC FIFO must be power of two");
 // synthesis translate_on
endmodule
