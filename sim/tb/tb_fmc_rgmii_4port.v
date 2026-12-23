`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// Four Opsero RGMII lanes with their own MDIO buses and PHY models, through
// the real emacZero DDR I/O. Each port's PHY either loops the FPGA's TX back
// (BMCR loopback) or connects a peer on its own RXC phase.
// SWITCH=0: per-port loopback tests, then ARP for each port's own address.
// SWITCH=1: loopback isolation, broadcast and unicast forwarding, FCS drop,
// and a link loss on one port that leaves the others forwarding.
// Both modes read each port's MAC CSRs through the JTAG read mux.

module tb_fmc_rgmii_4port;
    parameter SWITCH = 0;
    localparam [47:0] FIRST_MAC = 48'h020000000001;
    localparam [47:0] HOST_MAC = 48'h020000000040;
    localparam [31:0] FIRST_IP = 32'hc0a889c8;
    localparam [31:0] HOST_IP = 32'hc0a88901;

    reg clk = 0, clk_mgmt = 0;
    always #4 clk = !clk;
    always #5 clk_mgmt = !clk_mgmt;
    reg mgmt_rst_n = 0, loop_request = 1;
    reg [3:0] copper_link = 0;
    reg monitor_frames = 0, check_arp = 0, check_broadcast = 0, check_unicast = 0;

    wire [3:0] ready, fault, fabric_up, mac_reset, loop_done, loop_failed, configured, phy_loop;
    wire [31:0] rx_data, tx_data, wire_frames;
    wire [3:0] rx_valid, rx_sof, rx_last, rx_error, tx_valid, tx_last, tx_ready;
    wire [127:0] rx_drops, tx_frames;
    wire [191:0] last_dst, last_src;

    // The JTAG bridge's side of the CSR read mux, driven by csr_read/csr_write.
    reg [31:0] csr_araddr = 0;
    reg csr_arvalid = 0, csr_rready = 0, csr_awvalid = 0, csr_wvalid = 0, csr_bready = 0;
    wire csr_arready, csr_rvalid, csr_awready, csr_wready, csr_bvalid;
    wire [31:0] csr_rdata;
    wire [1:0] csr_rresp, csr_bresp;
    wire [7:0] lane_araddr, lane_rresp;
    wire [3:0] lane_arvalid, lane_arready, lane_rvalid, lane_rready;
    wire [127:0] lane_rdata;
    fmc_csr_read_mux csr_mux (
        .clk(clk), .rst_n(mgmt_rst_n), .mac_reset_n(mac_reset),
        .s_awvalid(csr_awvalid), .s_awready(csr_awready), .s_wvalid(csr_wvalid),
        .s_wready(csr_wready), .s_bresp(csr_bresp), .s_bvalid(csr_bvalid), .s_bready(csr_bready),
        .s_araddr(csr_araddr), .s_arvalid(csr_arvalid), .s_arready(csr_arready),
        .s_rdata(csr_rdata), .s_rresp(csr_rresp), .s_rvalid(csr_rvalid), .s_rready(csr_rready),
        .m_araddr(lane_araddr), .m_arvalid(lane_arvalid), .m_arready(lane_arready),
        .m_rdata(lane_rdata), .m_rresp(lane_rresp), .m_rvalid(lane_rvalid), .m_rready(lane_rready)
    );

    generate if (SWITCH) begin : gen_switch
        reg [2:0] fabric_reset = 0;
        always @(posedge clk or negedge mgmt_rst_n)
            if (!mgmt_rst_n) fabric_reset <= 0;
            else fabric_reset <= {fabric_reset[1:0], 1'b1};
        fmc_sgmii_switch dut (
            .clk(clk), .rst_n(fabric_reset[2]), .port_up(fabric_up), .mac_reset_n(mac_reset),
            .rx_data(rx_data), .rx_valid(rx_valid), .rx_sof(rx_sof), .rx_last(rx_last),
            .rx_error(rx_error), .tx_data(tx_data), .tx_valid(tx_valid), .tx_last(tx_last),
            .tx_ready(tx_ready), .rx_drops(rx_drops), .tx_frames(tx_frames)
        );
    end else begin : gen_endpoints
        assign tx_data = 0;
        assign tx_valid = 0;
        assign tx_last = 0;
        assign rx_drops = 0;
        assign tx_frames = 0;
    end endgenerate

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

    // Peer byte streams, one per port, each on its own clock.
    reg [31:0] incoming = 0;
    reg [3:0] incoming_dv = 0;
    reg peer_clk0 = 0, peer_clk1 = 0, peer_clk2 = 0, peer_clk3 = 0;
    always #4 peer_clk0 = !peer_clk0;
    initial begin
        #1.3; forever #4 peer_clk1 = !peer_clk1;
    end
    initial begin
        #2.6; forever #4 peer_clk2 = !peer_clk2;
    end
    initial begin
        #3.7; forever #4 peer_clk3 = !peer_clk3;
    end
    wire [3:0] peer_clk = {peer_clk3, peer_clk2, peer_clk1, peer_clk0};

    // Wait for a peer clock edge, then 1 ns for the TX launch. An event
    // control on a variable bit select is not reliable in every simulator.
    task automatic peer_edge;
        input integer port;
        begin
            case (port)
                0: @(posedge peer_clk0);
                1: @(posedge peer_clk1);
                2: @(posedge peer_clk2);
                default: @(posedge peer_clk3);
            endcase
            #1;
        end
    endtask

    genvar port;
    generate for (port = 0; port < 4; port = port + 1) begin : gen_port
        wire mdc, mdio_o, mdio_oe, phy_data, phy_reset_n, loopback;
        wire [3:0] txd;
        wire tx_ctl, txc;
        wire [159:0] link_probe;
        wire [127:0] phy_probe;

        // Loopback returns the edge-aligned TX bus center-aligned, as the
        // PHY's TX sampling and RXC delays do. A peer launches each nibble
        // on its own clock and delays RXC by a quarter period.
        reg [3:0] peer_rxd = 0;
        reg [7:0] peer_byte = 0;
        reg peer_rx_ctl = 0;
        always @(posedge peer_clk[port]) begin
            peer_byte <= incoming[8*port +: 8];
            peer_rxd <= incoming[8*port +: 4];
            peer_rx_ctl <= incoming_dv[port];
        end
        always @(negedge peer_clk[port]) peer_rxd <= peer_byte[7:4];
        wire [3:0] loop_rxd;
        wire loop_rx_ctl, loop_rxc, peer_rxc;
        assign #1 loop_rxd = txd;
        assign #1 loop_rx_ctl = tx_ctl;
        assign #3 loop_rxc = txc;
        assign #2 peer_rxc = peer_clk[port];
        wire [3:0] rxd = loopback ? loop_rxd : peer_rxd;
        wire rx_ctl = loopback ? loop_rx_ctl : peer_rx_ctl;
        wire rxc = loopback ? loop_rxc : peer_rxc;

        // As on the board, P1 and P3 PHYs leave RXC edge-aligned.
        localparam RX_CLOCK_DELAY = port % 2 == 0;
        fmc_rgmii_phy_model #(.MAC_SETTINGS(RX_CLOCK_DELAY ? 16'h0070 : 16'h0050)) phy (
            .mdc(mdc), .mdio_o(mdio_o), .mdio_oe(mdio_oe), .phy_reset_n(phy_reset_n),
            .copper_link(copper_link[port]), .phy_data(phy_data), .loopback(loopback)
        );

        fmc_rgmii_mac_lane #(
            .MAC_ADDR(FIRST_MAC + port), .IP_ADDR(FIRST_IP + port),
            .SWITCH_PORT(SWITCH), .PHY_RX_CLOCK_DELAY(RX_CLOCK_DELAY),
            .MGMT_CLK_HZ(1_000_000)
        ) lane (
            .clk(clk), .clk_mgmt(clk_mgmt), .mgmt_rst_n(mgmt_rst_n),
            .delay_ready(1'b1), .loop_request(loop_request),
            .clk_rx(rxc), .rgmii_rxd(rxd), .rgmii_rx_ctl(rx_ctl),
            .rgmii_txd(txd), .rgmii_tx_ctl(tx_ctl), .rgmii_txc(txc),
            .phy_reset_n(phy_reset_n), .mdc(mdc),
            .mdio_i(mdio_oe ? mdio_o : phy_data), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
            .traffic_ready(ready[port]), .lane_fault(fault[port]),
            .copper_ready(), .phy_configured(configured[port]), .phy_fault(), .rx_clock_seen(),
            .phy_probe(phy_probe), .link_probe(link_probe),
            .switch_up(fabric_up[port]), .mac_reset_n(mac_reset[port]),
            .switch_tx_data(tx_data[8*port +: 8]), .switch_tx_valid(tx_valid[port]),
            .switch_tx_last(tx_last[port]), .switch_tx_ready(tx_ready[port]),
            .switch_rx_data(rx_data[8*port +: 8]), .switch_rx_valid(rx_valid[port]),
            .switch_rx_sof(rx_sof[port]), .switch_rx_last(rx_last[port]),
            .switch_rx_error(rx_error[port]),
            .switch_rx_drops(rx_drops[32*port +: 32]), .switch_tx_count(tx_frames[32*port +: 23]),
            .csr_araddr(lane_araddr), .csr_arvalid(lane_arvalid[port]),
            .csr_arready(lane_arready[port]), .csr_rdata(lane_rdata[32*port +: 32]),
            .csr_rresp(lane_rresp[2*port +: 2]), .csr_rvalid(lane_rvalid[port]),
            .csr_rready(lane_rready[port])
        );
        defparam lane.u_phy.RESET_CYCLES = 20;
        defparam lane.u_phy.SETTLE_CYCLES = 20;
        defparam lane.u_phy.POLL_CYCLES = 40;
        defparam lane.u_phy.MDIO_TIMEOUT_CYCLES = 500;
        defparam lane.u_phy.SOFT_RESET_TIMEOUT_CYCLES = 60;
        defparam lane.u_demo.gen_loop.u_test.FRAME_COUNT = 4;
        defparam lane.u_demo.gen_loop.u_test.TIMEOUT_CYCLES = 20_000;
        defparam lane.u_demo.gen_loop.u_test.QUIET_CYCLES = 20;
        assign loop_done[port] = link_probe[118];
        assign loop_failed[port] = link_probe[119];
        assign phy_loop[port] = phy_probe[4];

        always @(negedge mac_reset[port])
            if (mgmt_rst_n && $time % 8 != 4)
                $fatal(1, "P%0d MAC reset asserted between fabric clock edges", port);

        // Decode the FPGA's DDR TX bus at the PHY's delayed sampling edges.
        wire #2 tx_sample = txc;
        reg [3:0] low_nibble;
        reg tx_en_low;
        reg [7:0] tx_byte;
        reg tx_en = 0, tx_err = 0;
        always @(posedge tx_sample) begin
            low_nibble <= txd;
            tx_en_low <= tx_ctl;
        end
        always @(negedge tx_sample) begin
            tx_byte <= {txd, low_nibble};
            tx_en <= tx_en_low;
            tx_err <= tx_en_low ^ tx_ctl;
        end

        integer offset = 0, gap = 0, i;
        reg [7:0] frame [0:1529];
        reg [7:0] frames = 0;
        reg [31:0] fcs;
        reg [47:0] dst, src;
        reg [7:0] seq = 0;
        localparam [7:0] PARTNER = port ^ 1;
        reg [3:0] broadcast_sources = 0;
        integer source_port;
        assign wire_frames[8*port +: 8] = frames;
        assign last_dst[48*port +: 48] = dst;
        assign last_src[48*port +: 48] = src;
        always @(posedge tx_sample) if (monitor_frames) begin
            if (tx_en && tx_err) $fatal(1, "P%0d raised TX_ER", port);
            if (tx_en) begin
                if (offset == 0 && frames != 0 && gap < 12)
                    $fatal(1, "P%0d interframe gap was only %0d bytes", port, gap);
                if (offset >= 1530) $fatal(1, "P%0d oversized wire frame", port);
                frame[offset] = tx_byte;
                offset = offset + 1;
            end else if (offset != 0) begin
                if (offset < 72 || frame[7] !== 8'hd5)
                    $fatal(1, "P%0d unexpected frame length %0d or bad SFD", port, offset);
                fcs = 32'hffffffff;
                for (i = 8; i < offset-4; i = i + 1) fcs = crc_byte(fcs, frame[i]);
                if ({frame[offset-1], frame[offset-2], frame[offset-3], frame[offset-4]} !== ~fcs)
                    $fatal(1, "P%0d frame FCS mismatch", port);
                dst = {frame[8], frame[9], frame[10], frame[11], frame[12], frame[13]};
                src = {frame[14], frame[15], frame[16], frame[17], frame[18], frame[19]};
                if (check_arp) begin
                    // ARP reply: the port's own MAC and IP answer the host.
                    if (dst !== HOST_MAC || src !== FIRST_MAC + port ||
                        {frame[20], frame[21]} !== 16'h0806 || {frame[28], frame[29]} !== 16'h0002 ||
                        {frame[30], frame[31], frame[32], frame[33], frame[34], frame[35]} !== FIRST_MAC + port ||
                        {frame[36], frame[37], frame[38], frame[39]} !== FIRST_IP + port ||
                        {frame[46], frame[47], frame[48], frame[49]} !== HOST_IP)
                        $fatal(1, "P%0d sent a wrong ARP reply", port);
                end
                if (check_broadcast) begin
                    if (dst !== 48'hffffffffffff || src < HOST_MAC || src >= HOST_MAC+48'd4 || offset != 72)
                        $fatal(1, "P%0d received an unexpected broadcast frame", port);
                    source_port = src - HOST_MAC;
                    if (source_port == port || broadcast_sources[source_port])
                        $fatal(1, "P%0d received a reflected or duplicate broadcast from P%0d", port, source_port);
                    broadcast_sources[source_port] = 1;
                end
                if (check_unicast) begin
                    if (dst !== HOST_MAC + port || src !== HOST_MAC + PARTNER)
                        $fatal(1, "P%0d unexpected unicast DA or SA at sequence %0d", port, seq);
                    if (offset != (port == 2 ? 1530 : (port == 3 ? 1526 : 72)))
                        $fatal(1, "P%0d unicast length %0d at sequence %0d", port, offset, seq);
                    for (i = 14; i < offset-12; i = i + 1)
                        if (frame[i+8] !== (i[7:0] ^ PARTNER ^ seq))
                            $fatal(1, "P%0d payload mismatch at sequence %0d byte %0d", port, seq, i);
                    seq = seq + 1'b1;
                end
                frames = frames + 1'b1;
                offset = 0;
                gap = 1;
            end else gap = gap + 1;
        end
    end endgenerate

    // Send one frame from a port's peer. The payload depends on the port and
    // sequence; length 1518 carries a VLAN tag. arp_ip != 0 sends an ARP
    // request for that address instead.
    task automatic send_frame;
        input integer port;
        input [47:0] dst;
        input integer length;
        input corrupt;
        input [7:0] seq;
        input [31:0] arp_ip;
        reg [47:0] src;
        reg [31:0] fcs;
        reg [7:0] data;
        reg [7:0] arp [0:41];
        integer i;
        begin
            src = HOST_MAC + (arp_ip != 0 ? 0 : port);
            {arp[0], arp[1], arp[2], arp[3], arp[4], arp[5]} = dst;
            {arp[6], arp[7], arp[8], arp[9], arp[10], arp[11]} = src;
            {arp[12], arp[13], arp[14], arp[15], arp[16], arp[17]} = 48'h0806_0001_0800;
            {arp[18], arp[19], arp[20], arp[21]} = 32'h0604_0001;
            {arp[22], arp[23], arp[24], arp[25], arp[26], arp[27]} = src;
            {arp[28], arp[29], arp[30], arp[31]} = HOST_IP;
            {arp[32], arp[33], arp[34], arp[35], arp[36], arp[37]} = 48'd0;
            {arp[38], arp[39], arp[40], arp[41]} = arp_ip;
            fcs = 32'hffffffff;
            peer_edge(port);
            incoming_dv[port] = 1;
            for (i = 0; i < 7; i = i + 1) begin
                incoming[8*port +: 8] = 8'h55;
                peer_edge(port);
            end
            incoming[8*port +: 8] = 8'hd5;
            peer_edge(port);
            for (i = 0; i < length; i = i + 1) begin
                if (arp_ip != 0) data = i < 42 ? arp[i] : 8'd0;
                else if (i < 6) data = dst[8*(5-i) +: 8];
                else if (i < 12) data = src[8*(11-i) +: 8];
                else if (length == 1518 && i == 12) data = 8'h81;
                else if (length == 1518 && i == 13) data = 8'h00;
                else data = i[7:0] ^ port[7:0] ^ seq;
                incoming[8*port +: 8] = data;
                fcs = crc_byte(fcs, data);
                peer_edge(port);
            end
            fcs = ~fcs ^ {31'd0, corrupt};
            for (i = 0; i < 4; i = i + 1) begin
                incoming[8*port +: 8] = fcs[8*i +: 8];
                peer_edge(port);
            end
            incoming_dv[port] = 0;
            repeat (12) peer_edge(port);
        end
    endtask

    task automatic stream_pair;
        input integer port, length;
        input [47:0] dst;
        integer seq;
        begin
            for (seq = 0; seq < 3; seq = seq + 1)
                send_frame(port, dst, length, 0, seq[7:0], 0);
        end
    endtask

    task wait_mgmt;
        input integer cycles;
        begin
            repeat (cycles) @(negedge clk_mgmt);
        end
    endtask

    // One read through the mux, as the bridge issues it. Handshakes are
    // sampled at the clock edge, before that edge's register updates.
    task csr_read;
        input [31:0] address;
        output [31:0] data;
        output [1:0] resp;
        integer cycles;
        begin
            @(negedge clk);
            csr_araddr = address;
            csr_arvalid = 1;
            cycles = 0;
            @(posedge clk);
            while (!csr_arready) begin
                cycles = cycles + 1;
                if (cycles > 100) $fatal(1, "CSR read of 0x%0h: no ARREADY", address);
                @(posedge clk);
            end
            @(negedge clk);
            csr_arvalid = 0;
            csr_rready = 1;
            @(posedge clk);
            while (!csr_rvalid) begin
                cycles = cycles + 1;
                if (cycles > 100) $fatal(1, "CSR read of 0x%0h: no RVALID", address);
                @(posedge clk);
            end
            data = csr_rdata;
            resp = csr_rresp;
            @(negedge clk);
            csr_rready = 0;
        end
    endtask

    task csr_expect;
        input [31:0] address, data;
        input [1:0] resp;
        reg [31:0] got;
        reg [1:0] got_resp;
        begin
            csr_read(address, got, got_resp);
            if (got !== data || got_resp !== resp)
                $fatal(1, "CSR 0x%0h read 0x%h resp %0d, expected 0x%h resp %0d",
                       address, got, got_resp, data, resp);
        end
    endtask

    // A write must be refused without reaching any MAC.
    task csr_write_refused;
        integer cycles;
        begin
            @(negedge clk);
            csr_awvalid = 1;
            csr_wvalid = 1;
            csr_bready = 1;
            cycles = 0;
            @(posedge clk);
            while (!(csr_bvalid && csr_bresp == 2'b10)) begin
                if (csr_awready) csr_awvalid <= 0;
                if (csr_wready) csr_wvalid <= 0;
                cycles = cycles + 1;
                if (cycles > 100) $fatal(1, "CSR write got no SLVERR response");
                @(posedge clk);
            end
            @(negedge clk);
            csr_awvalid = 0;
            csr_wvalid = 0;
            csr_bready = 0;
        end
    endtask

    // Each port answers at its own offset with its own MAC address and no
    // RX errors; a write and an address past the four ports get SLVERR.
    task check_csr_ports;
        input [31:0] port0_rx_bad;
        integer p;
        begin
            for (p = 0; p < 4; p = p + 1) begin
                csr_expect(32'h100*p + 32'h00, {8'h00, 8'h02, 16'h454d}, 2'b00);
                csr_expect(32'h100*p + 32'h0c, FIRST_MAC[31:0] + p, 2'b00);
                csr_expect(32'h100*p + 32'h10, {16'd0, FIRST_MAC[47:32]}, 2'b00);
                csr_expect(32'h100*p + 32'h38, p == 0 ? port0_rx_bad : 32'd0, 2'b00);
            end
            csr_expect(32'h400, 32'hdeadbeef, 2'b10);
            csr_write_refused;
            csr_expect(32'h0c, FIRST_MAC[31:0], 2'b00);
        end
    endtask

    reg [31:0] tx_before_flap;
    integer i_port;
    initial begin
        wait_mgmt(5);
        mgmt_rst_n = 1;
        // All four PHYs enter loopback with no cable. No loop frame may
        // reach the switch, and each port must pass its own test.
        wait (&loop_done);
        if (loop_failed !== 0 || phy_loop !== 4'hf)
            $fatal(1, "Per-port PHY loopback failed: done=%b failed=%b", loop_done, loop_failed);
        if (SWITCH && (fabric_up !== 0 || tx_frames !== 0))
            $fatal(1, "Cable-free loopback was not isolated from forwarding");

        @(negedge clk_mgmt) loop_request = 0;
        wait (configured !== 4'hf);
        wait (&configured);
        if (phy_loop !== 0) $fatal(1, "PHYs did not leave loopback");
        @(negedge clk_mgmt) copper_link = 4'hf;
        wait (SWITCH ? &fabric_up : &ready);
        @(negedge clk);
        monitor_frames = 1;

        if (!SWITCH) begin
            check_arp = 1;
            fork
                send_frame(0, 48'hffffffffffff, 60, 0, 0, FIRST_IP);
                send_frame(1, 48'hffffffffffff, 60, 0, 0, FIRST_IP + 1);
                send_frame(2, 48'hffffffffffff, 60, 0, 0, FIRST_IP + 2);
                send_frame(3, 48'hffffffffffff, 60, 0, 0, FIRST_IP + 3);
            join
            wait (wire_frames == 32'h01010101);
            // A request for another port's address gets no answer.
            send_frame(0, 48'hffffffffffff, 60, 0, 0, FIRST_IP + 1);
            repeat (2000) @(negedge clk);
            if (wire_frames !== 32'h01010101 || fault !== 0)
                $fatal(1, "A port answered for another port's address or faulted");
            check_csr_ports(0);
            for (i_port = 0; i_port < 4; i_port = i_port + 1)
                csr_expect(32'h100*i_port + 32'h40, FIRST_IP + i_port, 2'b00);
            $display("PASS: four RGMII lanes, own MDIO and loopback, per-port MAC and IP, CSR reads");
        end else begin
            check_broadcast = 1;
            fork
                send_frame(0, 48'hffffffffffff, 60, 0, 0, 0);
                send_frame(1, 48'hffffffffffff, 60, 0, 0, 0);
                send_frame(2, 48'hffffffffffff, 60, 0, 0, 0);
                send_frame(3, 48'hffffffffffff, 60, 0, 0, 0);
            join
            wait (wire_frames == 32'h03030303);
            @(negedge clk);
            check_broadcast = 0;
            check_unicast = 1;
            fork
                stream_pair(0, 60,   HOST_MAC+48'd1);
                stream_pair(1, 60,   HOST_MAC);
                stream_pair(2, 1514, HOST_MAC+48'd3);
                stream_pair(3, 1518, HOST_MAC+48'd2);
            join
            wait (wire_frames == 32'h06060606);
            if (last_dst !== {HOST_MAC+48'd3, HOST_MAC+48'd2, HOST_MAC+48'd1, HOST_MAC} ||
                last_src !== {HOST_MAC+48'd2, HOST_MAC+48'd3, HOST_MAC, HOST_MAC+48'd1})
                $fatal(1, "Forwarding changed Ethernet addresses");
            send_frame(0, HOST_MAC+48'd1, 60, 1, 0, 0);
            repeat (1000) @(negedge clk);
            if (wire_frames !== 32'h06060606 || fault !== 0)
                $fatal(1, "A corrupt frame was forwarded or a port faulted");
            // The MAC counted the corrupt frame on P0 alone.
            check_csr_ports(1);

            // Copper link loss on P1 resets only P1. The others keep forwarding.
            @(negedge clk_mgmt) copper_link[1] = 0;
            wait (!mac_reset[1]);
            @(negedge clk);
            if (fabric_up !== 4'b1101)
                $fatal(1, "P1 link loss disturbed another port: up=%b reset=%b", fabric_up, mac_reset);
            // A port held in reset answers SLVERR; its neighbours still read.
            csr_expect(32'h100, 32'hdeadbeef, 2'b10);
            csr_expect(32'h20c, FIRST_MAC[31:0] + 2, 2'b00);
            check_unicast = 0;
            tx_before_flap = tx_frames[95:64];
            send_frame(3, HOST_MAC+48'd2, 60, 0, 0, 0);
            wait (wire_frames[23:16] == 8'h07);
            @(negedge clk_mgmt) copper_link[1] = 1;
            wait (&fabric_up);
            // Link loss aged out P1's address. Relearn it before unicasting.
            send_frame(1, HOST_MAC, 60, 0, 0, 0);
            wait (wire_frames[7:0] == 8'h07);
            send_frame(0, HOST_MAC+48'd1, 60, 0, 0, 0);
            wait (wire_frames[15:8] == 8'h07);
            repeat (1000) @(negedge clk);
            if (wire_frames !== 32'h06070707)
                $fatal(1, "Unexpected forwarding after P1 recovered: %h", wire_frames);
            $display("PASS: four RGMII lanes, loopback isolation, forwarding, FCS drop, link loss, CSR reads");
        end
        $display("ALL TESTS PASSED");
        $finish;
    end
    initial begin
        #2_000_000;
        $fatal(1, "Four-port RGMII test timed out, frames=%h ready=%b fault=%b loop=%b/%b",
               wire_frames, ready, fault, loop_done, loop_failed);
    end
endmodule
