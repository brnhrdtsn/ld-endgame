module neural_read_arbiter #(parameter bit PREFER_B = 0)(
 input wire clk,reset,
 input wire [29:0] a_araddr,
 input wire [7:0] a_arlen,
 input wire [2:0] a_arsize,
 input wire [1:0] a_arburst,
 input wire [6:0] a_arid,
 input wire a_arvalid,
 input wire a_rready,
 output wire a_arready,
 output wire [255:0] a_rdata,
 output wire [1:0] a_rresp,
 output wire [6:0] a_rid,
 output wire a_rlast,
 output wire a_rvalid,
 input wire [29:0] b_araddr,
 input wire [7:0] b_arlen,
 input wire [2:0] b_arsize,
 input wire [1:0] b_arburst,
 input wire [6:0] b_arid,
 input wire b_arvalid,
 input wire b_rready,
 output wire b_arready,
 output wire [255:0] b_rdata,
 output wire [1:0] b_rresp,
 output wire [6:0] b_rid,
 output wire b_rlast,
 output wire b_rvalid,
 output wire [29:0] araddr,
 output wire [7:0] arlen,
 output wire [2:0] arsize,
 output wire [1:0] arburst,
 output wire [6:0] arid,
 output wire arvalid,
 output wire rready,
 input wire arready,
 input wire [255:0] rdata,
 input wire [1:0] rresp,
 input wire [6:0] rid,
 input wire rlast,
 input wire rvalid
);
 logic busy,owner,turn;
 assign araddr=(owner?b_araddr:a_araddr);
 assign arlen=(owner?b_arlen:a_arlen);
 assign arsize=(owner?b_arsize:a_arsize);
 assign arburst=(owner?b_arburst:a_arburst);
 assign arid=(owner?b_arid:a_arid);
 assign arvalid=busy&&(owner?b_arvalid:a_arvalid);
 assign rready=busy&&(owner?b_rready:a_rready);
 assign a_arready=busy&&owner==1'b0&&arready;
 assign a_rdata=rdata;
 assign a_rresp=rresp;
 assign a_rid=rid;
 assign a_rlast=rlast;
 assign a_rvalid=busy&&owner==1'b0&&rvalid;
 assign b_arready=busy&&owner==1'b1&&arready;
 assign b_rdata=rdata;
 assign b_rresp=rresp;
 assign b_rid=rid;
 assign b_rlast=rlast;
 assign b_rvalid=busy&&owner==1'b1&&rvalid;
 always_ff @(posedge clk)begin
  if(reset)begin busy<=0;owner<=0;turn<=0;end
  else if(!busy)begin
   if(a_arvalid||b_arvalid)begin
    owner<=PREFER_B ? b_arvalid : (a_arvalid&&b_arvalid?turn:b_arvalid);busy<=1;
   end
  end else if(rvalid&&rready&&rlast)begin busy<=0;turn<=!owner;end
 end
endmodule
