`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0

module tb_fmc_sgmii_switch;
    localparam [47:0] A = 48'h020000000001, B = 48'h020000000002,
        C = 48'h020000000003, D = 48'h020000000004, COLLISION = 48'h020000000020,
        UNKNOWN = 48'h020000000011, BROADCAST = 48'hffffffffffff;
    reg clk = 0;
    always #4 clk = !clk;
    reg rst_n = 0;
    reg [3:0] port_up = 0, mac_reset_n = 0, rx_valid = 0, rx_sof = 0,
        rx_last = 0, rx_error = 0, tx_ready = 4'hf;
    reg [31:0] rx_data = 0;
    reg check_broadcast = 0, check_sequences = 0;
    wire [31:0] tx_data;
    wire [3:0] tx_valid, tx_last;
    wire [127:0] rx_drops, tx_frames;

    fmc_sgmii_switch #(.AGE_TICK_CYCLES(4000), .FDB_AGE_TICKS(4)) dut (
        .clk(clk), .rst_n(rst_n), .port_up(port_up), .mac_reset_n(mac_reset_n),
        .rx_data(rx_data), .rx_valid(rx_valid), .rx_sof(rx_sof), .rx_last(rx_last), .rx_error(rx_error),
        .tx_data(tx_data), .tx_valid(tx_valid), .tx_last(tx_last), .tx_ready(tx_ready),
        .rx_drops(rx_drops), .tx_frames(tx_frames)
    );

    task automatic frame;
        input integer port;
        input [47:0] dst, src;
        input integer length;
        input [7:0] tag;
        input bad;
        integer i;
        begin
            @(negedge clk);
            for (i = 0; i < length; i = i + 1) begin
                rx_valid[port] = 1;
                rx_sof[port] = i == 0;
                rx_last[port] = i == length-1;
                rx_error[port] = bad && rx_last[port];
                if (i < 6) rx_data[8*port +: 8] = dst[8*(5-i) +: 8];
                else if (i < 12) rx_data[8*port +: 8] = src[8*(11-i) +: 8];
                else if (i == 12) rx_data[8*port +: 8] = tag;
                else rx_data[8*port +: 8] = tag ^ i[7:0];
                @(negedge clk);
            end
            rx_valid[port] = 0;
            rx_sof[port] = 0;
            rx_last[port] = 0;
            rx_error[port] = 0;
        end
    endtask

    task automatic stream_pair;
        input integer port;
        input [47:0] dst, src;
        integer seq;
        begin
            for (seq = 0; seq < 8; seq = seq + 1)
                frame(port, dst, src, 60, 8'h20 + port[7:0]*8 + seq[7:0], 0);
        end
    endtask

    wire [191:0] last_dst, last_src;
    wire [47:0] last_len;
    wire [31:0] last_tag;
    genvar port;
    generate for (port = 0; port < 4; port = port + 1) begin : gen_score
        reg stalled = 0;
        reg [8:0] stalled_beat;
        reg [47:0] dst, src;
        reg [7:0] tag;
        integer offset = 0;
        reg [7:0] seq = 0;
        localparam [7:0] PARTNER = port ^ 1;
        reg [3:0] broadcast_sources = 0;
        integer source_port;
        reg [11:0] length;
        assign last_len[12*port +: 12] = length;
        assign last_dst[48*port +: 48] = dst;
        assign last_src[48*port +: 48] = src;
        assign last_tag[8*port +: 8] = tag;
        wire [7:0] data = tx_data[8*port +: 8];
        always @(posedge clk) begin
            if (rst_n && mac_reset_n[port]) begin
                if (stalled && (!tx_valid[port] || {tx_last[port], data} !== stalled_beat))
                    $fatal(1, "Port %0d changed a stalled AXI beat", port);
                stalled = tx_valid[port] && !tx_ready[port];
                stalled_beat = {tx_last[port], data};
                if (tx_valid[port] && tx_ready[port]) begin
                    if (offset < 6) dst = {dst[39:0], data};
                    else if (offset < 12) src = {src[39:0], data};
                    else if (offset == 12) tag = data;
                    else if (data !== (tag ^ offset[7:0]))
                        $fatal(1, "Port %0d corrupted byte %0d", port, offset);
                    if (tx_last[port]) begin
                        if (check_broadcast) begin
                            if (dst !== BROADCAST || src < A || src > D || offset != 59)
                                $fatal(1, "Port %0d received an unexpected broadcast frame", port);
                            source_port = src - A;
                            if (source_port == port || broadcast_sources[source_port])
                                $fatal(1, "Port %0d received a reflected or duplicate broadcast from P%0d",
                                       port, source_port);
                            broadcast_sources[source_port] = 1;
                        end
                        if (check_sequences) begin
                            if (tag !== (8'h20 + PARTNER*8'd8 + seq) ||
                                dst !== A + port || src !== A + PARTNER || offset != 59)
                                $fatal(1, "Port %0d received the wrong frame at sequence %0d", port, seq);
                            seq = seq + 1'b1;
                        end
                        length = offset + 1;
                        offset = 0;
                    end else offset = offset + 1;
                end
            end else begin
                stalled = 0;
                offset = 0;
            end
        end
    end endgenerate

    reg [127:0] baseline;
    task expect_delta;
        input [31:0] p0, p1, p2, p3;
        reg [127:0] goal;
        integer cycles;
        begin
            goal = baseline + {p3, p2, p1, p0};
            cycles = 0;
            while (tx_frames !== goal && cycles < 8000) begin
                @(negedge clk);
                cycles = cycles + 1;
            end
            repeat (32) @(negedge clk);
            if (tx_frames !== goal)
                $fatal(1, "Egress counts %h, expected %h", tx_frames, goal);
            baseline = tx_frames;
        end
    endtask

    integer i;
    initial begin
        repeat (3) @(negedge clk);
        rst_n = 1;
        port_up = 4'hf;
        mac_reset_n = 4'hf;
        baseline = 0;

        // Four simultaneous completions must all learn and flood without reflection.
        check_broadcast = 1;
        fork
            frame(0, BROADCAST, A, 60, 1, 0);
            frame(1, BROADCAST, B, 60, 2, 0);
            frame(2, BROADCAST, C, 60, 3, 0);
            frame(3, BROADCAST, D, 60, 4, 0);
        join
        expect_delta(3, 3, 3, 3);
        check_broadcast = 0;

        // Two full-duplex pairs carry back-to-back unicast. No frame floods.
        check_sequences = 1;
        fork
            stream_pair(0, B, A);
            stream_pair(1, A, B);
            stream_pair(2, D, C);
            stream_pair(3, C, D);
        join
        expect_delta(8, 8, 8, 8);
        check_sequences = 0;
        if (last_dst !== {D, C, B, A} || last_src !== {C, D, A, B})
            $fatal(1, "Wrong known-unicast headers");
        if (rx_drops !== 0) $fatal(1, "Four-way unicast dropped frames");

        frame(0, D, A, 1514, 9, 0);
        expect_delta(0, 0, 0, 1);
        if (last_len[47:36] !== 1514) $fatal(1, "Maximum-size frame was truncated");

        frame(2, A, B, 60, 10, 0);  // Move B to P2.
        expect_delta(1, 0, 0, 0);
        frame(0, B, A, 60, 11, 0);
        expect_delta(0, 0, 1, 0);
        frame(0, A, A, 60, 12, 0);  // Do not reflect local unicast.
        frame(0, UNKNOWN, A, 60, 13, 1);
        frame(0, 48'h0180c2000000, A, 60, 14, 0);
        frame(0, UNKNOWN, A, 32, 15, 0);
        frame(0, UNKNOWN, A, 1515, 16, 0);
        expect_delta(0, 0, 0, 0);
        if (rx_drops !== 4) $fatal(1, "Malformed and reserved frames were not counted");

        // A hash collision must cause a tag miss and flood, rather than misroute.
        frame(1, BROADCAST, COLLISION, 60, 17, 0);
        expect_delta(1, 0, 1, 1);
        frame(3, A, D, 60, 18, 0);
        expect_delta(1, 1, 1, 0);
        // Learn B, then let it age and confirm flooding again.
        frame(1, D, B, 60, 19, 0);
        expect_delta(0, 0, 0, 1);
        repeat (17000) @(negedge clk);
        frame(0, B, A, 60, 20, 0);
        expect_delta(0, 1, 1, 1);

        frame(1, A, B, 60, 21, 0);
        expect_delta(1, 0, 0, 0);
        // Five full-size frames fit in 8 KiB. Abandon the partially written
        // sixth without disturbing the completed frames or the ring pointers.
        tx_ready[1] = 0;
        for (i = 0; i < 6; i = i + 1) frame(0, B, A, 1514, 8'd100 + i[7:0], 0);
        if (rx_drops !== 5 || tx_valid[1] !== 1)
            $fatal(1, "A full byte ring did not drop only the excess frame");
        tx_ready[1] = 1;
        expect_delta(0, 5, 0, 0);
        if (last_tag[15:8] !== 104 || last_len[23:12] !== 1514)
            $fatal(1, "Byte-ring overflow corrupted a committed frame");

        frame(1, A, B, 60, 21, 0);
        expect_delta(1, 0, 0, 0);
        tx_ready[1] = 0;
        for (i = 0; i < 33; i = i + 1) frame(0, B, A, 60, 8'd22 + i[7:0], 0);
        if (rx_drops !== 6 || tx_valid[1] !== 1)
            $fatal(1, "A full descriptor ring did not drop only the excess frame");
        port_up[1] = 0;
        repeat (6) @(negedge clk);
        tx_ready[1] = 1;
        wait (tx_valid[1] && tx_last[1]);
        @(negedge clk) tx_ready[1] = 0;
        repeat (5) @(negedge clk);
        tx_ready[1] = 1;
        expect_delta(0, 1, 0, 0);
        if (last_tag[15:8] !== 22) $fatal(1, "A later queued frame replaced the stalled head");
        port_up[1] = 1;
        expect_delta(0, 0, 0, 0); // No stale queued frames after replug.

        frame(1, A, B, 60, 23, 0);
        expect_delta(1, 0, 0, 0);
        tx_ready[1] = 0;
        frame(0, B, A, 60, 24, 0);
        wait (tx_valid[1]);
        @(negedge clk);
        mac_reset_n[1] = 0;
        port_up[1] = 0;
        expect_delta(0, 0, 0, 0);
        mac_reset_n[1] = 1;
        port_up[1] = 1;
        tx_ready[1] = 1;
        frame(0, B, A, 60, 25, 0);
        expect_delta(0, 1, 1, 1); // A port reset invalidates its learned addresses.

        // Self-addressed traffic should learn without a flood or a stale unicast
        // whether this is a new station or it has moved from another port.
        frame(0, UNKNOWN, UNKNOWN, 60, 26, 0);
        expect_delta(0, 0, 0, 0);
        frame(1, UNKNOWN, B, 60, 27, 0);
        expect_delta(1, 0, 0, 0);
        frame(2, UNKNOWN, UNKNOWN, 60, 28, 0);
        expect_delta(0, 0, 0, 0);
        frame(1, UNKNOWN, B, 60, 29, 0);
        expect_delta(0, 0, 1, 0);
        $display("PASS: learning, flooding, four-way unicast, age, collision, drops and link loss");
        $display("ALL TESTS PASSED");
        $finish;
    end

    initial begin
        #2_000_000;
        $fatal(1, "Switch simulation timed out");
    end
endmodule
