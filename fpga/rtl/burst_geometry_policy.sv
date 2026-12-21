// Experimental streaming geometry policy. Not production-qualified.
// Chroma state/validity is forwarded unchanged. Only measured state 2 refreshes
// geometry. Hold 12 rejected lines, then retire toward H-sync at <=1024 phase
// units/line. Tracker-qualified measurements apply immediately on recovery.
module burst_geometry_policy (
 input logic clk,reset,in_valid,in_discontinuous,in_reference_reset,
 input logic in_pilot_predicted = 1'b0,
 input logic [63:0] in_line = 64'd0,
 input logic [1:0] in_state,
 input logic signed [15:0] in_correction,
 output logic out_valid,out_reference_reset,
 output wire [63:0] out_line,
 output logic [1:0] out_state,
 output logic signed [15:0] out_correction
);
 assign out_line = 64'd0;
 logic established,recovering;
 logic [3:0] age;
 logic signed [15:0] applied;
 logic signed [16:0] delta;
 logic signed [15:0] target,next_applied;
 always_comb begin
  target=in_state==2 ? in_correction : 16'sd0;
  delta={target[15],target}-{applied[15],applied};
  if(delta>17'sd1024) next_applied=applied+16'sd1024;
  else if(delta< -17'sd1024) next_applied=applied-16'sd1024;
  else next_applied=target;
 end
 always_ff @(posedge clk) begin
  out_valid<=0;
  if(reset) begin
   established<=0;recovering<=0;age<=0;applied<=0;
   out_reference_reset<=0;out_state<=0;out_correction<=0;
  end else if(in_valid) begin
   out_valid<=1;out_reference_reset<=in_reference_reset;
   out_state<=in_state;
   if(in_pilot_predicted) begin
    // Pilot window is already positioned at the predicted burst-locked anchor,
    // so in_correction is a residual: pass through when measured, else 0.
    // Clear stale raw-HSYNC applied offset so any future fallback starts clean.
    established<=0;age<=0;recovering<=0;applied<=16'sd0;
    out_correction<=in_state==2?in_correction:16'sd0;
   end else if(in_discontinuous || in_reference_reset) begin
    age<=0;recovering<=0;established<=in_state==2;
    applied<=in_state==2?in_correction:16'sd0;
    out_correction<=in_state==2?in_correction:16'sd0;
   end else if(in_state==2) begin
    established<=1;age<=0;
    // Tracker state 2 has already passed continuity/acquisition qualification.
    // Apply that accepted measurement without adding a second recovery filter.
    applied<=in_correction;out_correction<=in_correction;recovering<=0;
   end else if(established) begin
    recovering<=1;
    if(age<12) begin age<=age+1'b1;out_correction<=applied;end
    else begin applied<=next_applied;out_correction<=next_applied;end
   end else begin out_correction<=0;end
  end
 end
endmodule
