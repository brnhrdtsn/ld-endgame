// Bounded pre-lowpass FM interpolation. One accepted sample per clock maximum.
// All state freezes with en; no fabricated tail. Latency: 192 accepted inputs
// plus two clocks. Reset/index discontinuity flushes pending data explicitly.
module ntsc_fm_repair #(parameter bit PASS_THROUGH=0) (
 input logic clk,reset,en,in_valid,in_good,in_supported,
 input logic signed [23:0] in_sample,
 input logic [63:0] in_index,
 output logic out_valid,out_good,out_original_good,out_repaired,
 output logic signed [23:0] out_sample,
 output logic [63:0] out_index,
 output logic fault,discontinuity,
 output logic [31:0] repaired_intervals,rejected_intervals
, output wire drain_idle
);

 logic [89:0] memory_data[0:511];
 logic memory_good[0:511];
 logic signed [23:0] history[0:31];
 logic [31:0] support_history;
 logic [63:0] bad_history;
 logic [8:0] write_pointer;
 logic [7:0] warm;
 logic have_input;
 logic [63:0] previous_index;
 wire index_break=in_valid && have_input &&
    (previous_index==64'hffffffffffffffff || in_index!=previous_index+64'd1);
 wire flush=reset || (en && index_break);
 wire classified_good=!(|bad_history) && in_good;
 wire [8:0] class_pointer=write_pointer-9'd32;
 wire [8:0] read_pointer=write_pointer-9'd192;
 logic have_anchor,gap_supported;
 logic signed [23:0] anchor;
 logic [6:0] gap_length;
 logic [8:0] gap_pointer;
 logic read_valid;
 logic [89:0] read_data;
 logic read_good;
 logic [8:0] read_address;

 // Single divider per completed repair; no general multiplier/divider in
 // the pixel datapath. Minimum expanded gap is 65 samples, division is 25 clocks.
 logic dividing,negative;
 logic [4:0] bits_left;
 logic [24:0] dividend,quotient;
 logic [7:0] remainder_value;
 logic [6:0] divisor,pending_length;
 logic [8:0] pending_pointer;
 logic signed [23:0] pending_left;
 wire signed [24:0] difference=25'($signed(history[31]))-25'($signed(anchor));
 wire [8:0] trial={remainder_value,dividend[24]};
 wire subtract=trial>={2'b0,divisor};
 wire [7:0] next_rem=8'(subtract?trial-divisor:trial);
 wire [24:0] next_quot={quotient[23:0],subtract};
 wire finish=dividing && bits_left==1;

 typedef struct packed {
  logic [8:0] first;
  logic [6:0] length,denominator,remainder_step;
  logic signed [24:0] step;
  logic signed [23:0] left_value;
 } descriptor_t;
 descriptor_t descriptors[0:3];
 logic [1:0] wp,rp;
 logic [2:0] count;
 wire push=finish && count<4;
 descriptor_t front;
 assign front=descriptors[rp];
 logic active;
 logic [6:0] remaining,denominator,remainder_step;
 logic [7:0] error_value;
 logic signed [24:0] step;
 logic signed [23:0] interpolated;
 wire start_repair=read_valid && !active && count!=0 && read_address==front.first;
 wire pop=start_repair;
 wire [8:0] error_sum=start_repair ? {2'b0,(front.denominator>>1)}+{2'b0,front.remainder_step} : {1'b0,error_value}+{2'b0,remainder_step};
 wire [6:0] current_den=start_repair?front.denominator:denominator;
 wire carry=error_sum>={2'b0,current_den};
 wire signed [25:0] next_value=start_repair ?
    26'($signed(front.left_value))+26'($signed(front.step))+26'(carry) :
    26'($signed(interpolated))+26'($signed(step))+26'(carry);

 always_ff @(posedge clk) begin
  if(flush) begin
   out_valid<=0;read_valid<=0;warm<=0;write_pointer<=0;
   have_input<=0;previous_index<=0;bad_history<='1;support_history<=0;
   have_anchor<=0;gap_length<=0;gap_supported<=0;anchor<=0;gap_pointer<=0;
   dividing<=0;bits_left<=0;dividend<=0;quotient<=0;remainder_value<=0;
   divisor<=1;negative<=0;pending_length<=0;pending_pointer<=0;pending_left<=0;
   wp<=0;rp<=0;count<=0;active<=0;remaining<=0;
   denominator<=1;remainder_step<=0;error_value<=0;step<=0;interpolated<=0;
   out_good<=0;out_original_good<=0;out_repaired<=0;
   out_sample<=0;out_index<=0;
   if(reset) begin fault<=0;discontinuity<=0;repaired_intervals<=0;rejected_intervals<=0;end
   else discontinuity<=1;
  end else if(en) begin
   out_valid<=read_valid;read_valid<=0;
   if(read_valid) begin
    out_index<=read_data[63:0];out_original_good<=read_data[88];
    out_repaired<=active || start_repair;
    out_good<=read_good || active || start_repair;
    out_sample<=read_good ? $signed(read_data[87:64]) : 24'sd0;
    if(active || start_repair) begin
     out_sample<=24'(next_value);interpolated<=24'(next_value);
     error_value<=8'(carry?error_sum-current_den:error_sum);
     if(start_repair) begin
      denominator<=front.denominator;remainder_step<=front.remainder_step;step<=front.step;
      remaining<=front.length-1'b1;active<=front.length>1;rp<=rp+1'b1;
     end else begin remaining<=remaining-1'b1;active<=remaining>1;end
     if(repaired_intervals!=32'hffffffff) repaired_intervals<=repaired_intervals+1'b1;
    end else if(!read_good && rejected_intervals!=32'hffffffff) rejected_intervals<=rejected_intervals+1'b1;
    if(PASS_THROUGH)begin out_sample<=$signed(read_data[87:64]);out_good<=read_data[89];out_repaired<=0;end
   end
   case({push,pop})
    2'b10:count<=count+1'b1;
    2'b01:count<=count-1'b1;
    default:;
   endcase
   if(dividing) begin
    dividend<=dividend<<1;quotient<=next_quot;remainder_value<=next_rem;
    bits_left<=bits_left-1'b1;
    if(finish) begin
     dividing<=0;
     if(count==4) fault<=1;
     else begin
      descriptors[wp].first<=pending_pointer;descriptors[wp].length<=pending_length;
      descriptors[wp].denominator<=divisor;descriptors[wp].left_value<=pending_left;
      descriptors[wp].step<=negative ? -$signed(next_quot)-25'(next_rem!=0) : $signed(next_quot);
      descriptors[wp].remainder_step<=negative && next_rem!=0 ? divisor-7'(next_rem) : 7'(next_rem);
      wp<=wp+1'b1;
     end
    end
   end
   if(in_valid) begin
    have_input<=1;previous_index<=in_index;
    memory_data[write_pointer]<={in_supported,in_good,in_sample,in_index};
    write_pointer<=write_pointer+1'b1;
    if(warm<192) warm<=warm+1'b1;
    if(warm>=192) begin
     read_data<=memory_data[read_pointer];read_good<=memory_good[read_pointer];
     read_address<=read_pointer;read_valid<=1;
    end
    history[0]<=in_sample;
    for(int k=1;k<32;k++) history[k]<=history[k-1];
    bad_history<={bad_history[62:0],!in_good};
    support_history<={support_history[30:0],in_supported};
    if(warm>=32) begin
     memory_good[class_pointer]<=classified_good;
     if(!classified_good) begin
      if(gap_length==0) begin gap_pointer<=class_pointer;gap_supported<=support_history[31];end
      else gap_supported<=gap_supported && support_history[31];
      if(gap_length<97) gap_length<=gap_length+1'b1;
     end else begin
      if(gap_length!=0 && gap_length<=96 && have_anchor && gap_supported) begin
       if(dividing) fault<=1;
       else begin
        dividing<=1;bits_left<=25;dividend<=difference<0 ? -difference:difference;
        negative<=difference<0;quotient<=0;remainder_value<=0;
        divisor<=gap_length+1'b1;pending_length<=gap_length;
        pending_pointer<=gap_pointer;pending_left<=anchor;
       end
      end
      gap_length<=0;anchor<=history[31];have_anchor<=1;
     end
    end
   end
  end
 end
assign drain_idle=!read_valid&&!out_valid;
endmodule
