// Lightweight 2:1 256-bit write-only AXI4 arbiter for sharing HPS F2SDRAM
// between analog_writer (s0 -> m_awid = 5'd0) and rf_capture (s1 -> m_awid = 5'd1).
// Eliminates the redundant 256-bit ACE5-Lite fpga2hps bridge (~728 ALMs, 330 MLABs).
//
// Properties:
// - Registered per-burst grant (round-robin via last_owner) locks AW + W through WLAST
//   so AXI4 write beats are never interleaved and AW/W valid stability is preserved.
// - B channel demuxes by m_bid[0] (allowing both masters to have 1 burst in flight
//   simultaneously during B response wait) while preserving upper m_bid[4:1] bits
//   so each master's bid == 0 fault detector still catches unexpected IDs.
// - Read channels are tied idle (neither analog_writer nor rf_capture issues reads).
module axi4_f2sdram_write_arb (
    input  logic         clk,
    input  logic         reset,

    // Subordinate 0: analog_writer (tagged m_awid = 5'd0)
    input  logic [31:0]  s0_awaddr,
    input  logic [7:0]   s0_awlen,
    input  logic [2:0]   s0_awsize,
    input  logic [1:0]   s0_awburst,
    input  logic [4:0]   s0_awid,
    input  logic [3:0]   s0_awcache,
    input  logic [3:0]   s0_awqos,
    input  logic [2:0]   s0_awprot,
    input  logic         s0_awlock,
    input  logic [7:0]   s0_awuser,
    input  logic         s0_awvalid,
    output logic         s0_awready,
    input  logic [255:0] s0_wdata,
    input  logic [31:0]  s0_wstrb,
    input  logic [7:0]   s0_wuser,
    input  logic         s0_wlast,
    input  logic         s0_wvalid,
    output logic         s0_wready,
    output logic [4:0]   s0_bid,
    output logic [1:0]   s0_bresp,
    output logic         s0_bvalid,
    input  logic         s0_bready,
    output logic         s0_arready,
    output logic [255:0] s0_rdata,
    output logic [4:0]   s0_rid,
    output logic [1:0]   s0_rresp,
    output logic         s0_rlast,
    output logic         s0_rvalid,

    // Subordinate 1: rf_capture (tagged m_awid = 5'd1)
    input  logic [31:0]  s1_awaddr,
    input  logic [7:0]   s1_awlen,
    input  logic [2:0]   s1_awsize,
    input  logic [1:0]   s1_awburst,
    input  logic [4:0]   s1_awid,
    input  logic [3:0]   s1_awcache,
    input  logic [3:0]   s1_awqos,
    input  logic [2:0]   s1_awprot,
    input  logic         s1_awlock,
    input  logic [7:0]   s1_awuser,
    input  logic         s1_awvalid,
    output logic         s1_awready,
    input  logic [255:0] s1_wdata,
    input  logic [31:0]  s1_wstrb,
    input  logic [7:0]   s1_wuser,
    input  logic         s1_wlast,
    input  logic         s1_wvalid,
    output logic         s1_wready,
    output logic [4:0]   s1_bid,
    output logic [1:0]   s1_bresp,
    output logic         s1_bvalid,
    input  logic         s1_bready,
    output logic         s1_arready,
    output logic [255:0] s1_rdata,
    output logic [4:0]   s1_rid,
    output logic [1:0]   s1_rresp,
    output logic         s1_rlast,
    output logic         s1_rvalid,

    // Manager: HPS f2sdram_adapter_axi4_sub (256-bit AXI4)
    output logic [31:0]  m_awaddr,
    output logic [7:0]   m_awlen,
    output logic [2:0]   m_awsize,
    output logic [1:0]   m_awburst,
    output logic [4:0]   m_awid,
    output logic [3:0]   m_awcache,
    output logic [3:0]   m_awqos,
    output logic [2:0]   m_awprot,
    output logic         m_awlock,
    output logic [7:0]   m_awuser,
    output logic [3:0]   m_awregion,
    output logic         m_awvalid,
    input  logic         m_awready,
    output logic [255:0] m_wdata,
    output logic [31:0]  m_wstrb,
    output logic [7:0]   m_wuser,
    output logic         m_wlast,
    output logic         m_wvalid,
    input  logic         m_wready,
    input  logic [4:0]   m_bid,
    input  logic [1:0]   m_bresp,
    input  logic         m_bvalid,
    output logic         m_bready,
    output logic [31:0]  m_araddr,
    output logic [7:0]   m_arlen,
    output logic [2:0]   m_arsize,
    output logic [1:0]   m_arburst,
    output logic [4:0]   m_arid,
    output logic [3:0]   m_arcache,
    output logic [3:0]   m_arqos,
    output logic [2:0]   m_arprot,
    output logic         m_arlock,
    output logic [7:0]   m_aruser,
    output logic [3:0]   m_arregion,
    output logic         m_arvalid,
    output logic         m_rready
);
    logic active;
    logic owner;       // 1'b0 = s0 (analog_writer), 1'b1 = s1 (rf_capture)
    logic last_owner;
    logic aw_done;
    logic w_done;

    // Tie off unused read channels cleanly.
    assign s0_arready = 1'b0;
    assign s0_rdata   = 256'd0;
    assign s0_rid     = 5'd0;
    assign s0_rresp   = 2'b00;
    assign s0_rlast   = 1'b0;
    assign s0_rvalid  = 1'b0;

    assign s1_arready = 1'b0;
    assign s1_rdata   = 256'd0;
    assign s1_rid     = 5'd0;
    assign s1_rresp   = 2'b00;
    assign s1_rlast   = 1'b0;
    assign s1_rvalid  = 1'b0;

    assign m_araddr   = 32'd0;
    assign m_arlen    = 8'd0;
    assign m_arsize   = 3'd5;
    assign m_arburst  = 2'b01;
    assign m_arid     = 5'd0;
    assign m_arcache  = 4'd0;
    assign m_arqos    = 4'd0;
    assign m_arprot   = 3'd2;
    assign m_arlock   = 1'b0;
    assign m_aruser   = 8'd0;
    assign m_arregion = 4'd0;
    assign m_arvalid  = 1'b0;
    assign m_rready   = 1'b0;

    // Unused subordinate ID inputs (both masters drive awid=0; we encode owner in bit 0).
    wire _unused_ok = &{1'b0, s0_awid, s1_awid};

    // AW channel mux (gated by registered burst grant).
    assign m_awaddr   = owner ? s1_awaddr  : s0_awaddr;
    assign m_awlen    = owner ? s1_awlen   : s0_awlen;
    assign m_awsize   = owner ? s1_awsize  : s0_awsize;
    assign m_awburst  = owner ? s1_awburst : s0_awburst;
    assign m_awid     = {4'd0, owner};
    assign m_awcache  = owner ? s1_awcache : s0_awcache;
    assign m_awqos    = owner ? s1_awqos   : s0_awqos;
    assign m_awprot   = owner ? s1_awprot  : s0_awprot;
    assign m_awlock   = owner ? s1_awlock  : s0_awlock;
    assign m_awuser   = owner ? s1_awuser  : s0_awuser;
    assign m_awregion = 4'd0;

    assign m_awvalid  = active && !aw_done && (owner ? s1_awvalid : s0_awvalid);
    assign s0_awready = active && !aw_done && !owner && m_awready;
    assign s1_awready = active && !aw_done &&  owner && m_awready;

    // W channel mux (locked to granted burst through WLAST).
    assign m_wdata    = owner ? s1_wdata : s0_wdata;
    assign m_wstrb    = owner ? s1_wstrb : s0_wstrb;
    assign m_wuser    = owner ? s1_wuser : s0_wuser;
    assign m_wlast    = owner ? s1_wlast : s0_wlast;

    assign m_wvalid   = active && !w_done && (owner ? s1_wvalid : s0_wvalid);
    assign s0_wready  = active && !w_done && !owner && m_wready;
    assign s1_wready  = active && !w_done &&  owner && m_wready;

    // B channel demux by m_bid[0]; preserve m_bid[4:1] for fault detection.
    assign s0_bid     = {m_bid[4:1], 1'b0};
    assign s1_bid     = {m_bid[4:1], 1'b0};
    assign s0_bresp   = m_bresp;
    assign s1_bresp   = m_bresp;
    assign s0_bvalid  = m_bvalid && (m_bid[0] == 1'b0);
    assign s1_bvalid  = m_bvalid && (m_bid[0] == 1'b1);
    assign m_bready   = m_bid[0] ? s1_bready : s0_bready;

    wire aw_fire     = m_awvalid && m_awready;
    wire w_last_fire = m_wvalid  && m_wready && m_wlast;

    logic next_owner;
    always_comb begin
        if (s0_awvalid && s1_awvalid)
            next_owner = ~last_owner;
        else if (s1_awvalid)
            next_owner = 1'b1;
        else
            next_owner = 1'b0;
    end

    always_ff @(posedge clk) begin
        if (reset) begin
            active     <= 1'b0;
            owner      <= 1'b0;
            last_owner <= 1'b1; // Prefer s0 first on tie after reset
            aw_done    <= 1'b0;
            w_done     <= 1'b0;
        end else if (!active) begin
            if (s0_awvalid || s1_awvalid) begin
                active     <= 1'b1;
                owner      <= next_owner;
                last_owner <= next_owner;
                aw_done    <= 1'b0;
                w_done     <= 1'b0;
            end
        end else begin
            if ((aw_done || aw_fire) && (w_done || w_last_fire)) begin
                active  <= 1'b0;
                aw_done <= 1'b0;
                w_done  <= 1'b0;
            end else begin
                if (aw_fire)     aw_done <= 1'b1;
                if (w_last_fire) w_done  <= 1'b1;
            end
        end
    end
endmodule
