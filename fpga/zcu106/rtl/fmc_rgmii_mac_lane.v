// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// One Opsero OP031/OP041 RGMII port: its own MDIO bus and Marvell PHY
// setup, MAC reset sequencing, and a demo endpoint or learning-switch port.
// The top supplies the delayed RX pins, the buffered RXC, and the pads.

module fmc_rgmii_mac_lane #(
    parameter [47:0] MAC_ADDR = 48'h02_00_00_00_00_01,
    parameter [31:0] IP_ADDR = 32'hc0_a8_89_c8,
    parameter SWITCH_PORT = 0,
    parameter PHY_RX_CLOCK_DELAY = 1,   // 0: the top delays an edge-aligned RXC
    parameter [31:0] MGMT_CLK_HZ = 50_000_000
) (
    input  wire         clk,            // 125 MHz MAC, demo, and TXC clock
    input  wire         clk_mgmt,       // free-running PHY management clock
    input  wire         mgmt_rst_n,
    input  wire         delay_ready,    // IDELAYCTRL ready, synchronized to clk_mgmt
    input  wire         loop_request,   // synchronized to clk_mgmt
    input  wire         clk_rx,
    input  wire [3:0]   rgmii_rxd,
    input  wire         rgmii_rx_ctl,
    output wire [3:0]   rgmii_txd,
    output wire         rgmii_tx_ctl, rgmii_txc,
    output wire         phy_reset_n,
    output wire         mdc,
    input  wire         mdio_i,
    output wire         mdio_o, mdio_oe,
    output wire         traffic_ready, lane_fault,
    output wire         copper_ready, phy_configured, phy_fault,
    output wire         rx_clock_seen,
    output wire [127:0] phy_probe,
    output wire [159:0] link_probe,
    output wire         switch_up, mac_reset_n,
    input  wire [7:0]   switch_tx_data,
    input  wire         switch_tx_valid, switch_tx_last,
    output wire         switch_tx_ready,
    output wire [7:0]   switch_rx_data,
    output wire         switch_rx_valid, switch_rx_sof, switch_rx_last, switch_rx_error,
    input  wire [31:0]  switch_rx_drops,
    input  wire [22:0]  switch_tx_count,
    // Read channel of the MAC CSRs, for the JTAG bridge in the top
    input  wire [7:0]   csr_araddr,
    input  wire         csr_arvalid,
    output wire         csr_arready,
    output wire [31:0]  csr_rdata,
    output wire [1:0]   csr_rresp,
    output wire         csr_rvalid,
    input  wire         csr_rready
);
    wire phy_loop_mode;
    wire [15:0] id1, id2, phy_status, basic_status, last_mdio;
    wire [4:0] phy_step;
    fmc_rgmii_phy #(.CLK_HZ(MGMT_CLK_HZ), .RX_CLOCK_DELAY(PHY_RX_CLOCK_DELAY)) u_phy (
        .clk(clk_mgmt), .rst_n(mgmt_rst_n), .loop_request(loop_request),
        .loop_mode(phy_loop_mode), .phy_reset_n(phy_reset_n), .configured(phy_configured),
        .copper_ready(copper_ready), .fault(phy_fault), .mdc(mdc),
        .mdio_i(mdio_i), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
        .phy_id1(id1), .phy_id2(id2), .phy_status(phy_status), .basic_status(basic_status),
        .last_read(last_mdio), .step(phy_step)
    );

    // Wait at least 64 management cycles after calibration before the MAC
    // leaves reset. Link loss or a mode change resets the port's frame state,
    // including the MAC RX domain, where the PHY clock can stop.
    reg [6:0] delay_ready_wait;
    always @(posedge clk_mgmt or negedge mgmt_rst_n)
        if (!mgmt_rst_n) delay_ready_wait <= 0;
        else if (!delay_ready) delay_ready_wait <= 0;
        else if (!delay_ready_wait[6]) delay_ready_wait <= delay_ready_wait + 1'b1;
    reg port_enabled;
    always @(posedge clk_mgmt or negedge mgmt_rst_n)
        if (!mgmt_rst_n) port_enabled <= 0;
        else port_enabled <= delay_ready && delay_ready_wait[6] &&
                             phy_configured && (phy_loop_mode || copper_ready);
    // The switch fabric samples this reset, so it changes only on clk edges.
    (* ASYNC_REG = "TRUE" *) reg [1:0] enable_sync = 2'b00;
    reg [1:0] mac_reset = 2'b00;
    always @(posedge clk) begin
        enable_sync <= {enable_sync[0], port_enabled};
        if (!enable_sync[1]) mac_reset <= 0;
        else mac_reset <= {mac_reset[0], 1'b1};
    end
    assign mac_reset_n = mac_reset[1];

    (* ASYNC_REG = "TRUE" *) reg [1:0] loop_mode_sync;
    always @(posedge clk)
        loop_mode_sync <= {loop_mode_sync[0], phy_loop_mode};
    wire loop_mode = loop_mode_sync[1];

    (* ASYNC_REG = "TRUE" *) reg [2:0] rx_reset;
    always @(posedge clk_rx or negedge mac_reset_n)
        if (!mac_reset_n) rx_reset <= 0;
        else rx_reset <= {rx_reset[1:0], 1'b1};
    (* ASYNC_REG = "TRUE" *) reg [1:0] rx_seen_sync;
    always @(posedge clk)
        rx_seen_sync <= {rx_seen_sync[0], rx_reset[2]};
    assign rx_clock_seen = rx_seen_sync[1];

    // Program the MAC address and the IP address, or the switch-port
    // receive filter, before admitting traffic. Advance only after B.
    reg [1:0] address_step;
    reg aw_pending, w_pending, address_ready, address_fault;
    wire [7:0] awaddr = address_step == 0 ? 8'h0c :
                        address_step == 1 ? 8'h10 : (SWITCH_PORT ? 8'h04 : 8'h40);
    wire [31:0] wdata = address_step == 0 ? MAC_ADDR[31:0] :
                        address_step == 1 ? {16'd0, MAC_ADDR[47:32]} :
                        (SWITCH_PORT ? 32'h27 : IP_ADDR);
    wire awready, wready, bvalid;
    wire [1:0] bresp;
    always @(posedge clk or negedge mac_reset_n) begin
        if (!mac_reset_n) begin
            address_step <= 0;
            aw_pending <= 1;
            w_pending <= 1;
            address_ready <= 0;
            address_fault <= 0;
        end else begin
            if (aw_pending && awready) aw_pending <= 0;
            if (w_pending && wready) w_pending <= 0;
            if (bvalid) begin
                if (bresp != 0) address_fault <= 1;
                else if (address_step == 2) address_ready <= 1;
                else begin
                    address_step <= address_step + 1'b1;
                    aw_pending <= 1;
                    w_pending <= 1;
                end
            end
        end
    end
    assign traffic_ready = mac_reset_n && address_ready && !address_fault;
    assign switch_up = traffic_ready && !loop_mode;

    wire loop_done, loop_failed;
    wire [31:0] loop_frames, blast_frames;
    zcu106_eth_demo #(
        .OUR_MAC(MAC_ADDR), .ENABLE_LOOP_TEST(1), .PHY_INTERFACE("RGMII"),
        .RAW_FRAME_PORT(SWITCH_PORT)
    ) u_demo (
        .clk(clk), .rst_n(mac_reset_n),
        .gmii_txd(), .gmii_tx_en(), .gmii_tx_er(),
        .gmii_rxd(8'd0), .gmii_rx_dv(1'b0), .gmii_rx_er(1'b0),
        .clk_125_90(clk), .rgmii_rxd(rgmii_rxd), .rgmii_rx_ctl(rgmii_rx_ctl), .rgmii_rxc(clk_rx),
        .rgmii_txd(rgmii_txd), .rgmii_tx_ctl(rgmii_tx_ctl), .rgmii_txc(rgmii_txc),
        .rx_frame(), .tx_frame(),
        .s_axi_awaddr(awaddr), .s_axi_awvalid(mac_reset_n && aw_pending), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hf), .s_axi_wvalid(mac_reset_n && w_pending),
        .s_axi_wready(wready), .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(csr_araddr), .s_axi_arvalid(csr_arvalid), .s_axi_arready(csr_arready),
        .s_axi_rdata(csr_rdata), .s_axi_rresp(csr_rresp), .s_axi_rvalid(csr_rvalid),
        .s_axi_rready(csr_rready),
        .blast_frames_clear(1'b0), .blast_frames(blast_frames),
        .loop_mode(loop_mode), .loop_start(traffic_ready),
        .loop_done(loop_done), .loop_failed(loop_failed), .loop_frames(loop_frames),
        .raw_tx_data(switch_tx_data), .raw_tx_valid(switch_tx_valid), .raw_tx_last(switch_tx_last),
        .raw_tx_ready(switch_tx_ready), .raw_rx_data(switch_rx_data), .raw_rx_valid(switch_rx_valid),
        .raw_rx_sof(switch_rx_sof), .raw_rx_last(switch_rx_last), .raw_rx_error(switch_rx_error)
    );

    assign lane_fault = address_fault || loop_failed || phy_fault;
    // Field positions match the single-port RGMII probes. Bit 120 reports
    // a failed address write; the switch image replaces the blast count with
    // its RX drops and adds the low bits of its TX frame count.
    assign phy_probe = {16'h1452, last_mdio, phy_status, basic_status, id2, id1,
                        19'd0, phy_step, 1'b0, delay_ready, phy_reset_n, phy_loop_mode,
                        phy_fault, phy_configured, copper_ready, 1'b0};
    assign link_probe = {SWITCH_PORT ? 16'h1483 : 16'h1453,
                         SWITCH_PORT ? switch_tx_count : 23'd0, address_fault,
                         loop_failed, loop_done, rx_clock_seen, traffic_ready,
                         2'd0, loop_mode, mac_reset_n,
                         loop_frames, SWITCH_PORT ? switch_rx_drops : blast_frames, 48'd0};
endmodule
