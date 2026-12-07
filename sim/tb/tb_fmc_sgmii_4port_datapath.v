`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0

module tb_fmc_sgmii_4port_datapath;
    reg clk = 0;
    always #4 clk = !clk;

    reg board_reset = 1;
    reg [3:0] configured = 0, loop_mode = 4'hf;
    reg [31:0] rx_data = 0;
    reg rx_valid = 0, monitor_replies = 0;
    wire [31:0] tx_data;
    wire [3:0] tx_valid, tx_error, ready, fault, loop_done, restart;
    wire [7:0] reply_counts;
    integer loop_overlap = 0;
    always @(posedge clk)
        if (loop_mode == 4'hf && tx_valid == 4'hf)
            loop_overlap = loop_overlap + 1;

    function [31:0] crc_byte;
        input [31:0] crc;
        input [7:0] value;
        integer bit_idx;
        reg [31:0] next;
        begin
            next = crc ^ {24'd0, value};
            for (bit_idx = 0; bit_idx < 8; bit_idx = bit_idx + 1)
                next = next[0] ? (next >> 1) ^ 32'hedb88320 : (next >> 1);
            crc_byte = next;
        end
    endfunction

    genvar port;
    generate
        for (port = 0; port < 4; port = port + 1) begin : gen_port
            localparam [47:0] MAC = 48'h02_00_00_00_00_01 + port;
            localparam [31:0] IP = 32'hc0_a8_89_c8 + port;
            wire [159:0] probe;
            fmc_sgmii_mac_lane #(.MAC_ADDR(MAC), .IP_ADDR(IP)) lane (
                .clk(clk), .board_reset(board_reset), .phy_configured(configured[port]),
                .phy_loop_mode(loop_mode[port]), .copper_ready(1'b1),
                .pcs_resetdone(1'b1), .pcs_clk_en(1'b1), .pcs_isolate(1'b0),
                .pcs_status(loop_mode[port] ? 16'h0002 : 16'h1883),
                .pcs_rxd(loop_mode[port] ? tx_data[8*port +: 8] : rx_data[8*port +: 8]),
                .pcs_rx_dv(loop_mode[port] ? tx_valid[port] : rx_valid),
                .pcs_rx_er(1'b0), .pcs_txd(tx_data[8*port +: 8]), .pcs_tx_en(tx_valid[port]),
                .pcs_tx_er(tx_error[port]), .pcs_an_enable(), .pcs_an_restart(restart[port]),
                .pcs_signal_detect(), .traffic_ready(ready[port]), .lane_fault(fault[port]),
                .link_probe(probe)
            );
            defparam lane.u_demo.gen_loop.u_test.FRAME_COUNT = 4;
            defparam lane.u_demo.gen_loop.u_test.TIMEOUT_CYCLES = 10_000;
            defparam lane.u_demo.gen_loop.u_test.QUIET_CYCLES = 20;
            assign loop_done[port] = probe[118];

            reg [7:0] bytes [0:71];
            integer count = 0, byte_idx;
            reg [1:0] replies = 0;
            reg [31:0] crc;
            assign reply_counts[2*port +: 2] = replies;
            always @(posedge clk) begin
                if (ready[port] && (lane.u_demo.u_mac_sys.cfg_mac_addr !== MAC ||
                                    lane.u_demo.cfg_ip_addr !== IP))
                    $fatal(1, "P%0d became ready before its MAC and IP were programmed", port);
                if (monitor_replies) begin
                    if (tx_error[port]) $fatal(1, "P%0d raised TX_ER", port);
                    if (tx_valid[port]) begin
                        if (count == 72) $fatal(1, "Oversized ARP reply on P%0d", port);
                        bytes[count] = tx_data[8*port +: 8];
                        count = count + 1;
                    end else if (count != 0) begin
                        if (count != 72 || bytes[7] !== 8'hd5 ||
                            {bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13]} !==
                                48'h02_00_00_00_00_99 ||
                            {bytes[14], bytes[15], bytes[16], bytes[17], bytes[18], bytes[19]} !== MAC ||
                            {bytes[20], bytes[21], bytes[28], bytes[29]} !== 32'h08060002 ||
                            {bytes[36], bytes[37], bytes[38], bytes[39]} !== IP)
                            $fatal(1, "Wrong ARP reply on P%0d, length %0d", port, count);
                        crc = 32'hffffffff;
                        for (byte_idx = 8; byte_idx < 68; byte_idx = byte_idx + 1)
                            crc = crc_byte(crc, bytes[byte_idx]);
                        if ({bytes[71], bytes[70], bytes[69], bytes[68]} !== ~crc)
                            $fatal(1, "Bad ARP reply FCS on P%0d", port);
                        replies = replies + 1'b1;
                        count = 0;
                    end
                end
            end
        end
    endgenerate

    reg [7:0] request [0:59];
    task arp_request;
        // target 4 sends a different request on each lane.
        input integer target;
        integer lane_idx, byte_idx;
        reg [31:0] crc [0:3];
        begin
            @(negedge clk);
            rx_valid = 1;
            for (byte_idx = 0; byte_idx < 7; byte_idx = byte_idx + 1) begin
                rx_data = {4{8'h55}};
                @(negedge clk);
            end
            rx_data = {4{8'hd5}};
            @(negedge clk);
            for (lane_idx = 0; lane_idx < 4; lane_idx = lane_idx + 1)
                crc[lane_idx] = 32'hffffffff;
            for (byte_idx = 0; byte_idx < 60; byte_idx = byte_idx + 1) begin
                for (lane_idx = 0; lane_idx < 4; lane_idx = lane_idx + 1) begin
                    rx_data[8*lane_idx +: 8] = byte_idx == 41 ?
                        8'hc8 + (target == 4 ? lane_idx : target) : request[byte_idx];
                    crc[lane_idx] = crc_byte(crc[lane_idx], rx_data[8*lane_idx +: 8]);
                end
                @(negedge clk);
            end
            for (byte_idx = 0; byte_idx < 4; byte_idx = byte_idx + 1) begin
                for (lane_idx = 0; lane_idx < 4; lane_idx = lane_idx + 1)
                    rx_data[8*lane_idx +: 8] = (~crc[lane_idx]) >> (8*byte_idx);
                @(negedge clk);
            end
            rx_valid = 0;
        end
    endtask

    integer i;
    initial begin
        for (i = 0; i < 60; i = i + 1) request[i] = 0;
        for (i = 0; i < 6; i = i + 1) request[i] = 8'hff;
        request[6] = 8'h02; request[11] = 8'h99; request[12] = 8'h08; request[13] = 8'h06;
        request[15] = 1; request[16] = 8'h08; request[18] = 6; request[19] = 4; request[21] = 1;
        request[22] = 8'h02; request[27] = 8'h99;
        request[28] = 8'hc0; request[29] = 8'ha8; request[30] = 8'h89; request[31] = 1;
        request[38] = 8'hc0; request[39] = 8'ha8; request[40] = 8'h89;

        repeat (5) @(negedge clk);
        board_reset = 0;
        configured = 4'hf;
        wait (&loop_done);
        if (fault !== 0 || ready !== 4'hf || restart !== 0)
            $fatal(1, "Four simultaneous PHY-loopback tests did not complete cleanly");
        if (loop_overlap < 3000)
            $fatal(1, "Four-port loopback overlap only %0d GMII byte times", loop_overlap);

        @(negedge clk) configured[1] = 0;
        repeat (8) @(negedge clk);
        if (ready !== 4'b1101 || loop_done !== 4'b1101)
            $fatal(1, "Resetting P1 affected another MAC lane");
        loop_mode[1] = 0;
        configured[1] = 1;
        wait (restart[1]);
        if ((restart & 4'b1101) !== 0) $fatal(1, "P1 restarted another PCS");
        wait (&ready);

        @(negedge clk) configured = 0;
        repeat (8) @(negedge clk);
        loop_mode = 0;
        configured = 4'hf;
        wait (&ready);
        @(negedge clk) monitor_replies = 1;
        arp_request(2);
        repeat (350) @(negedge clk);
        if (reply_counts !== 8'b00_01_00_00)
            $fatal(1, "ARP broadcast was not handled only by the addressed port");

        arp_request(4);
        repeat (350) @(negedge clk);
        if (reply_counts !== 8'b01_10_01_01 || fault !== 0)
            $fatal(1, "Concurrent ARP requests did not get one clean reply per port");
        $display("PASS: four loopbacks, independent reset and AN, unique addresses, and simultaneous ARP");
        $display("ALL TESTS PASSED");
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "Four-lane datapath test timed out (ready=%b fault=%b loop=%b)", ready, fault, loop_done);
    end
endmodule
