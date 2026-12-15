// Lightweight AXI4 (128-bit) to write-only Avalon-MM bridge for replay_loader_payload.
// Replaces Qsys mm_interconnect_0 (511 ALMs) on clk_100 with zero combinational
// AXI-to-Avalon loops and full single-beat + INCR burst support.
module axi4_replay_payload_bridge #(
 parameter integer ID_W   = 4,
 parameter integer ADDR_W = 38
)(
 input  logic              clk,
 input  logic              reset,
 // AXI4 slave interface (subsys_hps_hps2fpga)
 input  logic [ID_W-1:0]   s_awid,
 input  logic [ADDR_W-1:0] s_awaddr,
 input  logic [7:0]        s_awlen,
 input  logic [2:0]        s_awsize,
 input  logic [1:0]        s_awburst,
 input  logic              s_awlock,
 input  logic [3:0]        s_awcache,
 input  logic [2:0]        s_awprot,
 input  logic              s_awvalid,
 output logic              s_awready,
 input  logic [127:0]      s_wdata,
 input  logic [15:0]       s_wstrb,
 input  logic              s_wlast,
 input  logic              s_wvalid,
 output logic              s_wready,
 output logic [ID_W-1:0]   s_bid,
 output logic [1:0]        s_bresp,
 output logic              s_bvalid,
 input  logic              s_bready,
 input  logic [ID_W-1:0]   s_arid,
 input  logic [ADDR_W-1:0] s_araddr,
 input  logic [7:0]        s_arlen,
 input  logic [2:0]        s_arsize,
 input  logic [1:0]        s_arburst,
 input  logic              s_arlock,
 input  logic [3:0]        s_arcache,
 input  logic [2:0]        s_arprot,
 input  logic              s_arvalid,
 output logic              s_arready,
 output logic [ID_W-1:0]   s_rid,
 output logic [127:0]      s_rdata,
 output logic [1:0]        s_rresp,
 output logic              s_rlast,
 output logic              s_rvalid,
 input  logic              s_rready,
 // Avalon-MM write-only master (replay_loader_payload, 128-bit word-addressed)
 output logic [7:0]        avm_address,
 output logic              avm_write,
 output logic [127:0]      avm_writedata,
 output logic [15:0]       avm_byteenable,
 input  logic              avm_waitrequest
);
 // Unused AXI sideband attributes (tie off lint warnings cleanly).
 wire unused_axi = ^{s_awaddr[ADDR_W-1:12], s_awaddr[3:0], s_awsize, s_awlock, s_awcache, s_awprot,
                     s_araddr, s_arsize, s_arburst, s_arlock, s_arcache, s_arprot};

 // -------------------------------------------------------------------------
 // Write channel: AW -> buffered 1-beat Avalon-MM issue -> B response
 // Registered output stage eliminates combinational wvalid -> waitrequest -> wready loops.
 // -------------------------------------------------------------------------
 typedef enum logic [1:0] {W_IDLE, W_DATA, W_RESP} w_state_t;
 w_state_t       w_state;
 logic [ID_W-1:0] w_id;
 logic [7:0]      w_addr, w_rem;
 logic [1:0]      w_burst;
 logic            w_buf_valid, w_buf_last;
 logic [127:0]    w_buf_data;
 logic [15:0]     w_buf_strb;

 assign s_awready      = (w_state == W_IDLE);
 assign s_wready       = (w_state == W_DATA) && !w_buf_valid;
 assign s_bid          = w_id;
 assign s_bresp        = 2'b00; // OKAY
 assign s_bvalid       = (w_state == W_RESP);

 assign avm_address    = w_addr;
 assign avm_write      = w_buf_valid;
 assign avm_writedata  = w_buf_data;
 assign avm_byteenable = w_buf_strb;

 always_ff @(posedge clk) begin
  if (reset) begin
   w_state     <= W_IDLE;
   w_id        <= '0;
   w_addr      <= 8'd0;
   w_rem       <= 8'd0;
   w_burst     <= 2'd0;
   w_buf_valid <= 1'b0;
   w_buf_last  <= 1'b0;
   w_buf_data  <= 128'd0;
   w_buf_strb  <= 16'd0;
  end else begin
   case (w_state)
    W_IDLE: begin
     if (s_awvalid) begin
      w_id    <= s_awid;
      w_addr  <= s_awaddr[11:4];
      w_rem   <= s_awlen;
      w_burst <= s_awburst;
      w_state <= W_DATA;
     end
    end

    W_DATA: begin
     if (w_buf_valid) begin
      if (!avm_waitrequest) begin
       w_buf_valid <= 1'b0;
       if (w_buf_last) begin
        w_state <= W_RESP;
       end else begin
        if (w_burst == 2'b01) w_addr <= w_addr + 8'd1; // INCR
        w_rem <= w_rem - 8'd1;
       end
      end
     end else if (s_wvalid) begin
      w_buf_valid <= 1'b1;
      w_buf_data  <= s_wdata;
      w_buf_strb  <= s_wstrb;
      w_buf_last  <= s_wlast || (w_rem == 8'd0);
     end
    end

    W_RESP: begin
     if (s_bready) w_state <= W_IDLE;
    end

    default: w_state <= W_IDLE;
   endcase
  end
 end

 // -------------------------------------------------------------------------
 // Read channel: slave is write-only; respond cleanly with zero OKAY beats so
 // any speculative or diagnostic HPS read on hps2fpga never stalls the bus.
 // -------------------------------------------------------------------------
 logic            r_active;
 logic [ID_W-1:0] r_id;
 logic [7:0]      r_rem;

 assign s_arready = !r_active;
 assign s_rid     = r_id;
 assign s_rdata   = 128'd0;
 assign s_rresp   = 2'b00;
 assign s_rlast   = (r_rem == 8'd0);
 assign s_rvalid  = r_active;

 always_ff @(posedge clk) begin
  if (reset) begin
   r_active <= 1'b0;
   r_id     <= '0;
   r_rem    <= 8'd0;
  end else if (!r_active) begin
   if (s_arvalid) begin
    r_active <= 1'b1;
    r_id     <= s_arid;
    r_rem    <= s_arlen;
   end
  end else if (s_rready) begin
   if (r_rem == 8'd0) r_active <= 1'b0;
   else               r_rem    <= r_rem - 8'd1;
  end
 end
endmodule
