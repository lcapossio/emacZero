// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// HPC0 port 0 of the 1.8 V Opsero OP031/OP041. DIP0 selects PHY loopback.

module zcu106_opsero_rgmii_top (
    input  wire       USER_SI570_SYSCLK_P, USER_SI570_SYSCLK_N,
    input  wire       CPU_RESET, DIP_LOOP,
    input  wire [3:0] RGMII_RXD,
    input  wire       RGMII_RX_CTL, RGMII_RXC,
    output wire [3:0] RGMII_TXD,
    output wire       RGMII_TX_CTL, RGMII_TXC,
    output wire [3:0] FMC_PHY_RESET_N,
    output wire       FMC_MDC,
    inout  wire       FMC_MDIO,
    output wire [7:0] LED
);
    wire clk_in, clk_feedback, clk_feedback_buf, clocks_locked;
    wire clk_125_raw, clk_50_raw, clk_delay_ref_raw;
    wire clk_125, clk_50, clk_rx, clk_delay_ref;
    IBUFDS u_sysclk (.I(USER_SI570_SYSCLK_P), .IB(USER_SI570_SYSCLK_N), .O(clk_in));

    // 300 MHz / 3 * 10 = 1 GHz VCO. The PHY delays its TX sampling clock.
    MMCME4_BASE #(
        .CLKIN1_PERIOD(3.333), .DIVCLK_DIVIDE(3), .CLKFBOUT_MULT_F(10.0),
        .CLKOUT0_DIVIDE_F(8.0), .CLKOUT1_DIVIDE(20), .CLKOUT2_DIVIDE(2)
    ) u_mmcm (
        .CLKIN1(clk_in), .CLKFBIN(clk_feedback_buf), .CLKFBOUT(clk_feedback),
        .CLKOUT0(clk_125_raw), .CLKOUT1(clk_50_raw), .CLKOUT2(clk_delay_ref_raw),
        .LOCKED(clocks_locked), .PWRDWN(1'b0), .RST(CPU_RESET)
    );
    BUFG u_feedback (.I(clk_feedback), .O(clk_feedback_buf));
    BUFG u_clk125 (.I(clk_125_raw), .O(clk_125));
    BUFG u_clk50 (.I(clk_50_raw), .O(clk_50));
    BUFG u_rxc (.I(RGMII_RXC), .O(clk_rx));
    BUFG u_delay_ref (.I(clk_delay_ref_raw), .O(clk_delay_ref));

    wire reset_request = CPU_RESET || !clocks_locked;
    (* ASYNC_REG = "TRUE" *) reg [2:0] reset50 = 3'b000;
    always @(posedge clk_50 or posedge reset_request)
        if (reset_request) reset50 <= 0;
        else reset50 <= {reset50[1:0], 1'b1};
    wire rst50_n = reset50[2];

    // Match the RX data paths to the dedicated RXC clock insertion delay.
    // The 88E151x still supplies the center-aligned sampling clock.
    wire rx_delay_ready;
    wire [4:0] rx_pins = {RGMII_RX_CTL, RGMII_RXD};
    wire [4:0] rx_delayed;
    // UG571 releases the delay cells before the calibration controller.
    (* ASYNC_REG = "TRUE" *) reg [1:0] delay_ctrl_reset_sync;
    always @(posedge clk_delay_ref or negedge rst50_n)
        if (!rst50_n) delay_ctrl_reset_sync <= 0;
        else delay_ctrl_reset_sync <= {delay_ctrl_reset_sync[0], 1'b1};
    (* IODELAY_GROUP = "FMC_RGMII_RX" *)
    IDELAYCTRL #(.SIM_DEVICE("ULTRASCALE")) u_rx_delay_ctrl (
        .REFCLK(clk_delay_ref), .RST(!delay_ctrl_reset_sync[1]), .RDY(rx_delay_ready)
    );
    genvar rx_lane;
    generate
        for (rx_lane = 0; rx_lane < 5; rx_lane = rx_lane + 1) begin : gen_rx_delay
            (* IODELAY_GROUP = "FMC_RGMII_RX" *)
            IDELAYE3 #(
                .DELAY_FORMAT("TIME"), .DELAY_TYPE("FIXED"), .DELAY_SRC("IDATAIN"),
                .DELAY_VALUE(1100), .REFCLK_FREQUENCY(500.0), .SIM_DEVICE("ULTRASCALE_PLUS")
            ) u_delay (
                .IDATAIN(rx_pins[rx_lane]), .DATAIN(1'b0), .DATAOUT(rx_delayed[rx_lane]),
                .CASC_IN(1'b0), .CASC_RETURN(1'b0), .CASC_OUT(),
                .CE(1'b0), .CLK(clk_50), .INC(1'b0), .LOAD(1'b0),
                .CNTVALUEIN(9'd0), .CNTVALUEOUT(), .EN_VTC(1'b1), .RST(!rst50_n)
            );
        end
    endgenerate

    (* ASYNC_REG = "TRUE" *) reg [1:0] delay_ready_sync;
    always @(posedge clk_50 or negedge rst50_n)
        if (!rst50_n) delay_ready_sync <= 0;
        else delay_ready_sync <= {delay_ready_sync[0], rx_delay_ready};
    // Wait at least 64 cycles after calibration before releasing the MAC.
    reg [6:0] delay_ready_wait;
    always @(posedge clk_50 or negedge rst50_n)
        if (!rst50_n) delay_ready_wait <= 0;
        else if (!delay_ready_sync[1]) delay_ready_wait <= 0;
        else if (!delay_ready_wait[6]) delay_ready_wait <= delay_ready_wait + 1'b1;

    (* ASYNC_REG = "TRUE" *) reg [1:0] loop_request_sync;
    always @(posedge clk_50)
        loop_request_sync <= {loop_request_sync[0], DIP_LOOP};

    wire phy_reset_n, phy_configured, phy_fault, copper_ready, phy_loop_mode;
    wire mdio_i, mdio_o, mdio_oe;
    wire [15:0] id1, id2, phy_status, basic_status, last_mdio;
    wire [4:0] phy_step;
    assign FMC_PHY_RESET_N = {3'b000, phy_reset_n};
    IOBUF u_mdio_pad (.I(mdio_o), .T(!mdio_oe), .O(mdio_i), .IO(FMC_MDIO));
    fmc_rgmii_phy u_phy (
        .clk(clk_50), .rst_n(rst50_n), .loop_request(loop_request_sync[1]),
        .loop_mode(phy_loop_mode), .phy_reset_n(phy_reset_n), .configured(phy_configured),
        .copper_ready(copper_ready), .fault(phy_fault), .mdc(FMC_MDC),
        .mdio_i(mdio_i), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
        .phy_id1(id1), .phy_id2(id2), .phy_status(phy_status), .basic_status(basic_status),
        .last_read(last_mdio), .step(phy_step)
    );

    // Reset frame state on link loss or mode change, including the MAC's RX
    // domain where the PHY clock can stop. A cable-free PHY loop has no AN.
    reg port_enabled;
    always @(posedge clk_50 or negedge rst50_n)
        if (!rst50_n) port_enabled <= 0;
        else port_enabled <= delay_ready_sync[1] && delay_ready_wait[6] &&
                             phy_configured && (phy_loop_mode || copper_ready);
    (* ASYNC_REG = "TRUE" *) reg [2:0] mac_reset;
    always @(posedge clk_125 or negedge port_enabled)
        if (!port_enabled) mac_reset <= 0;
        else mac_reset <= {mac_reset[1:0], 1'b1};
    wire rst_mac_n = mac_reset[2];

    (* ASYNC_REG = "TRUE" *) reg [1:0] loop_mode_sync;
    always @(posedge clk_125)
        loop_mode_sync <= {loop_mode_sync[0], phy_loop_mode};
    wire loop_mode = loop_mode_sync[1];

    (* ASYNC_REG = "TRUE" *) reg [2:0] rx_reset;
    always @(posedge clk_rx or negedge rst_mac_n)
        if (!rst_mac_n) rx_reset <= 0;
        else rx_reset <= {rx_reset[1:0], 1'b1};
    (* ASYNC_REG = "TRUE" *) reg [1:0] rx_seen_sync;
    always @(posedge clk_125)
        rx_seen_sync <= {rx_seen_sync[0], rx_reset[2]};

    wire [31:0] awaddr, araddr, wdata, rdata;
    wire [3:0] wstrb;
    wire [1:0] bresp, rresp;
    wire awvalid, awready, wvalid, wready, bvalid, bready;
    wire arvalid, arready, rvalid, rready;
    fcapz_ejtagaxi_xilinxus #(.ADDR_W(32), .DATA_W(32), .CHAIN(4)) u_jtag_axi (
        .axi_clk(clk_125), .axi_rst(!rst_mac_n),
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
    zcu106_eth_demo #(.ENABLE_LOOP_TEST(1), .PHY_INTERFACE("RGMII")) u_demo (
        .clk(clk_125), .rst_n(rst_mac_n),
        .gmii_txd(), .gmii_tx_en(), .gmii_tx_er(),
        .gmii_rxd(8'd0), .gmii_rx_dv(1'b0), .gmii_rx_er(1'b0),
        .clk_125_90(clk_125), .rgmii_rxd(rx_delayed[3:0]), .rgmii_rx_ctl(rx_delayed[4]), .rgmii_rxc(clk_rx),
        .rgmii_txd(RGMII_TXD), .rgmii_tx_ctl(RGMII_TX_CTL), .rgmii_txc(RGMII_TXC),
        .rx_frame(), .tx_frame(),
        .s_axi_awaddr(awaddr[7:0]), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_araddr(araddr[7:0]), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rdata(rdata), .s_axi_rresp(rresp), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .blast_frames_clear(1'b0), .blast_frames(blast_frames),
        .loop_mode(loop_mode), .loop_start(rst_mac_n),
        .loop_done(loop_done), .loop_failed(loop_failed), .loop_frames(loop_frames)
    );

    fcapz_eio_xilinxus #(.IN_W(128), .OUT_W(1), .CHAIN(2)) u_phy_eio (
        .probe_in({16'h1052, last_mdio, phy_status, basic_status, id2, id1,
                   19'd0, phy_step, 1'b0, delay_ready_sync[1], phy_reset_n, phy_loop_mode,
                   phy_fault, phy_configured, copper_ready, 1'b0}),
        .probe_out()
    );
    fcapz_eio_xilinxus #(.IN_W(160), .OUT_W(1), .CHAIN(3)) u_link_eio (
        .probe_in({16'h1053, 24'd0, loop_failed, loop_done, rx_seen_sync[1],
                   rst_mac_n, 2'd0, loop_mode, rst_mac_n,
                   loop_frames, blast_frames, 48'd0}),
        .probe_out()
    );

    assign LED = {rx_seen_sync[1], loop_failed, loop_done, rst_mac_n,
                  copper_ready, phy_fault, phy_configured, clocks_locked};
endmodule
