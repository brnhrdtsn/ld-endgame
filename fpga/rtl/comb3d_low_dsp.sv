// Exact symmetric FIR. Native pre-adders and chain adders avoid fabric sums.
module comb3d_low_dsp(input wire signed [18:0] sample[0:6],output wire signed [23:0] sum);
 wire [63:0] chain[0:4],result[0:3];assign chain[0]=0;
 for(genvar p=0;p<4;p++)begin: terms
  wire signed [25:0] a,b;
  if(p==0)begin assign a=26'(sample[3]);assign b=0;end
  else begin assign a=26'(sample[p-1]);assign b=26'(sample[7-p]);end
  comb3d_native_chain #(.USE_CHAIN(p==0?"false":"true")) mac(.ax(p==0?27'd4:27'(p)),
   .ay(a),.az(b),.chainin(chain[p]),.chainout(chain[p+1]),.resulta(result[p]));
 end
 assign sum=result[3][23:0];
endmodule
