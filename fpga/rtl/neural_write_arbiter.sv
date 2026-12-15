module neural_write_arbiter(
 input wire clk,reset,
 input wire [29:0] a_awaddr,
 input wire [7:0] a_awlen,
 input wire [2:0] a_awsize,
 input wire [1:0] a_awburst,
 input wire [6:0] a_awid,
 input wire a_awvalid,
 input wire [255:0] a_wdata,
 input wire [31:0] a_wstrb,
 input wire a_wlast,
 input wire a_wvalid,
 input wire a_bready,
 output wire a_awready,
 output wire a_wready,
 output wire [1:0] a_bresp,
 output wire [6:0] a_bid,
 output wire a_bvalid,
 input wire [29:0] b_awaddr,
 input wire [7:0] b_awlen,
 input wire [2:0] b_awsize,
 input wire [1:0] b_awburst,
 input wire [6:0] b_awid,
 input wire b_awvalid,
 input wire [255:0] b_wdata,
 input wire [31:0] b_wstrb,
 input wire b_wlast,
 input wire b_wvalid,
 input wire b_bready,
 output wire b_awready,
 output wire b_wready,
 output wire [1:0] b_bresp,
 output wire [6:0] b_bid,
 output wire b_bvalid,
 output wire [29:0] awaddr,
 output wire [7:0] awlen,
 output wire [2:0] awsize,
 output wire [1:0] awburst,
 output wire [6:0] awid,
 output wire awvalid,
 output wire [255:0] wdata,
 output wire [31:0] wstrb,
 output wire wlast,
 output wire wvalid,
 output wire bready,
 input wire awready,
 input wire wready,
 input wire [1:0] bresp,
 input wire [6:0] bid,
 input wire bvalid
);
 logic busy,owner,turn;
 assign awaddr=(owner?b_awaddr:a_awaddr);
 assign awlen=(owner?b_awlen:a_awlen);
 assign awsize=(owner?b_awsize:a_awsize);
 assign awburst=(owner?b_awburst:a_awburst);
 assign awid=(owner?b_awid:a_awid);
 assign awvalid=busy&&(owner?b_awvalid:a_awvalid);
 assign wdata=(owner?b_wdata:a_wdata);
 assign wstrb=(owner?b_wstrb:a_wstrb);
 assign wlast=(owner?b_wlast:a_wlast);
 assign wvalid=busy&&(owner?b_wvalid:a_wvalid);
 assign bready=busy&&(owner?b_bready:a_bready);
 assign a_awready=busy&&owner==1'b0&&awready;
 assign a_wready=busy&&owner==1'b0&&wready;
 assign a_bresp=bresp;
 assign a_bid=bid;
 assign a_bvalid=busy&&owner==1'b0&&bvalid;
 assign b_awready=busy&&owner==1'b1&&awready;
 assign b_wready=busy&&owner==1'b1&&wready;
 assign b_bresp=bresp;
 assign b_bid=bid;
 assign b_bvalid=busy&&owner==1'b1&&bvalid;
 always_ff @(posedge clk)begin
  if(reset)begin busy<=0;owner<=0;turn<=0;end
  else if(!busy)begin
   if(a_awvalid||b_awvalid)begin
    owner<=a_awvalid&&b_awvalid?turn:b_awvalid;busy<=1;
   end
  end else if(bvalid&&bready)begin busy<=0;turn<=!owner;end
 end
endmodule
