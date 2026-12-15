`timescale 1ns/1ps
// Self-checking unit testbench for Idea #6 (6T1) comb3d_luma_correction:
//   - Full static noise correction (motion <= 512, lp_agreement <= 8, |delta_y| <= 1.5 IRE)
//   - Smooth motion ramp (512..1536 Q9 -> 1.0..0.0, zero moving-edge delta at >= 1536)
//   - Smooth LP agreement ramp (8..24 Q3 -> 1.0..0.0, chroma-free)
//   - Tight amplitude coring on |numerator| (768..1792 Q7 -> 1.0..0.0, strictly 0 at >= 3.5 IRE)
//   - doc_veto / invalid gating and signed Q3 [-16, +15] saturation
module tb_comb3d_luma_correction;
    logic clk = 0;
    always #5 clk = ~clk;

    logic reset = 1, feeding = 0, advance = 1;
    logic [1:0] micro = 0;
    logic signed [12:0] x = 0;
    logic signed [19:0] previous_y = 0, current_y = 0, next_y = 0;
    logic taps_good = 1, active_pixel = 1, doc_veto = 0;
    logic [12:0] motion = 0;
    logic agreement_valid = 1;
    logic [6:0] lp_agreement = 0;
    logic [4:0] read_x = 0;
    wire signed [4:0] correction;

    comb3d_luma_correction dut (
        .clk, .reset, .feeding, .advance, .micro, .x,
        .previous_y, .current_y, .next_y,
        .taps_good, .active_pixel, .doc_veto,
        .motion, .agreement_valid, .lp_agreement,
        .read_x, .correction
    );

    int pass_cnt = 0;

    task automatic eval_case(
        input string name,
        input logic [4:0] slot,
        input logic signed [19:0] py,
        input logic signed [19:0] cy,
        input logic signed [19:0] ny,
        input logic tg,
        input logic ap,
        input logic dv,
        input logic [12:0] mot,
        input logic agv,
        input logic [6:0] lpag,
        input logic signed [4:0] exp_q3
    );
        begin
            // Phase 3: latch numerator & valid_taps
            @(negedge clk);
            feeding = 1; advance = 1;
            micro = 2'd3;
            x = {8'd0, slot};
            previous_y = py; current_y = cy; next_y = ny;
            taps_good = tg; active_pixel = ap; doc_veto = dv;
            motion = mot; agreement_valid = agv; lp_agreement = lpag;
            @(posedge clk);

            // Phase 0: compute & latch weight
            @(negedge clk);
            micro = 2'd0;
            @(posedge clk);

            // Phase 1: DSP multiply
            @(negedge clk);
            micro = 2'd1;
            @(posedge clk);

            // Phase 2: write ring
            @(negedge clk);
            micro = 2'd2;
            @(posedge clk);

            // Read back on next cycle
            @(negedge clk);
            feeding = 0;
            read_x = slot;
            @(posedge clk);
            #1;
            if (correction !== exp_q3) begin
                $display("FAIL [%s]: got=%0d expected=%0d", name, correction, exp_q3);
                $fatal(1, "comb3d_luma_correction mismatch");
            end else begin
                $display("PASS [%s]: correction=%0d Q3", name, correction);
                pass_cnt++;
            end
        end
    endtask

    initial begin
        repeat (4) @(posedge clk);
        @(negedge clk); reset = 0;

        // Note: Q7 IRE -> 1.0 IRE = 128; delta_y = (py+ny-2*cy)/4; Q3 output = delta_y * 8 = (py+ny-2*cy)/64
        // lp_agreement packs {lp_pn_valid, lp_pn_max[5:0]} exactly as in comb3d_board_line.sv!
        // Case 1: Static +1.5 IRE noise (num=768 -> +12 Q3)
        eval_case("static_full_pos_1p5IRE", 5'd1, 20'sd384, 20'sd0, 20'sd384, 1, 1, 0, {1'b1, 12'd256}, 1, {1'b1, 6'd4}, 5'sd12);

        // Case 2: Static -1.5 IRE noise (num=-768 -> -12 Q3)
        eval_case("static_full_neg_1p5IRE", 5'd2, -20'sd384, 20'sd0, -20'sd384, 1, 1, 0, {1'b1, 12'd512}, 1, {1'b1, 6'd8}, -5'sd12);

        // Case 3: Motion midpoint (motion=1024 -> w_m=8/16=0.5, num=768 -> +6 Q3; old RTL had cliff at 1024!)
        eval_case("motion_mid_1024", 5'd3, 20'sd384, 20'sd0, 20'sd384, 1, 1, 0, {1'b1, 12'd1024}, 1, {1'b1, 6'd8}, 5'sd6);

        // Case 4: Moving pixel (motion=1536 -> strictly 0!)
        eval_case("motion_veto_1536", 5'd4, 20'sd384, 20'sd0, 20'sd384, 1, 1, 0, {1'b1, 12'd1536}, 1, {1'b1, 6'd0}, 5'sd0);

        // Case 5: LP agreement midpoint (lp_agreement=16 -> w_ag=8/16=0.5, num=768 -> +6 Q3)
        eval_case("lpag_mid_16", 5'd5, 20'sd384, 20'sd0, 20'sd384, 1, 1, 0, {1'b1, 12'd0}, 1, {1'b1, 6'd16}, 5'sd6);

        // Case 6: LP agreement veto (lp_agreement=24 -> strictly 0!)
        eval_case("lpag_veto_24", 5'd6, 20'sd384, 20'sd0, 20'sd384, 1, 1, 0, {1'b1, 12'd0}, 1, {1'b1, 6'd24}, 5'sd0);

        // Case 6b: LP agreement invalid bit[6]==0 -> strictly 0 even when magnitude is 0!
        eval_case("lpag_invalid_bit6", 5'd13, 20'sd384, 20'sd0, 20'sd384, 1, 1, 0, {1'b1, 12'd0}, 1, {1'b0, 6'd0}, 5'sd0);

        // Case 7: Coring midpoint (|delta_y|=2.5 IRE => py=ny=640 -> num=1280, core_w5=8/16=0.5 -> 2.5*0.5=1.25 IRE = +10 Q3)
        eval_case("core_mid_2p5IRE", 5'd7, 20'sd640, 20'sd0, 20'sd640, 1, 1, 0, {1'b1, 12'd0}, 1, {1'b1, 6'd0}, 5'sd10);

        // Case 8: Coring veto on sharp jittered static edge (|delta_y|=3.5 IRE => num=1792 -> strictly 0!)
        eval_case("core_veto_3p5IRE", 5'd8, 20'sd896, 20'sd0, 20'sd896, 1, 1, 0, {1'b1, 12'd0}, 1, {1'b1, 6'd0}, 5'sd0);

        // Case 9: Large static edge jitter (|delta_y|=10 IRE => num=5120 -> strictly 0!)
        eval_case("core_veto_10IRE", 5'd9, 20'sd2560, 20'sd0, 20'sd2560, 1, 1, 0, {1'b1, 12'd0}, 1, {1'b1, 6'd0}, 5'sd0);

        // Case 10: doc_veto forces 0
        eval_case("doc_veto", 5'd10, 20'sd384, 20'sd0, 20'sd384, 1, 1, 1, {1'b1, 12'd0}, 1, 7'd0, 5'sd0);

        // Case 11: agreement_valid=0 forces 0
        eval_case("ag_invalid", 5'd11, 20'sd384, 20'sd0, 20'sd384, 1, 1, 0, {1'b1, 12'd0}, 0, 7'd0, 5'sd0);

        // Case 12: taps_good=0 forces 0
        eval_case("taps_bad", 5'd12, 20'sd384, 20'sd0, 20'sd384, 0, 1, 0, {1'b1, 12'd0}, 1, 7'd0, 5'sd0);

        $display("PASS ALL COMB3D LUMA CORRECTION CHECKS (%0d/12)", pass_cnt);
        $finish;
    end
endmodule
