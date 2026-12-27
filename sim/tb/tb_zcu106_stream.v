// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// tb_zcu106_stream.v - Two sfp_stream_node instances back to back over GMII
//
// As in zcu106_stream_top: both MACs on one 312.5 MHz clock (userclk2), the
// user sides on 125 MHz. Node 1's GMII TX feeds node 2's RX and back, through
// one register each way. The rate window is 2^16 user clocks (524 us).
//   1. 1514-byte frames both ways: every frame good, none lost, and each
//      checker's window shows the 2.5G line rate for 1514-byte frames
//      (1514 / 1538 of 312.5 MB/s), within 2%.
//   2. 60-byte frames both ways: same, 60 / 84 of 312.5 MB/s.
//   3. One byte flipped on the wire to node 2: that frame is lost (FCS) or
//      bad, nothing else is.
//   4. After stop, each node received exactly what the other sent.
//   5. Node 1's last frame replayed on the wire to node 2: one duplicate in
//      rx_seqerr, nothing lost or bad, and the stream after it still counts
//      no loss.
//   Throughout: a third, receive-only node with PEER_ID 3 watches node 2's
//   RX wire and takes every frame as bad (wrong source node).
// Verilog 2001
// =============================================================================
`timescale 1ns / 1ps

module tb_zcu106_stream;

    reg mclk = 1'b0, uclk = 1'b0;
    always #1.6 mclk = ~mclk;
    always #4   uclk = ~uclk;
    reg rst_n = 1'b0;

    reg        run1 = 1'b0, run2 = 1'b0, clear = 1'b0;
    reg [10:0] len = 11'd1514;
    reg        flip = 1'b0;

    wire [7:0] t1, t2;
    wire       e1, e2, er1, er2;
    reg  [7:0] r1 = 0, r2 = 0;
    reg        dv1 = 0, dv2 = 0, rer1 = 0, rer2 = 0;
    reg  [11:0] wpos2 = 0;
    // Node 1's last frame on the wire (preamble to FCS), for replay to node 2
    reg  [7:0]  cap [0:2047];
    reg  [11:0] cap_pos = 0, cap_len = 0;
    reg         inj = 1'b0;
    reg  [11:0] inj_pos = 0;
    always @(posedge mclk) begin
        if (e1) begin
            cap[cap_pos] <= t1;
            cap_pos <= cap_pos + 12'd1;
        end else if (cap_pos != 12'd0) begin
            cap_len <= cap_pos;
            cap_pos <= 12'd0;
        end
        if (inj) begin
            r2 <= cap[inj_pos]; dv2 <= (inj_pos < cap_len); rer2 <= 1'b0;
            inj_pos <= inj_pos + 12'd1;
        end else begin
            r2 <= t1 ^ ((flip && wpos2 == 12'd100) ? 8'h04 : 8'h00);
            dv2 <= e1; rer2 <= er1;
            inj_pos <= 12'd0;
        end
        wpos2 <= e1 ? wpos2 + 12'd1 : 12'd0;
        r1 <= t2; dv1 <= e2; rer1 <= er2;
    end

    wire [31:0] n1_tx, n1_good, n1_bad, n1_lost, n1_seqerr, n1_win;
    wire [31:0] n2_tx, n2_good, n2_bad, n2_lost, n2_seqerr, n2_win;
    wire [31:0] n3_good, n3_bad;
    wire [47:0] n1_bytes, n2_bytes;

    sfp_stream_node #(.NODE_ID(8'h01), .PEER_ID(8'h02), .WIN_BITS(16)) u_n1 (
        .user_clk (uclk), .user_rst_n (rst_n), .mac_clk (mclk), .mac_rst_n (rst_n),
        .run (run1), .clear (clear), .len (len),
        .gmii_txd (t1), .gmii_tx_en (e1), .gmii_tx_er (er1),
        .gmii_rxd (r1), .gmii_rx_dv (dv1), .gmii_rx_er (rer1),
        .tx_frames (n1_tx), .rx_good (n1_good), .rx_bad (n1_bad), .rx_lost (n1_lost),
        .rx_seqerr (n1_seqerr), .rx_bytes (n1_bytes), .win_bytes (n1_win)
    );
    sfp_stream_node #(.NODE_ID(8'h02), .PEER_ID(8'h01), .WIN_BITS(16)) u_n2 (
        .user_clk (uclk), .user_rst_n (rst_n), .mac_clk (mclk), .mac_rst_n (rst_n),
        .run (run2), .clear (clear), .len (len),
        .gmii_txd (t2), .gmii_tx_en (e2), .gmii_tx_er (er2),
        .gmii_rxd (r2), .gmii_rx_dv (dv2), .gmii_rx_er (rer2),
        .tx_frames (n2_tx), .rx_good (n2_good), .rx_bad (n2_bad), .rx_lost (n2_lost),
        .rx_seqerr (n2_seqerr), .rx_bytes (n2_bytes), .win_bytes (n2_win)
    );
    // Receive-only, expecting frames from a node 3 that does not exist
    sfp_stream_node #(.NODE_ID(8'h04), .PEER_ID(8'h03), .WIN_BITS(16)) u_n3 (
        .user_clk (uclk), .user_rst_n (rst_n), .mac_clk (mclk), .mac_rst_n (rst_n),
        .run (1'b0), .clear (clear), .len (len),
        .gmii_txd (), .gmii_tx_en (), .gmii_tx_er (),
        .gmii_rxd (r2), .gmii_rx_dv (dv2), .gmii_rx_er (rer2),
        .tx_frames (), .rx_good (n3_good), .rx_bad (n3_bad), .rx_lost (),
        .rx_seqerr (), .rx_bytes (), .win_bytes ()
    );

    integer pass_cnt = 0, fail_cnt = 0;
    task check;
        input [511:0] name;
        input         cond;
        begin
            if (cond) begin
                $display("PASS: %0s", name);
                pass_cnt = pass_cnt + 1;
            end else begin
                $display("FAIL: %0s", name);
                fail_cnt = fail_cnt + 1;
            end
        end
    endtask

    // Bytes per 2^16 user clocks (524.288 us) at line rate for frame length L
    function real line_bytes;
        input integer l;
        line_bytes = 312.5e6 * l / (l + 24.0) * 65536 * 8e-9;
    endfunction

    task do_clear;
        begin
            @(negedge uclk); clear = 1'b1;
            repeat (4) @(negedge uclk); clear = 1'b0;
        end
    endtask

    // Wait until both windows have closed twice with traffic running
    task wait_windows;
        begin
            repeat (2 * 65536 + 100) @(posedge uclk);
        end
    endtask

    task stop_and_drain;
        begin
            run1 = 1'b0; run2 = 1'b0;
            repeat (3000) @(posedge uclk);
        end
    endtask

    real exp;
    initial begin
        repeat (20) @(posedge uclk);
        rst_n = 1'b1;
        repeat (50) @(posedge uclk);

        // ---- 1. 1514-byte frames ----
        len = 11'd1514;
        do_clear;
        run1 = 1'b1; run2 = 1'b1;
        wait_windows;
        exp = line_bytes(1514);
        $display("  1514: window bytes n1 %0d n2 %0d, line rate %0.0f", n1_win, n2_win, exp);
        check("1514-byte frames: node 1 receives at 2.5G line rate (2%)",
              n1_win > exp * 0.98 && n1_win < exp * 1.02);
        check("1514-byte frames: node 2 receives at 2.5G line rate (2%)",
              n2_win > exp * 0.98 && n2_win < exp * 1.02);
        stop_and_drain;
        $display("  tx %0d/%0d good %0d/%0d bad %0d/%0d lost %0d/%0d", n1_tx, n2_tx,
                 n1_good, n2_good, n1_bad, n2_bad, n1_lost, n2_lost);
        check("1514-byte frames: every frame received good, none lost",
              n2_good == n1_tx && n1_good == n2_tx && n1_bad == 0 && n2_bad == 0 &&
              n1_lost == 0 && n2_lost == 0 && n1_tx > 100);
        check("1514-byte frames: byte counts", n2_bytes == n1_tx * 1514 && n1_bytes == n2_tx * 1514);
        check("1514-byte frames: no duplicates or reordering",
              n1_seqerr == 0 && n2_seqerr == 0);
        check("wrong source node: every frame bad at a PEER_ID 3 checker",
              n3_good == 0 && n3_bad == n1_tx);

        // ---- 2. 60-byte frames ----
        len = 11'd60;
        do_clear;
        run1 = 1'b1; run2 = 1'b1;
        wait_windows;
        exp = line_bytes(60);
        $display("  60: window bytes n1 %0d n2 %0d, line rate %0.0f", n1_win, n2_win, exp);
        check("60-byte frames: both nodes receive at 2.5G line rate (2%)",
              n1_win > exp * 0.98 && n1_win < exp * 1.02 &&
              n2_win > exp * 0.98 && n2_win < exp * 1.02);
        stop_and_drain;
        check("60-byte frames: every frame received good, none lost",
              n2_good == n1_tx && n1_good == n2_tx && n1_bad == 0 && n2_bad == 0 &&
              n1_lost == 0 && n2_lost == 0 && n1_tx > 1000);

        // ---- 3. one corrupted frame toward node 2 ----
        len = 11'd512;
        do_clear;
        run1 = 1'b1; run2 = 1'b1;
        repeat (2000) @(posedge uclk);
        @(posedge mclk); while (e1) @(posedge mclk);
        flip = 1'b1;
        @(posedge mclk); while (!e1) @(posedge mclk);
        @(posedge mclk); while (e1) @(posedge mclk);
        flip = 1'b0;
        repeat (2000) @(posedge uclk);
        stop_and_drain;
        $display("  corrupted: node 2 good %0d bad %0d lost %0d of %0d sent", n2_good, n2_bad,
                 n2_lost, n1_tx);
        check("corrupted frame: exactly one frame lost or bad at node 2",
              n2_bad + n2_lost == 1 && n2_good == n1_tx - 1);
        check("corrupted frame: node 1 unaffected",
              n1_good == n2_tx && n1_bad == 0 && n1_lost == 0);

        // ---- 5. node 1's last frame replayed to node 2 ----
        len = 11'd512;
        do_clear;
        run1 = 1'b1;
        repeat (2000) @(posedge uclk);
        stop_and_drain;
        @(posedge mclk); inj = 1'b1;
        repeat (cap_len + 40) @(posedge mclk);
        inj = 1'b0;
        repeat (500) @(posedge uclk);
        $display("  replay: node 2 good %0d bad %0d lost %0d seqerr %0d of %0d sent (+1 replayed)",
                 n2_good, n2_bad, n2_lost, n2_seqerr, n1_tx);
        check("replayed frame: one duplicate, none lost or bad",
              n2_seqerr == 1 && n2_lost == 0 && n2_bad == 0 && n2_good == n1_tx + 1 &&
              cap_len > 500);
        run1 = 1'b1;
        repeat (2000) @(posedge uclk);
        stop_and_drain;
        check("replayed frame: the stream after it still loses nothing",
              n2_seqerr == 1 && n2_lost == 0 && n2_bad == 0 && n2_good == n1_tx + 1);

        if (fail_cnt == 0) begin
            $display("PASS: %0d tests passed", pass_cnt);
            $display("ALL TESTS PASSED");
        end else begin
            $display("FAIL: %0d passed, %0d failed", pass_cnt, fail_cnt);
        end
        $finish;
    end

    initial begin
        #30_000_000;
        $display("FAIL: timeout");
        $finish;
    end

endmodule
