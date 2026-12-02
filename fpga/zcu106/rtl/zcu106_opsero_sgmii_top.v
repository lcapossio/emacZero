// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// ZCU106 HPC0, Ethernet FMC Max (OP080), port 0, 1000BASE-T full duplex.
// The PL user DIP0 selects cable-free PHY loopback.

module zcu106_opsero_sgmii_top (
    input  wire         USER_SI570_SYSCLK_P, USER_SI570_SYSCLK_N,
    input  wire         CPU_RESET,
    input  wire         DIP_LOOP,
    input  wire         FMC_REFCLK_P, FMC_REFCLK_N,
    input  wire         FMC_RX_P, FMC_RX_N,
    output wire         FMC_TX_P, FMC_TX_N,
    input  wire [1:0]   FMC_POWER_GOOD,
    output wire [3:0]   FMC_PHY_RESET_N,
    output wire         FMC_MDC,
    inout  wire         FMC_MDIO,
    output wire [7:0]   LED
);
    wire clk_300, clk_50;
    IBUFDS u_sysclk (.I(USER_SI570_SYSCLK_P), .IB(USER_SI570_SYSCLK_N), .O(clk_300));
    BUFGCE_DIV #(.BUFGCE_DIVIDE(6)) u_clk50 (.I(clk_300), .CE(1'b1), .CLR(1'b0), .O(clk_50));

    (* ASYNC_REG = "TRUE" *) reg [2:0] reset50 = 3'b000;
    always @(posedge clk_50 or posedge CPU_RESET)
        if (CPU_RESET) reset50 <= 0;
        else reset50 <= {reset50[1:0], 1'b1};
    wire rst50_n = reset50[2];

    (* ASYNC_REG = "TRUE" *) reg [2:0] inputs_meta, inputs_sync;
    always @(posedge clk_50) begin
        inputs_meta <= {DIP_LOOP, FMC_POWER_GOOD};
        inputs_sync <= inputs_meta;
    end
    wire [1:0] power_good = inputs_sync[1:0];
    wire loop_request = inputs_sync[2];

    wire phy_reset_n, phy_configured, phy_fault, copper_ready, phy_loop_mode;
    reg phy_fault_probe;
    always @(posedge clk_50) phy_fault_probe <= phy_fault;
    wire mdio_i, mdio_o, mdio_oe;
    wire [15:0] phy_id1, phy_id2, phy_status, basic_status, phy_last_read;
    wire [3:0] phy_step;
    assign FMC_PHY_RESET_N = {3'b000, phy_reset_n};
    IOBUF u_mdio_pad (.I(mdio_o), .T(!mdio_oe), .O(mdio_i), .IO(FMC_MDIO));
    fmc_sgmii_phy u_phy (
        .clk(clk_50), .rst_n(rst50_n), .power_good(&power_good), .loop_request(loop_request),
        .loop_mode(phy_loop_mode), .phy_reset_n(phy_reset_n), .configured(phy_configured),
        .copper_ready(copper_ready), .fault(phy_fault), .mdc(FMC_MDC),
        .mdio_i(mdio_i), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
        .phy_id1(phy_id1), .phy_id2(phy_id2), .phy_status(phy_status),
        .basic_status(basic_status), .last_read(phy_last_read), .step(phy_step)
    );

    wire clk_gmii, pcs_resetdone, pcs_clk_en, pcs_isolate;
    wire [15:0] pcs_status;
    wire [7:0] mac_txd, pcs_rxd;
    wire mac_tx_en, mac_tx_er, pcs_rx_dv, pcs_rx_er;
    wire enable_tx, enable_rx, traffic_ready, ce_fault, loop_mode;
    wire pcs_reset = !phy_configured;
    pcs_opsero_sgmii u_pcs (
        .gtrefclk_p(FMC_REFCLK_P), .gtrefclk_n(FMC_REFCLK_N), .gtrefclk_out(),
        .txp(FMC_TX_P), .txn(FMC_TX_N), .rxp(FMC_RX_P), .rxn(FMC_RX_N),
        .independent_clock_bufg(clk_50),
        .userclk_out(), .userclk2_out(clk_gmii), .rxuserclk_out(), .rxuserclk2_out(),
        .gtpowergood(), .resetdone(pcs_resetdone), .pma_reset_out(), .mmcm_locked_out(),
        .sgmii_clk_r(), .sgmii_clk_f(), .sgmii_clk_en(pcs_clk_en),
        .gmii_txd(enable_tx ? mac_txd : 8'd0),
        .gmii_tx_en(enable_tx && mac_tx_en), .gmii_tx_er(enable_tx && mac_tx_er),
        .gmii_rxd(pcs_rxd), .gmii_rx_dv(pcs_rx_dv), .gmii_rx_er(pcs_rx_er),
        .gmii_isolate(pcs_isolate),
        // Normal SGMII in-band AN. Loopback forces 1G at both ends.
        .configuration_vector({!loop_mode, 4'b0000}),
        .an_interrupt(), .an_adv_config_vector(16'h0001), .an_restart_config(1'b0),
        .speed_is_10_100(1'b0), .speed_is_100(1'b0),
        .status_vector(pcs_status), .reset(pcs_reset), .signal_detect(1'b1)
    );

    wire gmii_reset = pcs_reset || !pcs_resetdone;
    (* ASYNC_REG = "TRUE" *) reg [2:0] reset_gmii;
    always @(posedge clk_gmii or posedge gmii_reset)
        if (gmii_reset) reset_gmii <= 0;
        else reset_gmii <= {reset_gmii[1:0], 1'b1};
    wire rst_gmii_n = reset_gmii[2];

    // The mode is stable long before PHY initialization releases PCS reset.
    // Synchronize it to the PCS clock for both in-band AN and the MAC gate.
    (* ASYNC_REG = "TRUE" *) reg [1:0] link_meta, link_sync;
    always @(posedge clk_gmii) begin
        link_meta <= {phy_loop_mode, copper_ready};
        link_sync <= link_meta;
    end
    assign loop_mode = link_sync[1];

    fmc_sgmii_link_gate u_gate (
        .clk(clk_gmii), .rst_n(rst_gmii_n), .loop_mode(loop_mode),
        .copper_ready(link_sync[0]), .pcs_status(pcs_status), .pcs_isolate(pcs_isolate),
        .pcs_clk_en(pcs_clk_en), .tx_active(mac_tx_en || mac_tx_er),
        .rx_active(pcs_rx_dv || pcs_rx_er),
        .enable_tx(enable_tx), .enable_rx(enable_rx),
        .traffic_ready(traffic_ready), .ce_fault(ce_fault)
    );

    wire [31:0] awaddr, araddr, wdata, rdata;
    wire [3:0] wstrb;
    wire [1:0] bresp, rresp;
    wire awvalid, awready, wvalid, wready, bvalid, bready;
    wire arvalid, arready, rvalid, rready;
    fcapz_ejtagaxi_xilinxus #(.ADDR_W(32), .DATA_W(32), .CHAIN(4)) u_jtag_axi (
        .axi_clk(clk_gmii), .axi_rst(!rst_gmii_n),
        .m_axi_awaddr(awaddr), .m_axi_awlen(), .m_axi_awsize(), .m_axi_awburst(),
        .m_axi_awvalid(awvalid), .m_axi_awready(awready), .m_axi_awprot(),
        .m_axi_wdata(wdata), .m_axi_wstrb(wstrb), .m_axi_wvalid(wvalid),
        .m_axi_wready(wready), .m_axi_wlast(),
        .m_axi_bresp(bresp), .m_axi_bvalid(bvalid), .m_axi_bready(bready),
        .m_axi_araddr(araddr), .m_axi_arlen(), .m_axi_arsize(), .m_axi_arburst(),
        .m_axi_arvalid(arvalid), .m_axi_arready(arready), .m_axi_arprot(),
        .m_axi_rdata(rdata), .m_axi_rresp(rresp), .m_axi_rvalid(rvalid),
        .m_axi_rlast(1'b1), .m_axi_rready(rready),
        .debug_tck(), .debug_tck_edge(), .debug_axi(), .debug_axi_edge()
    );

    wire loop_done, loop_failed;
    wire [31:0] loop_frames, blast_frames;
    zcu106_eth_demo #(.ENABLE_LOOP_TEST(1)) u_demo (
        .clk(clk_gmii), .rst_n(rst_gmii_n),
        .gmii_txd(mac_txd), .gmii_tx_en(mac_tx_en), .gmii_tx_er(mac_tx_er),
        .gmii_rxd(pcs_rxd), .gmii_rx_dv(enable_rx && pcs_rx_dv),
        .gmii_rx_er(enable_rx && pcs_rx_er), .rx_frame(), .tx_frame(),
        .s_axi_awaddr(awaddr[7:0]), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr[7:0]), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .blast_frames_clear(1'b0), .blast_frames(blast_frames),
        .loop_mode(loop_mode), .loop_start(traffic_ready),
        .loop_done(loop_done), .loop_failed(loop_failed), .loop_frames(loop_frames)
    );

    reg [31:0] rx_error_cycles;
    always @(posedge clk_gmii or negedge rst_gmii_n)
        if (!rst_gmii_n) rx_error_cycles <= 0;
        else if (pcs_rx_er && enable_rx) rx_error_cycles <= rx_error_cycles + 1;

    // Capture the read-only probes while traffic is idle. USER2 can be
    // inspected even if the GMII clock or GT is down.
    fcapz_eio_xilinxus #(.IN_W(128), .OUT_W(1), .CHAIN(2)) u_phy_eio (
        .probe_in({16'h1062, phy_last_read, phy_status, basic_status, phy_id2, phy_id1,
                   20'd0, phy_step, power_good, phy_reset_n, phy_loop_mode,
                   phy_fault_probe, phy_configured, copper_ready, 1'b0}),
        .probe_out()
    );
    fcapz_eio_xilinxus #(.IN_W(160), .OUT_W(1), .CHAIN(3)) u_link_eio (
        .probe_in({16'h1063, 24'd0, loop_failed, loop_done, ce_fault, traffic_ready,
                   pcs_isolate, pcs_clk_en, loop_mode, rst_gmii_n,
                   loop_frames, blast_frames, rx_error_cycles, pcs_status}),
        .probe_out()
    );

    assign LED = {ce_fault, loop_failed, loop_done, traffic_ready,
                  rst_gmii_n, phy_fault, phy_configured, &power_good};
endmodule
