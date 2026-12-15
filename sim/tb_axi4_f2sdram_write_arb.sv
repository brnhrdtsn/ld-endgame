`timescale 1ns/1ps
// Self-checking testbench for axi4_f2sdram_write_arb:
// - Single-beat s0 (analog_writer) + multi-beat s1 (rf_capture) concurrent bursts
// - Delayed WVALID after AWVALID (rf_dma_writer pattern) with independent AW/W stalls
// - Out-of-order B responses routed by m_bid[0] with bid==0 presented to both masters
// - Corrupt upper m_bid[4:1] propagation so master fault detectors still trigger
// - Round-robin fairness when both masters contend continuously
// - Clean tie-off of read channels and synchronous reset recovery
module tb_axi4_f2sdram_write_arb;
    logic clk = 1'b0;
    always #5 clk = ~clk;

    logic reset = 1'b1;

    logic [31:0]  s0_awaddr = 32'd0;
    logic [7:0]   s0_awlen = 8'd0;
    logic [2:0]   s0_awsize = 3'd5;
    logic [1:0]   s0_awburst = 2'b01;
    logic [4:0]   s0_awid = 5'd0;
    logic [3:0]   s0_awcache = 4'd0, s0_awqos = 4'd0;
    logic [2:0]   s0_awprot = 3'd2;
    logic         s0_awlock = 1'b0;
    logic [7:0]   s0_awuser = 8'd0, s0_wuser = 8'd0;
    logic         s0_awvalid = 1'b0;
    wire          s0_awready;
    logic [255:0] s0_wdata = 256'd0;
    logic [31:0]  s0_wstrb = 32'hffffffff;
    logic         s0_wlast = 1'b0, s0_wvalid = 1'b0;
    wire          s0_wready;
    wire  [4:0]   s0_bid;
    wire  [1:0]   s0_bresp;
    wire          s0_bvalid;
    logic         s0_bready = 1'b0;
    wire          s0_arready, s0_rlast, s0_rvalid;
    wire  [255:0] s0_rdata;
    wire  [4:0]   s0_rid;
    wire  [1:0]   s0_rresp;

    logic [31:0]  s1_awaddr = 32'd0;
    logic [7:0]   s1_awlen = 8'd0;
    logic [2:0]   s1_awsize = 3'd5;
    logic [1:0]   s1_awburst = 2'b01;
    logic [4:0]   s1_awid = 5'd0;
    logic [3:0]   s1_awcache = 4'd0, s1_awqos = 4'd0;
    logic [2:0]   s1_awprot = 3'd2;
    logic         s1_awlock = 1'b0;
    logic [7:0]   s1_awuser = 8'd0, s1_wuser = 8'd0;
    logic         s1_awvalid = 1'b0;
    wire          s1_awready;
    logic [255:0] s1_wdata = 256'd0;
    logic [31:0]  s1_wstrb = 32'hffffffff;
    logic         s1_wlast = 1'b0, s1_wvalid = 1'b0;
    wire          s1_wready;
    wire  [4:0]   s1_bid;
    wire  [1:0]   s1_bresp;
    wire          s1_bvalid;
    logic         s1_bready = 1'b0;
    wire          s1_arready, s1_rlast, s1_rvalid;
    wire  [255:0] s1_rdata;
    wire  [4:0]   s1_rid;
    wire  [1:0]   s1_rresp;

    wire  [31:0]  m_awaddr;
    wire  [7:0]   m_awlen;
    wire  [2:0]   m_awsize;
    wire  [1:0]   m_awburst;
    wire  [4:0]   m_awid;
    wire  [3:0]   m_awcache, m_awqos, m_awregion;
    wire  [2:0]   m_awprot;
    wire          m_awlock;
    wire  [7:0]   m_awuser, m_wuser;
    wire          m_awvalid;
    logic         m_awready = 1'b0;
    wire  [255:0] m_wdata;
    wire  [31:0]  m_wstrb;
    wire          m_wlast, m_wvalid;
    logic         m_wready = 1'b0;
    logic [4:0]   m_bid = 5'd0;
    logic [1:0]   m_bresp = 2'b00;
    logic         m_bvalid = 1'b0;
    wire          m_bready;
    wire  [31:0]  m_araddr;
    wire  [7:0]   m_arlen;
    wire  [2:0]   m_arsize, m_arprot;
    wire  [1:0]   m_arburst;
    wire  [4:0]   m_arid;
    wire  [3:0]   m_arcache, m_arqos, m_arregion;
    wire          m_arlock, m_arvalid, m_rready;
    wire  [7:0]   m_aruser;

    axi4_f2sdram_write_arb dut (.*);

    int errors = 0;

    // Protocol monitor on manager port
    logic [31:0]  aw_q_addr[$];
    logic [7:0]   aw_q_len[$];
    logic [4:0]   aw_q_id[$];
    logic [255:0] w_q_data[$];
    logic [31:0]  w_q_strb[$];
    logic         w_q_last[$];

    always @(posedge clk) begin
        if (!reset) begin
            if (m_arvalid !== 1'b0 || m_rready !== 1'b0) begin
                $display("FAIL: read channel active on manager");
                errors++;
            end
            if (s0_rvalid !== 1'b0 || s1_rvalid !== 1'b0 || s0_arready !== 1'b0 || s1_arready !== 1'b0) begin
                $display("FAIL: read channel active on subordinate");
                errors++;
            end
            if (m_awvalid && m_awready) begin
                aw_q_addr.push_back(m_awaddr);
                aw_q_len.push_back(m_awlen);
                aw_q_id.push_back(m_awid);
            end
            if (m_wvalid && m_wready) begin
                w_q_data.push_back(m_wdata);
                w_q_strb.push_back(m_wstrb);
                w_q_last.push_back(m_wlast);
            end
        end
    end

    task automatic step_clk(int n = 1);
        repeat (n) @(posedge clk);
    endtask

    initial begin
        reset = 1'b1;
        step_clk(4);
        reset = 1'b0;
        step_clk(2);

        // --- Test 1: Simultaneous s0 (1-beat) & s1 (3-beat, delayed WVALID) + out-of-order B ---
        m_awready = 1'b1;
        m_wready  = 1'b1;

        // Drive both AWVALIDS together; s0 should win first (last_owner reset to 1)
        s0_awaddr  = 32'h8100_0000;
        s0_awlen   = 8'd0;
        s0_awvalid = 1'b1;
        s0_wdata   = 256'hAAAA_0001_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_1111;
        s0_wstrb   = 32'hffff_ffff;
        s0_wlast   = 1'b1;
        s0_wvalid  = 1'b1;

        s1_awaddr  = 32'h8200_1000;
        s1_awlen   = 8'd2; // 3 beats
        s1_awvalid = 1'b1;
        s1_wvalid  = 1'b0; // Delayed WVALID like rf_dma_writer

        // Wait for s0 AW+W acceptance
        begin
            automatic logic s0_aw_seen = 0, s0_w_seen = 0;
            automatic int guard = 0;
            while (!(s0_aw_seen && s0_w_seen) && guard < 20) begin
                @(posedge clk);
                if (s0_awvalid && s0_awready) s0_aw_seen = 1;
                if (s0_wvalid  && s0_wready)  s0_w_seen  = 1;
                #1;
                if (s0_aw_seen) s0_awvalid = 1'b0;
                if (s0_w_seen)  s0_wvalid  = 1'b0;
                guard++;
            end
            if (!(s0_aw_seen && s0_w_seen)) begin
                $display("FAIL: Test 1 s0 burst did not accept");
                errors++;
            end
        end
        // s0 now waits for B (held off to verify s1 proceeds concurrently!)
        s0_bready = 1'b1;

        // s1 AW should now be accepted even though s0 B has NOT arrived yet!
        begin
            automatic logic s1_aw_seen = 0;
            automatic int guard = 0;
            while (!s1_aw_seen && guard < 20) begin
                @(posedge clk);
                if (s1_awvalid && s1_awready) s1_aw_seen = 1;
                #1;
                if (s1_aw_seen) s1_awvalid = 1'b0;
                guard++;
            end
            if (!s1_aw_seen) begin
                $display("FAIL: Test 1 s1 AW stalled waiting on s0 B");
                errors++;
            end
        end

        // Wait 2 cycles before s1 W beat 0 (rf_dma_writer RAM read latency), stall WREADY mid-burst
        step_clk(2);
        for (int b = 0; b < 3; b++) begin
            #1;
            s1_wvalid = 1'b1;
            s1_wdata  = 256'hBBBB_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000_0000 + b;
            s1_wstrb  = (b == 2) ? 32'h0000_ffff : 32'hffff_ffff;
            s1_wlast  = (b == 2);
            m_wready  = (b == 1) ? 1'b0 : 1'b1; // inject 1-cycle stall on beat 1
            if (b == 1) begin
                @(posedge clk);
                if (s1_wready !== 1'b0) begin
                    $display("FAIL: s1_wready asserted during m_wready=0");
                    errors++;
                end
                #1;
                m_wready = 1'b1;
            end
            @(posedge clk);
            if (!s1_wready) begin
                $display("FAIL: Test 1 s1 W beat %0d not accepted", b);
                errors++;
            end
        end
        #1;
        s1_wvalid = 1'b0;
        s1_wlast  = 1'b0;
        s1_bready = 1'b1;

        // Verify captured AW and W streams
        step_clk(1);
        if (aw_q_addr.size() != 2 || aw_q_id[0] != 5'd0 || aw_q_id[1] != 5'd1 ||
            aw_q_addr[0] != 32'h8100_0000 || aw_q_addr[1] != 32'h8200_1000 ||
            aw_q_len[0] != 8'd0 || aw_q_len[1] != 8'd2) begin
            $display("FAIL: Test 1 AW queue mismatch (size=%0d)", aw_q_addr.size());
            errors++;
        end
        if (w_q_data.size() != 4 || w_q_last[0] != 1'b1 || w_q_last[1] != 1'b0 ||
            w_q_last[2] != 1'b0 || w_q_last[3] != 1'b1 || w_q_strb[3] != 32'h0000_ffff) begin
            $display("FAIL: Test 1 W queue mismatch (size=%0d)", w_q_data.size());
            errors++;
        end

        // Return B out-of-order: s1 (bid=1) first, then s0 (bid=0)
        #1;
        m_bvalid = 1'b1;
        m_bid    = 5'd1;
        m_bresp  = 2'b00;
        #1;
        if (!s1_bvalid || s0_bvalid || s1_bid != 5'd0 || !m_bready) begin
            $display("FAIL: Test 1 B routing to s1 wrong (s1_bv=%b s0_bv=%b s1_bid=%0d m_br=%b)",
                     s1_bvalid, s0_bvalid, s1_bid, m_bready);
            errors++;
        end
        @(posedge clk);
        #1;
        s1_bready = 1'b0;
        m_bid     = 5'd0;
        m_bresp   = 2'b00;
        #1;
        if (!s0_bvalid || s1_bvalid || s0_bid != 5'd0 || !m_bready) begin
            $display("FAIL: Test 1 B routing to s0 wrong (s0_bv=%b s1_bv=%b s0_bid=%0d m_br=%b)",
                     s0_bvalid, s1_bvalid, s0_bid, m_bready);
            errors++;
        end
        @(posedge clk);
        #1;
        m_bvalid  = 1'b0;
        s0_bready = 1'b0;

        // --- Test 2: Corrupt upper m_bid[4:1] propagates non-zero bid to master ---
        #1;
        m_bvalid  = 1'b1;
        m_bid     = 5'b00101; // bit 0=1 (s1), upper bits=2'b01 -> s1_bid must be 5'b00100 != 0
        m_bresp   = 2'b10;    // SLVERR
        s1_bready = 1'b1;
        #1;
        if (!s1_bvalid || s1_bid !== 5'b00100 || s1_bresp !== 2'b10) begin
            $display("FAIL: Test 2 corrupt BID/BRESP propagation wrong (bid=%b resp=%b)", s1_bid, s1_bresp);
            errors++;
        end
        @(posedge clk);
        #1;
        m_bvalid  = 1'b0;
        s1_bready = 1'b0;

        // --- Test 3: Round-robin fairness under sustained dual contention (6 bursts) ---
        aw_q_addr.delete(); aw_q_len.delete(); aw_q_id.delete();
        w_q_data.delete(); w_q_strb.delete(); w_q_last.delete();
        m_awready = 1'b1;
        m_wready  = 1'b1;
        for (int k = 0; k < 6; k++) begin
            #1;
            s0_awaddr  = 32'h8300_0000 + k * 32;
            s0_awlen   = 8'd0;
            s0_awvalid = 1'b1;
            s0_wdata   = 256'h1000 + k;
            s0_wstrb   = 32'hffff_ffff;
            s0_wlast   = 1'b1;
            s0_wvalid  = 1'b1;

            s1_awaddr  = 32'h8400_0000 + k * 32;
            s1_awlen   = 8'd0;
            s1_awvalid = 1'b1;
            s1_wdata   = 256'h2000 + k;
            s1_wstrb   = 32'hffff_ffff;
            s1_wlast   = 1'b1;
            s1_wvalid  = 1'b1;

            // Wait for whichever master wins this slot
            begin
                automatic logic done = 0;
                automatic int guard = 0;
                while (!done && guard < 10) begin
                    @(posedge clk);
                    if ((s0_awvalid && s0_awready) || (s1_awvalid && s1_awready)) done = 1;
                    guard++;
                end
                if (!done) begin
                    $display("FAIL: Test 3 burst %0d stalled", k);
                    errors++;
                end
            end
        end
        #1;
        s0_awvalid = 1'b0; s0_wvalid = 1'b0;
        s1_awvalid = 1'b0; s1_wvalid = 1'b0;
        step_clk(2);
        if (aw_q_id.size() != 6) begin
            $display("FAIL: Test 3 expected 6 bursts, got %0d", aw_q_id.size());
            errors++;
        end else begin
            // Previous winner was s1 (from Test 1), so alternation must be 0,1,0,1,0,1
            for (int k = 0; k < 6; k++) begin
                if (aw_q_id[k] !== (k % 2)) begin
                    $display("FAIL: Test 3 fairness order[%0d] expected %0d got %0d", k, k % 2, aw_q_id[k]);
                    errors++;
                end
            end
        end

        // --- Test 4: W accepted BEFORE AW (AWREADY stalled while WREADY=1) ---
        aw_q_addr.delete(); aw_q_len.delete(); aw_q_id.delete();
        w_q_data.delete(); w_q_strb.delete(); w_q_last.delete();
        #1;
        m_awready  = 1'b0;
        m_wready   = 1'b1;
        s0_awaddr  = 32'h8500_0000;
        s0_awlen   = 8'd0;
        s0_awvalid = 1'b1;
        s0_wdata   = 256'hDEAD_BEEF;
        s0_wlast   = 1'b1;
        s0_wvalid  = 1'b1;

        // Cycle 1 grants s0; Cycle 2 W accepts while AW is stalled
        step_clk(2);
        #1;
        s0_wvalid = 1'b0;
        if (w_q_data.size() != 1 || aw_q_addr.size() != 0) begin
            $display("FAIL: Test 4 W-before-AW unexpected counts (w=%0d aw=%0d)", w_q_data.size(), aw_q_addr.size());
            errors++;
        end
        // Now release AWREADY
        m_awready = 1'b1;
        @(posedge clk);
        #1;
        s0_awvalid = 1'b0;
        step_clk(1);
        if (aw_q_addr.size() != 1 || aw_q_addr[0] != 32'h8500_0000) begin
            $display("FAIL: Test 4 AW did not complete after W");
            errors++;
        end

        if (errors == 0) begin
            $display("PASS: axi4_f2sdram_write_arb (simultaneous bursts, delayed W, OOO B, BID fault, fairness, W-before-AW)");
            $finish(0);
        end else begin
            $display("FAIL: axi4_f2sdram_write_arb (%0d errors)", errors);
            $fatal(1);
        end
    end
endmodule
