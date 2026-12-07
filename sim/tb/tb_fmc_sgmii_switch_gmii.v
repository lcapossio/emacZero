`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0

module tb_fmc_sgmii_switch_gmii;
    localparam [47:0] FIRST_MAC = 48'h020000000040;
    reg clk = 0;
    always #4 clk = !clk;
    reg board_reset = 1;
    reg [3:0] configured = 0, loop_mode = 4'hf;
    reg monitor_frames = 0, check_broadcast = 0, check_unicast = 0, check_mixed = 0;
    reg [3:0] pcs_isolate = 0;
    reg [31:0] incoming = 0;
    reg [3:0] incoming_dv = 0;
    wire [31:0] gmii_tx;
    wire [3:0] gmii_en, gmii_er, ready, fault, fabric_up, mac_reset, loop_done;
    wire [31:0] rx_data, tx_data, wire_frames;
    wire [3:0] rx_valid, rx_sof, rx_last, rx_error, tx_valid, tx_last, tx_ready;
    wire [127:0] rx_drops, tx_frames;
    wire [191:0] last_dst, last_src;

    fmc_sgmii_switch dut (
        .clk(clk), .rst_n(!board_reset), .port_up(fabric_up), .mac_reset_n(mac_reset),
        .rx_data(rx_data), .rx_valid(rx_valid), .rx_sof(rx_sof), .rx_last(rx_last), .rx_error(rx_error),
        .tx_data(tx_data), .tx_valid(tx_valid), .tx_last(tx_last), .tx_ready(tx_ready),
        .rx_drops(rx_drops), .tx_frames(tx_frames)
    );

    function [31:0] crc_byte;
        input [31:0] crc;
        input [7:0] value;
        integer bit_index;
        reg [31:0] next;
        begin
            next = crc ^ {24'd0, value};
            for (bit_index = 0; bit_index < 8; bit_index = bit_index + 1)
                next = next[0] ? (next >> 1) ^ 32'hedb88320 : (next >> 1);
            crc_byte = next;
        end
    endfunction

    genvar port;
    generate for (port = 0; port < 4; port = port + 1) begin : gen_port
        wire [159:0] probe;
        fmc_sgmii_mac_lane #(.MAC_ADDR(48'h020000000001 + port), .SWITCH_PORT(1)) lane (
            .clk(clk), .board_reset(board_reset), .phy_configured(configured[port]),
            .phy_loop_mode(loop_mode[port]), .copper_ready(1'b1), .pcs_resetdone(1'b1),
            .pcs_clk_en(1'b1), .pcs_isolate(pcs_isolate[port]),
            .pcs_status(loop_mode[port] ? 16'h0002 : 16'h1883),
            .pcs_rxd(loop_mode[port] ? gmii_tx[8*port +: 8] : incoming[8*port +: 8]),
            .pcs_rx_dv(loop_mode[port] ? gmii_en[port] : incoming_dv[port]), .pcs_rx_er(1'b0),
            .pcs_txd(gmii_tx[8*port +: 8]), .pcs_tx_en(gmii_en[port]), .pcs_tx_er(gmii_er[port]),
            .pcs_an_enable(), .pcs_an_restart(), .pcs_signal_detect(), .traffic_ready(ready[port]),
            .lane_fault(fault[port]), .link_probe(probe), .switch_up(fabric_up[port]),
            .mac_reset_n(mac_reset[port]), .switch_tx_data(tx_data[8*port +: 8]),
            .switch_tx_valid(tx_valid[port]), .switch_tx_last(tx_last[port]), .switch_tx_ready(tx_ready[port]),
            .switch_rx_data(rx_data[8*port +: 8]), .switch_rx_valid(rx_valid[port]),
            .switch_rx_sof(rx_sof[port]), .switch_rx_last(rx_last[port]), .switch_rx_error(rx_error[port]),
            .switch_rx_drops(rx_drops[32*port +: 32]), .switch_tx_count(tx_frames[32*port +: 23])
        );
        defparam lane.u_demo.gen_loop.u_test.FRAME_COUNT = 2;
        defparam lane.u_demo.gen_loop.u_test.TIMEOUT_CYCLES = 10_000;
        defparam lane.u_demo.gen_loop.u_test.QUIET_CYCLES = 20;
        assign loop_done[port] = probe[118];

        integer offset = 0, gap = 0, i;
        reg [7:0] frame [0:1529];
        reg [7:0] frames = 0;
        reg [31:0] fcs;
        reg [47:0] dst, src;
        reg [7:0] seq = 0;
        reg [7:0] mixed_seq = 0;
        localparam [7:0] PARTNER = port ^ 1;
        reg [3:0] broadcast_sources = 0;
        integer source_port;
        assign wire_frames[8*port +: 8] = frames;
        assign last_dst[48*port +: 48] = dst;
        assign last_src[48*port +: 48] = src;
        always @(negedge mac_reset[port])
            if (!board_reset && $time % 8 != 4)
                $fatal(1, "P%0d MAC reset asserted between fabric clock edges", port);
        always @(posedge clk) if (monitor_frames) begin
            if (gmii_er[port]) $fatal(1, "P%0d raised TX_ER", port);
            if (gmii_en[port]) begin
                if (offset == 0 && frames != 0 && gap < 12)
                    $fatal(1, "P%0d interframe gap was only %0d byte clocks", port, gap);
                if (offset >= 1530) $fatal(1, "P%0d oversized wire frame", port);
                frame[offset] = gmii_tx[8*port +: 8];
                offset = offset + 1;
            end else if (offset != 0) begin
                if ((offset != 72 && offset != 1526 && offset != 1530) || frame[7] !== 8'hd5)
                    $fatal(1, "P%0d unexpected frame length %0d or bad SFD", port, offset);
                if (offset == 1530 && {frame[20], frame[21]} !== 16'h8100)
                    $fatal(1, "P%0d lost VLAN tag in a full-size tagged frame", port);
                fcs = 32'hffffffff;
                for (i = 8; i < offset-4; i = i + 1) fcs = crc_byte(fcs, frame[i]);
                if ({frame[offset-1], frame[offset-2], frame[offset-3], frame[offset-4]} !== ~fcs)
                    $fatal(1, "P%0d forwarded frame FCS mismatch", port);
                dst = {frame[8], frame[9], frame[10], frame[11], frame[12], frame[13]};
                src = {frame[14], frame[15], frame[16], frame[17], frame[18], frame[19]};
                if (check_broadcast) begin
                    if (dst !== 48'hffffffffffff || src < FIRST_MAC || src >= FIRST_MAC+48'd4 || offset != 72)
                        $fatal(1, "P%0d received an unexpected broadcast frame", port);
                    source_port = src - FIRST_MAC;
                    if (source_port == port || broadcast_sources[source_port])
                        $fatal(1, "P%0d received a reflected or duplicate broadcast from P%0d", port, source_port);
                    broadcast_sources[source_port] = 1;
                end
                if (check_unicast) begin
                    if (dst !== FIRST_MAC + port || src !== FIRST_MAC + PARTNER)
                        $fatal(1, "P%0d unexpected unicast DA or SA at sequence %0d", port, seq);
                    if (offset != (port == 2 ? 1530 : (port == 3 ? 1526 : 72)))
                        $fatal(1, "P%0d unicast length changed at sequence %0d", port, seq);
                    for (i = 14; i < offset-12; i = i + 1)
                        if (frame[i+8] !== (i[7:0] ^ PARTNER ^ seq))
                            $fatal(1, "P%0d payload mismatch at sequence %0d byte %0d", port, seq, i);
                    seq = seq + 1'b1;
                end
                if (check_mixed) begin
                    if (port != 1 || dst !== FIRST_MAC+48'd1 || src !== FIRST_MAC ||
                        offset != (mixed_seq == 0 ? 1526 : 72))
                        $fatal(1, "Unexpected mixed-size frame on P%0d at sequence %0d", port, mixed_seq);
                    for (i = 12; i < offset-12; i = i + 1)
                        if (frame[i+8] !== (i[7:0] ^ mixed_seq))
                            $fatal(1, "Mixed-size payload mismatch at sequence %0d byte %0d", mixed_seq, i);
                    mixed_seq = mixed_seq + 1'b1;
                end
                frames = frames + 1'b1;
                offset = 0;
                gap = 1;
            end else gap = gap + 1;
        end
    end endgenerate

    task automatic send_frame;
        input integer port;
        input [47:0] dst;
        input integer length;
        input corrupt;
        input [7:0] seq;
        reg [47:0] src;
        reg [31:0] fcs;
        reg [7:0] data;
        integer i;
        begin
            src = FIRST_MAC + port;
            fcs = 32'hffffffff;
            @(negedge clk);
            incoming_dv[port] = 1;
            for (i = 0; i < 7; i = i + 1) begin
                incoming[8*port +: 8] = 8'h55;
                @(negedge clk);
            end
            incoming[8*port +: 8] = 8'hd5;
            @(negedge clk);
            for (i = 0; i < length; i = i + 1) begin
                if (i < 6) data = dst[8*(5-i) +: 8];
                else if (i < 12) data = src[8*(11-i) +: 8];
                else if (length == 1518 && i == 12) data = 8'h81;
                else if (length == 1518 && i == 13) data = 8'h00;
                else data = i[7:0] ^ port[7:0] ^ seq;
                incoming[8*port +: 8] = data;
                fcs = crc_byte(fcs, data);
                @(negedge clk);
            end
            fcs = ~fcs ^ {31'd0, corrupt};
            for (i = 0; i < 4; i = i + 1) begin
                incoming[8*port +: 8] = fcs[8*i +: 8];
                @(negedge clk);
            end
            incoming_dv[port] = 0;
            repeat (12) @(negedge clk);
        end
    endtask

    task automatic stream_pair;
        input integer port, length;
        input [47:0] dst;
        integer seq;
        begin
            for (seq = 0; seq < 3; seq = seq + 1)
                send_frame(port, dst, length, 0, seq[7:0]);
        end
    endtask

    integer i;
    reg [127:0] drops_before_mix;
    reg [31:0] tx_before_flap;
    initial begin
        repeat (8) @(negedge clk);
        board_reset = 0;
        configured = 4'hf;
        wait (&loop_done);
        if (fault !== 0 || fabric_up !== 0 || tx_frames !== 0)
            $fatal(1, "Cable-free loopback was not isolated from forwarding");
        @(negedge clk) configured = 0;
        repeat (8) @(negedge clk);
        loop_mode = 0;
        configured = 4'hf;
        wait (&fabric_up);
        @(negedge clk);
        monitor_frames = 1;
        check_broadcast = 1;

        fork
            send_frame(0, 48'hffffffffffff, 60, 0, 0);
            send_frame(1, 48'hffffffffffff, 60, 0, 0);
            send_frame(2, 48'hffffffffffff, 60, 0, 0);
            send_frame(3, 48'hffffffffffff, 60, 0, 0);
        join
        wait (wire_frames == 32'h03030303);

        @(negedge clk);
        check_broadcast = 0;
        check_unicast = 1;
        fork
            stream_pair(0, 60,   FIRST_MAC+48'd1);
            stream_pair(1, 60,   FIRST_MAC);
            stream_pair(2, 1514, FIRST_MAC+48'd3);
            stream_pair(3, 1518, FIRST_MAC+48'd2);
        join
        wait (wire_frames == 32'h06060606);
        if (last_dst !== {FIRST_MAC+48'd3, FIRST_MAC+48'd2, FIRST_MAC+48'd1, FIRST_MAC} ||
            last_src !== {FIRST_MAC+48'd2, FIRST_MAC+48'd3, FIRST_MAC, FIRST_MAC+48'd1})
            $fatal(1, "Forwarding changed Ethernet addresses");
        send_frame(0, FIRST_MAC+48'd1, 60, 1, 0);
        repeat (500) @(negedge clk);
        if (wire_frames !== 32'h06060606 || fault !== 0)
            $fatal(1, "MAC/PCS integration leaked a corrupt frame or reported a fault");

        @(negedge clk);
        check_unicast = 0;
        check_mixed = 1;
        drops_before_mix = rx_drops;
        send_frame(0, FIRST_MAC+48'd1, 1514, 0, 0);
        for (i = 1; i < 15; i = i + 1)
            send_frame(0, FIRST_MAC+48'd1, 60, 0, i[7:0]);
        wait (wire_frames == 32'h06061506);
        @(negedge clk) check_mixed = 0;
        if (rx_drops !== drops_before_mix)
            $fatal(1, "Uncontended mixed-size traffic dropped ingress frames");

        // Interrupt P1 after its MAC has accepted a complete frame but
        // before the GMII FIFO starts sending it. No old frame may reappear.
        tx_before_flap = tx_frames[63:32];
        send_frame(0, FIRST_MAC+48'd1, 1514, 0, 0);
        wait (tx_frames[63:32] == tx_before_flap + 1);
        @(negedge clk);
        if (gmii_en[1]) $fatal(1, "The pre-loss frame was already on the wire");
        pcs_isolate[1] = 1;
        repeat (5) @(negedge clk);
        if (mac_reset[1] || fabric_up !== 4'b1101)
            $fatal(1, "P1 link loss did not flush its MAC independently");
        pcs_isolate[1] = 0;
        wait (&fabric_up);
        repeat (2000) @(negedge clk);
        if (wire_frames !== 32'h06061506)
            $fatal(1, "A frame queued before link loss leaked after recovery");

        // Reconfigure P1 away from a fabric edge. Its reset must still
        // assert on a fabric edge, and the other ports stay available.
        #1 configured[1] = 0;
        repeat (10) @(negedge clk);
        if (mac_reset[1] || fabric_up !== 4'b1101)
            $fatal(1, "P1 PHY reconfiguration disturbed another lane");
        configured[1] = 1;
        wait (&fabric_up);
        send_frame(1, FIRST_MAC, 60, 0, 0);
        wait (wire_frames == 32'h06061507);
        send_frame(0, FIRST_MAC+48'd1, 60, 0, 0);
        wait (wire_frames == 32'h06061607);
        $display("PASS: four MACs, loopback isolation, mixed sizes, link flush, FCS and IFG");
        $display("ALL TESTS PASSED");
        $finish;
    end
    initial begin
        #2_000_000;
        $fatal(1, "GMII switch test timed out, outputs=%h drops=%h", wire_frames, rx_drops);
    end
endmodule
