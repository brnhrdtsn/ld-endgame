`timescale 1ns/1ps
// Candidate detector only: a candidate still needs waveform/geometry guards.
// RF input never stalls. A one-entry output queue drops excess candidates.
module fm_repair_detect #(
 // Disable only when the owner checks the same full-width continuity contract
 // and synchronously resets this detector on every break, including index wrap.
 parameter bit CHECK_INDEX=1'b1
)(
 input wire clk,reset,in_valid,in_good,in_supported,
 input wire[36:0] in_power,input wire[63:0] in_index,
 output logic out_valid,input wire out_ready,
 output logic[63:0] out_first,output logic[6:0] out_length,
 output logic rejected,dropped,discontinuity
);
 logic[36:0] baseline;
 logic[44:0] bootstrap;
 logic[8:0] warm;
 logic have_index,previous_bad,active,seed,pending_seed;
 logic[63:0] previous_index,first_index;
 logic[6:0] age,last_age;
 logic[4:0] quiet;
 wire index_break=CHECK_INDEX&&have_index&&(previous_index==64'hffffffffffffffff||in_index!=previous_index+64'd1);
 wire low_power=baseline!=0&&{in_power,1'b0}<{1'b0,baseline};
 wire[37:0] clipped={1'b0,in_power}>{baseline,1'b0}?{baseline,1'b0}:{1'b0,in_power};
 wire signed[38:0] delta=$signed({1'b0,clipped})-$signed({2'b0,baseline});
 wire signed[38:0] updated=$signed({2'b0,baseline})+(delta>>>10);
 wire[44:0] next_sum=bootstrap+{8'd0,in_power};
 wire[6:0] next_age=age==127?7'd127:age+1'b1;
 always_ff @(posedge clk)begin
  if(reset)begin
   baseline<=0;bootstrap<=0;warm<=0;have_index<=0;previous_bad<=0;
   active<=0;seed<=0;pending_seed<=0;previous_index<=0;first_index<=0;
   age<=0;last_age<=0;quiet<=0;out_valid<=0;out_first<=0;out_length<=0;
   rejected<=0;dropped<=0;discontinuity<=0;
  end else begin
   rejected<=0;dropped<=0;discontinuity<=0;
   if(out_valid&&out_ready)out_valid<=0;
   if(in_valid)begin
    previous_index<=in_index;have_index<=1;previous_bad<=!in_good;
    if(index_break||!in_supported)begin
     baseline<=0;bootstrap<=in_supported?{8'd0,in_power}:45'd0;
     warm<=in_supported?9'd1:9'd0;active<=0;seed<=0;pending_seed<=0;
     age<=0;last_age<=0;quiet<=0;out_valid<=0;
     discontinuity<=index_break;
     if(!in_supported)previous_bad<=0;
    end else if(warm<256)begin
     bootstrap<=next_sum;warm<=warm+1'b1;
     if(warm==255)baseline<=next_sum[44:8];
    end else if(active&&age==127)begin
     // A sustained level change must not freeze the estimator indefinitely.
     baseline<=0;bootstrap<={8'd0,in_power};warm<=1;
     active<=0;pending_seed<=0;seed<=0;age<=0;last_age<=0;quiet<=0;
     rejected<=seed;
    end else if(low_power)begin
     if(!active)begin
      active<=1;first_index<=in_index;age<=0;last_age<=0;
      seed<=!in_good||previous_bad;pending_seed<=0;quiet<=0;
     end else begin
      age<=next_age;last_age<=next_age;quiet<=0;
      seed<=seed||pending_seed||!in_good;pending_seed<=0;
     end
    end else if(active)begin
     age<=next_age;
     if(!in_good)begin
      if(quiet==0)seed<=1;
      else pending_seed<=1;
     end
     if(quiet==24)begin
      active<=0;quiet<=0;
      if(seed)begin
       if(last_age>87||first_index<4)rejected<=1;
       else if(!out_valid||out_ready)begin
        out_first<=first_index-64'd4;out_length<=last_age+7'd9;out_valid<=1;
       end else dropped<=1;
      end
     end else quiet<=quiet+1'b1;
    end else baseline<=baseline==0?in_power:updated[36:0];
   end
  end
 end
endmodule
