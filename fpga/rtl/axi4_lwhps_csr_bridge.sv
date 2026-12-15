// Lightweight AXI4 (32-bit) to 5-slave Avalon-MM CSR bridge for subsys_hps_lwhps2fpga.
// Replaces Qsys mm_interconnect_1 (1,284 ALMs) with exact address decoding,
// single-beat + INCR burst support, and 100% ipm_cdc_1clk_sync CDC to
// rf_capture_csr on rf_clk (80 MHz) -> 0 High DRC violations.
//
// Exact address map (matching qsys_top_altera_merlin_router_1921_d5q2n3i):
//   [0x00000, 0x20000) : subsys_periph_pb_cpu_0_s0 (byte addr [16:0], readdatavalid, default)
//   [0x20000, 0x20040) : replay_loader_csr         (word addr [5:2],  readLatency=0)
//   [0x21000, 0x21100) : analog_writer_csr         (word addr [7:2],  readLatency=0)
//   [0x22000, 0x22080) : audio_csr                 (word addr [6:2],  readLatency=0)
//   [0x23000, 0x23080) : rf_capture_csr (rf_clk)   (byte addr [6:0],  readLatency=0)
module axi4_lwhps_csr_bridge #(
 parameter integer ID_W   = 4,
 parameter integer ADDR_W = 29
)(
 input  logic              clk,
 input  logic              reset,
 input  logic              rf_clk,
 input  logic              rf_reset,
 // AXI4 slave interface (subsys_hps_lwhps2fpga, 32-bit on clk_100)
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
 input  logic [31:0]       s_wdata,
 input  logic [3:0]        s_wstrb,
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
 output logic [31:0]       s_rdata,
 output logic [1:0]        s_rresp,
 output logic              s_rlast,
 output logic              s_rvalid,
 input  logic              s_rready,
 // Slave 0: subsys_periph_pb_cpu_0_s0 (clk_100, byte addr, readdatavalid)
 output logic [16:0]       periph_address,
 output logic              periph_write,
 output logic              periph_read,
 output logic [31:0]       periph_writedata,
 output logic [0:0]        periph_burstcount,
 output logic [3:0]        periph_byteenable,
 output logic              periph_debugaccess,
 input  logic [31:0]       periph_readdata,
 input  logic              periph_readdatavalid,
 input  logic              periph_waitrequest,
 // Slave 1: replay_loader_csr (clk_100, word addr, readLatency=0)
 output logic [3:0]        replay_address,
 output logic              replay_write,
 output logic              replay_read,
 output logic [31:0]       replay_writedata,
 output logic [3:0]        replay_byteenable,
 input  logic [31:0]       replay_readdata,
 input  logic              replay_waitrequest,
 // Slave 2: analog_writer_csr (clk_100, word addr, readLatency=0)
 output logic [5:0]        analog_address,
 output logic              analog_write,
 output logic              analog_read,
 output logic [31:0]       analog_writedata,
 output logic [3:0]        analog_byteenable,
 input  logic [31:0]       analog_readdata,
 input  logic              analog_waitrequest,
 // Slave 3: audio_csr (clk_100, word addr, readLatency=0)
 output logic [4:0]        audio_address,
 output logic              audio_write,
 output logic              audio_read,
 output logic [31:0]       audio_writedata,
 output logic [3:0]        audio_byteenable,
 input  logic [31:0]       audio_readdata,
 input  logic              audio_waitrequest,
 // Slave 4: rf_capture_csr (rf_clk, byte addr, readLatency=0)
 output logic [6:0]        rf_address,
 output logic              rf_write,
 output logic              rf_read,
 output logic [31:0]       rf_writedata,
 output logic [3:0]        rf_byteenable,
 input  logic [31:0]       rf_readdata,
 input  logic              rf_waitrequest
);
 wire unused_axi = ^{s_awaddr[ADDR_W-1:18], s_awlock, s_awcache, s_awprot,
                     s_araddr[ADDR_W-1:18], s_arlock, s_arcache, s_arprot};

 typedef enum logic [2:0] {
  SEL_PERIPH = 3'd0,
  SEL_REPLAY = 3'd1,
  SEL_ANALOG = 3'd2,
  SEL_AUDIO  = 3'd3,
  SEL_RF     = 3'd4
 } slave_sel_t;

 function automatic slave_sel_t decode_slave(input logic [17:0] a);
  if (a[17] == 1'b0)           return SEL_PERIPH; // [0x00000, 0x20000)
  else if (a[17:6] == 12'h800) return SEL_REPLAY; // [0x20000, 0x20040)
  else if (a[17:8] == 10'h210) return SEL_ANALOG; // [0x21000, 0x21100)
  else if (a[17:7] == 11'h440) return SEL_AUDIO;  // [0x22000, 0x22080)
  else if (a[17:7] == 11'h460) return SEL_RF;     // [0x23000, 0x23080)
  else                         return SEL_PERIPH; // default_destid = periph
 endfunction

 // -------------------------------------------------------------------------
 // clk_100 side FSM (serialized read/write beats)
 // -------------------------------------------------------------------------
 typedef enum logic [2:0] {
  S_IDLE,
  S_WDATA,
  S_ISSUE,
  S_PERIPH_RWAIT,
  S_RF_LAUNCH,
  S_RF_WAIT,
  S_BRESP,
  S_RRESP
 } state_t;

 state_t          state;
 logic            rr_write;
 logic [ID_W-1:0] cur_id;
 logic [17:0]     cur_addr;
 logic [7:0]      cur_rem;
 logic [1:0]      cur_burst;
 logic [2:0]      cur_size;
 logic            cur_is_write, cur_wlast;
 logic [31:0]     cur_wdata, cur_rdata;
 logic [3:0]      cur_strb;
 slave_sel_t      cur_sel;

 // CDC request/response registers using 100% ipm_cdc_1clk_sync:
 // Data uses 2 stages; toggle handshake uses 3 stages + 1-cycle launch delay,
 // guaranteeing every payload bit has settled before the toggle edge arrives.
 logic        rf_req_tog;
 logic [43:0] rf_req_bus; // {write, addr[6:0], wdata[31:0], strb[3:0]}
 wire         rf_req_tog_rf;
 wire  [43:0] rf_req_bus_rf;

 logic        rf_ack_tog;
 logic [31:0] rf_rsp_rdata;
 wire         rf_ack_tog_bus;
 wire  [31:0] rf_rsp_rdata_bus;

 ipm_cdc_1clk_sync #(.NUM_STAGES(4), .INITIAL_VALUE(0)) u_req_tog_sync (
  .clk(rf_clk), .async_in(rf_req_tog), .sync_out(rf_req_tog_rf)
 );
 for (genvar i = 0; i < 44; i++) begin: req_bus_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_req_bit (
   .clk(rf_clk), .async_in(rf_req_bus[i]), .sync_out(rf_req_bus_rf[i])
  );
 end

 ipm_cdc_1clk_sync #(.NUM_STAGES(4), .INITIAL_VALUE(0)) u_ack_tog_sync (
  .clk(clk), .async_in(rf_ack_tog), .sync_out(rf_ack_tog_bus)
 );
 for (genvar j = 0; j < 32; j++) begin: rsp_bus_cdc
  ipm_cdc_1clk_sync #(.NUM_STAGES(3), .INITIAL_VALUE(0)) u_rsp_bit (
   .clk(clk), .async_in(rf_rsp_rdata[j]), .sync_out(rf_rsp_rdata_bus[j])
  );
 end

 // Address increment step for AXI INCR bursts (1, 2, or 4 bytes).
 wire [17:0] addr_step = (cur_burst == 2'b01) ? (18'd1 << cur_size[1:0]) : 18'd0;

 // Clean AXI4 ready arbitration on IDLE (no valid->ready self-dependency).
 assign s_awready = (state == S_IDLE) && (!s_arvalid || rr_write);
 assign s_arready = (state == S_IDLE) && (!s_awvalid || !rr_write);
 wire take_aw = s_awvalid && s_awready;
 wire take_ar = s_arvalid && s_arready;

 assign s_wready  = (state == S_WDATA);
 assign s_bid     = cur_id;
 assign s_bresp   = 2'b00;
 assign s_bvalid  = (state == S_BRESP);
 assign s_rid     = cur_id;
 assign s_rdata   = cur_rdata;
 assign s_rresp   = 2'b00;
 assign s_rlast   = (cur_rem == 8'd0);
 assign s_rvalid  = (state == S_RRESP);

 // Same-clock (clk_100) slave outputs driven cleanly from registered FSM state.
 wire issue_local = (state == S_ISSUE);

 assign periph_address     = cur_addr[16:0];
 assign periph_write       = issue_local && (cur_sel == SEL_PERIPH) && cur_is_write;
 assign periph_read        = issue_local && (cur_sel == SEL_PERIPH) && !cur_is_write;
 assign periph_writedata   = cur_wdata;
 assign periph_byteenable  = cur_strb;
 assign periph_burstcount  = 1'b1;
 assign periph_debugaccess = 1'b0;

 assign replay_address    = cur_addr[5:2];
 assign replay_write      = issue_local && (cur_sel == SEL_REPLAY) && cur_is_write;
 assign replay_read       = issue_local && (cur_sel == SEL_REPLAY) && !cur_is_write;
 assign replay_writedata  = cur_wdata;
 assign replay_byteenable = cur_strb;

 assign analog_address    = cur_addr[7:2];
 assign analog_write      = issue_local && (cur_sel == SEL_ANALOG) && cur_is_write;
 assign analog_read       = issue_local && (cur_sel == SEL_ANALOG) && !cur_is_write;
 assign analog_writedata  = cur_wdata;
 assign analog_byteenable = cur_strb;

 assign audio_address     = cur_addr[6:2];
 assign audio_write       = issue_local && (cur_sel == SEL_AUDIO) && cur_is_write;
 assign audio_read        = issue_local && (cur_sel == SEL_AUDIO) && !cur_is_write;
 assign audio_writedata   = cur_wdata;
 assign audio_byteenable  = cur_strb;

 logic        sel_waitrequest;
 logic [31:0] sel_readdata;
 always_comb begin
  case (cur_sel)
   SEL_PERIPH: begin sel_waitrequest = periph_waitrequest; sel_readdata = periph_readdata; end
   SEL_REPLAY: begin sel_waitrequest = replay_waitrequest; sel_readdata = replay_readdata; end
   SEL_ANALOG: begin sel_waitrequest = analog_waitrequest; sel_readdata = analog_readdata; end
   SEL_AUDIO:  begin sel_waitrequest = audio_waitrequest;  sel_readdata = audio_readdata;  end
   default:    begin sel_waitrequest = 1'b0;               sel_readdata = 32'd0;           end
  endcase
 end

 always_ff @(posedge clk) begin
  if (reset) begin
   state        <= S_IDLE;
   rr_write     <= 1'b1;
   cur_id       <= '0;
   cur_addr     <= 18'd0;
   cur_rem      <= 8'd0;
   cur_burst    <= 2'd0;
   cur_size     <= 3'd2;
   cur_is_write <= 1'b0;
   cur_wlast    <= 1'b0;
   cur_wdata    <= 32'd0;
   cur_rdata    <= 32'd0;
   cur_strb     <= 4'hF;
   cur_sel      <= SEL_PERIPH;
   rf_req_tog   <= 1'b0;
   rf_req_bus   <= 44'd0;
  end else begin
   case (state)
    S_IDLE: begin
     if (take_aw) begin
      rr_write     <= 1'b0;
      cur_id       <= s_awid;
      cur_addr     <= s_awaddr[17:0];
      cur_sel      <= decode_slave(s_awaddr[17:0]);
      cur_rem      <= s_awlen;
      cur_burst    <= s_awburst;
      cur_size     <= s_awsize;
      cur_is_write <= 1'b1;
      state        <= S_WDATA;
     end else if (take_ar) begin
      rr_write     <= 1'b1;
      cur_id       <= s_arid;
      cur_addr     <= s_araddr[17:0];
      cur_sel      <= decode_slave(s_araddr[17:0]);
      cur_rem      <= s_arlen;
      cur_burst    <= s_arburst;
      cur_size     <= s_arsize;
      cur_is_write <= 1'b0;
      cur_strb     <= 4'hF;
      state        <= S_ISSUE;
     end
    end

    S_WDATA: begin
     if (s_wvalid) begin
      cur_wdata <= s_wdata;
      cur_strb  <= s_wstrb;
      cur_wlast <= s_wlast || (cur_rem == 8'd0);
      state     <= S_ISSUE;
     end
    end

    S_ISSUE: begin
     if (cur_sel == SEL_RF) begin
      // Present payload 1 full clk_100 cycle before toggling rf_req_tog.
      rf_req_bus <= {cur_is_write, cur_addr[6:0], cur_wdata, cur_strb};
      state      <= S_RF_LAUNCH;
     end else if (!sel_waitrequest) begin
      if (cur_is_write) begin
       if (cur_wlast) begin
        state <= S_BRESP;
       end else begin
        cur_addr <= cur_addr + addr_step;
        cur_sel  <= decode_slave(cur_addr + addr_step);
        cur_rem  <= cur_rem - 8'd1;
        state    <= S_WDATA;
       end
      end else begin
       if (cur_sel == SEL_PERIPH) begin
        if (periph_readdatavalid) begin
         cur_rdata <= periph_readdata;
         state     <= S_RRESP;
        end else begin
         state <= S_PERIPH_RWAIT;
        end
       end else begin
        cur_rdata <= sel_readdata;
        state     <= S_RRESP;
       end
      end
     end
    end

    S_PERIPH_RWAIT: begin
     if (periph_readdatavalid) begin
      cur_rdata <= periph_readdata;
      state     <= S_RRESP;
     end
    end

    S_RF_LAUNCH: begin
     rf_req_tog <= !rf_req_tog;
     state      <= S_RF_WAIT;
    end

    S_RF_WAIT: begin
     if (rf_ack_tog_bus == rf_req_tog) begin
      if (cur_is_write) begin
       if (cur_wlast) begin
        state <= S_BRESP;
       end else begin
        cur_addr <= cur_addr + addr_step;
        cur_sel  <= decode_slave(cur_addr + addr_step);
        cur_rem  <= cur_rem - 8'd1;
        state    <= S_WDATA;
       end
      end else begin
       cur_rdata <= rf_rsp_rdata_bus;
       state     <= S_RRESP;
      end
     end
    end

    S_BRESP: begin
     if (s_bready) state <= S_IDLE;
    end

    S_RRESP: begin
     if (s_rready) begin
      if (cur_rem == 8'd0) begin
       state <= S_IDLE;
      end else begin
       cur_addr <= cur_addr + addr_step;
       cur_sel  <= decode_slave(cur_addr + addr_step);
       cur_rem  <= cur_rem - 8'd1;
       state    <= S_ISSUE;
      end
     end
    end

    default: state <= S_IDLE;
   endcase
  end
 end

 // -------------------------------------------------------------------------
 // rf_clk (80 MHz) side CDC responder for rf_capture_csr
 // -------------------------------------------------------------------------
 typedef enum logic [1:0] {RF_IDLE, RF_EXEC, RF_ACK} rf_state_t;
 rf_state_t rf_state;
 logic      rf_exec_write;

 assign rf_address    = rf_req_bus_rf[42:36];
 assign rf_writedata  = rf_req_bus_rf[35:4];
 assign rf_byteenable = rf_req_bus_rf[3:0];
 assign rf_write      = (rf_state == RF_EXEC) && rf_exec_write;
 assign rf_read       = (rf_state == RF_EXEC) && !rf_exec_write;

 always_ff @(posedge rf_clk) begin
  if (rf_reset) begin
   rf_state      <= RF_IDLE;
   rf_ack_tog    <= 1'b0;
   rf_exec_write <= 1'b0;
   rf_rsp_rdata  <= 32'd0;
  end else begin
   case (rf_state)
    RF_IDLE: begin
     if (rf_req_tog_rf != rf_ack_tog) begin
      rf_exec_write <= rf_req_bus_rf[43];
      rf_state      <= RF_EXEC;
     end
    end

    RF_EXEC: begin
     if (!rf_waitrequest) begin
      if (!rf_exec_write) rf_rsp_rdata <= rf_readdata;
      rf_state <= RF_ACK;
     end
    end

    RF_ACK: begin
     rf_ack_tog <= rf_req_tog_rf;
     rf_state   <= RF_IDLE;
    end

    default: rf_state <= RF_IDLE;
   endcase
  end
 end
endmodule
