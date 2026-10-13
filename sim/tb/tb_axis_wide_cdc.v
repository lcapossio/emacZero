// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// tb_axis_wide_cdc.v - axis_wide_cdc (4-byte user port) TX -> RX loopback
//
// Frames go in on the 32-bit user TX port, come out of the byte TX port, are
// looped into the byte RX port (with tsof on each first byte and terror on
// the last byte of every fifth frame) and come back on the 32-bit user RX
// port, where every beat is checked: data, tkeep (all ones except on tlast,
// contiguous there), zero lanes past the end, tsof on the first beat only,
// terror on the last beat of the marked frames only.
// Frame lengths 1..9, 59..66 and long frames cover every last-beat tkeep.
// Phases: user 125 / MAC 312.5 MHz, user 312.5 / MAC 125 MHz, equal clocks,
// each with random valid / ready on both sides; then 125 / 312.5 MHz with no
// stalls, where the byte port must carry a 2000-byte frame at one byte per
// MAC clock.
// Verilog 2001
// =============================================================================
`timescale 1ns / 1ps

module tb_axis_wide_cdc;

    localparam N = 4;

    reg  uclk = 1'b0, mclk = 1'b0;
    real uhalf = 4.0, mhalf = 1.6;
    always #(uhalf) uclk = ~uclk;
    always #(mhalf) mclk = ~mclk;
    reg  rst_n = 1'b0;

    // ---- user TX ----
    reg  [8*N-1:0] s_tdata = 0;
    reg  [N-1:0]   s_tkeep = 0;
    reg            s_tvalid = 0, s_tlast = 0;
    wire           s_tready;
    // ---- user RX ----
    wire [8*N-1:0] m_tdata;
    wire [N-1:0]   m_tkeep;
    wire           m_tvalid, m_tlast, m_terror, m_tsof;
    reg            m_tready = 0;
    // ---- byte loop ----
    wire [7:0] tx_tdata;
    wire       tx_tvalid, tx_tlast, rx_tready;
    reg        gate = 1'b1;
    reg        in_frame = 1'b0;
    integer    byte_frame = 0;            // frame number on the byte loop
    wire       loop_valid = tx_tvalid & gate;
    wire       loop_ready = rx_tready & gate;

    axis_wide_cdc #(.USER_BYTES(N), .FIFO_ADDR_WIDTH(4)) dut (
        .user_clk      (uclk),
        .user_rst_n    (rst_n),
        .mac_clk       (mclk),
        .mac_rst_n     (rst_n),
        .s_axis_tdata  (s_tdata),
        .s_axis_tkeep  (s_tkeep),
        .s_axis_tvalid (s_tvalid),
        .s_axis_tready (s_tready),
        .s_axis_tlast  (s_tlast),
        .m_axis_tdata  (m_tdata),
        .m_axis_tkeep  (m_tkeep),
        .m_axis_tvalid (m_tvalid),
        .m_axis_tready (m_tready),
        .m_axis_tlast  (m_tlast),
        .m_axis_terror (m_terror),
        .m_axis_tsof   (m_tsof),
        .tx_tdata      (tx_tdata),
        .tx_tvalid     (tx_tvalid),
        .tx_tready     (loop_ready),
        .tx_tlast      (tx_tlast),
        .rx_tdata      (tx_tdata),
        .rx_tvalid     (loop_valid),
        .rx_tready     (rx_tready),
        .rx_tlast      (tx_tlast),
        .rx_terror     (tx_tlast && (byte_frame % 5 == 3)),
        .rx_tsof       (!in_frame)
    );

    // ---- stimulus knobs ----
    reg stall = 1'b1;                     // random valid / ready gaps
    always @(posedge mclk) gate <= stall ? ($random & 3) != 0 : 1'b1;
    always @(posedge mclk) begin
        if (loop_valid && loop_ready) begin
            in_frame <= !tx_tlast;
            if (tx_tlast) byte_frame <= byte_frame + 1;
        end
    end

    function [7:0] fbyte;
        input integer f, i;
        fbyte = (f * 37 + i * 11 + (i >> 8)) & 8'hFF;
    endfunction

    // ---- frame list ----
    integer nlen;
    integer lens [0:31];
    initial begin
        nlen = 0;
        for (nlen = 0; nlen < 9; nlen = nlen + 1) lens[nlen] = nlen + 1;
        lens[9]  = 59; lens[10] = 60; lens[11] = 61; lens[12] = 62;
        lens[13] = 63; lens[14] = 64; lens[15] = 65; lens[16] = 66;
        lens[17] = 1514; lens[18] = 1515; lens[19] = 2000;
        nlen = 20;
    end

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

    // ---- driver (user_clk) ----
    integer tx_frame = 0;                 // global frame number
    task send_frame;
        input integer f, len;
        integer i, b;
        begin
            i = 0;
            while (i < len) begin
                @(negedge uclk);
                if (!stall || ($random & 3) != 0) begin
                    for (b = 0; b < N; b = b + 1)
                        s_tdata[8*b +: 8] = (i + b < len) ? fbyte(f, i + b) : 8'hEE;
                    s_tlast  = (i + N >= len);
                    s_tkeep  = s_tlast ? ((1 << (len - i)) - 1) : {N{1'b1}};
                    s_tvalid = 1'b1;
                    @(posedge uclk);
                    while (!s_tready) @(posedge uclk);
                    i = i + N;
                    #0.1;
                    s_tvalid = 1'b0;
                end
            end
        end
    endtask

    // ---- monitor (user_clk) ----
    integer rx_frame = 0, rx_pos = 0, beat_errs = 0;
    integer b2;
    reg [N-1:0] exp_keep;
    always @(posedge uclk) m_tready <= !stall || ($random & 3) != 0;
    always @(posedge uclk) begin
        if (m_tvalid && m_tready) begin
            if (m_tsof != (rx_pos == 0)) begin
                beat_errs = beat_errs + 1;
                $display("  frame %0d pos %0d: tsof %b", rx_frame, rx_pos, m_tsof);
            end
            if (m_tlast) begin
                exp_keep = (1 << (lens[rx_frame % nlen] - rx_pos)) - 1;
                if (lens[rx_frame % nlen] - rx_pos > N || m_tkeep != exp_keep) begin
                    beat_errs = beat_errs + 1;
                    $display("  frame %0d: last at %0d keep %b", rx_frame, rx_pos, m_tkeep);
                end
            end else if (m_tkeep != {N{1'b1}} || rx_pos + N >= lens[rx_frame % nlen]) begin
                beat_errs = beat_errs + 1;
                $display("  frame %0d pos %0d: keep %b, no tlast", rx_frame, rx_pos, m_tkeep);
            end
            for (b2 = 0; b2 < N; b2 = b2 + 1) begin
                if (m_tkeep[b2] ? (m_tdata[8*b2 +: 8] != fbyte(rx_frame, rx_pos + b2))
                                : (m_tdata[8*b2 +: 8] != 8'd0)) begin
                    beat_errs = beat_errs + 1;
                    $display("  frame %0d byte %0d: %h", rx_frame, rx_pos + b2, m_tdata[8*b2 +: 8]);
                end
            end
            if (m_terror != (m_tlast && (rx_frame % 5 == 3))) begin
                beat_errs = beat_errs + 1;
                $display("  frame %0d pos %0d: terror %b", rx_frame, rx_pos, m_terror);
            end
            if (m_tlast) begin
                rx_frame = rx_frame + 1;
                rx_pos   = 0;
            end else begin
                rx_pos = rx_pos + N;
            end
        end
    end

    // ---- byte-port run length (mac_clk) ----
    integer run = 0, max_run = 0;
    always @(posedge mclk) begin
        // Consecutive bytes within one frame (restarts after tlast).
        if (loop_valid && loop_ready) begin
            run = run + 1;
            if (run > max_run) max_run = run;
            if (tx_tlast) run = 0;
        end else begin
            run = 0;
        end
    end

    task run_phase;
        input real uh, mh;
        input      stalls;
        input [511:0] name;
        integer f, target, guard;
        begin
            uhalf = uh; mhalf = mh; stall = stalls;
            target = tx_frame + nlen;
            for (f = 0; f < nlen; f = f + 1) begin
                send_frame(tx_frame, lens[tx_frame % nlen]);
                tx_frame = tx_frame + 1;
            end
            guard = 0;
            while (rx_frame < target && guard < 200000) begin
                @(posedge uclk);
                guard = guard + 1;
            end
            check(name, rx_frame == target && beat_errs == 0);
        end
    endtask

    initial begin
        repeat (10) @(posedge uclk);
        rst_n = 1'b1;
        repeat (10) @(posedge uclk);

        run_phase(4.0, 1.6, 1, "user 125 / MAC 312.5 MHz, random stalls: all frames exact");
        run_phase(1.6, 4.0, 1, "user 312.5 / MAC 125 MHz, random stalls: all frames exact");
        run_phase(4.0, 4.0, 1, "equal clocks, random stalls: all frames exact");
        max_run = 0;
        run_phase(4.0, 1.6, 0, "user 125 / MAC 312.5 MHz, no stalls: all frames exact");
        $display("  longest gap-free frame run on the byte port: %0d bytes", max_run);
        check("no stalls: 2000-byte frame at one byte per MAC clock", max_run >= 2000);
        check("byte loop counted every frame", byte_frame == tx_frame);

        if (fail_cnt == 0) begin
            $display("PASS: %0d tests passed", pass_cnt);
            $display("ALL TESTS PASSED");
        end else begin
            $display("FAIL: %0d passed, %0d failed", pass_cnt, fail_cnt);
        end
        $finish;
    end

    initial begin
        #20_000_000;
        $display("FAIL: timeout");
        $finish;
    end

endmodule
