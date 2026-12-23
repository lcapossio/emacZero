// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// ZCU106 HPC0 and all four ports of the 1.8 V Opsero OP031/OP041. Each port
// has its own RGMII bus, MDIO bus, and PHY reset. SWITCH_MODE joins the four
// MACs in a learning switch; otherwise each port is a separate demo endpoint.
// DIP0 selects PHY loopback on every port.

module zcu106_opsero_rgmii_4port_top #(
    parameter SWITCH_MODE = 0,
    // P0's IPv4 address in endpoint mode; P1 to P3 take the next three.
    parameter [31:0] IP_BASE = 32'hc0_a8_89_c8,
    // P1 and P3 RXC enter through fabric routing, whose delay varies across
    // corners by more than the PHY's center-aligned window allows. Those
    // PHYs send an edge-aligned RXC, and the routed clock insertion delay
    // places the sampling edge in the data window (bit per port).
    parameter [3:0] PHY_RX_CLOCK_DELAY = 4'b0101,
    // Fixed, calibrated RX data delays in ps (port 0 in the low field) on
    // ports with a center-aligned RXC. The build centers each port's delay
    // in its routed setup/hold window.
    parameter [63:0] RX_DELAY_PS = {16'd1100, 16'd1100, 16'd1100, 16'd1100},
    // Fixed delays on each forwarded TXC in ps. The build centers a port's
    // TX window in the routed design if a TX check fails.
    parameter [63:0] TX_DELAY_PS = 64'd0
) (
    input  wire        USER_SI570_SYSCLK_P, USER_SI570_SYSCLK_N,
    input  wire        CPU_RESET, DIP_LOOP,
    input  wire [15:0] RGMII_RXD,
    input  wire [3:0]  RGMII_RX_CTL, RGMII_RXC,
    output wire [15:0] RGMII_TXD,
    output wire [3:0]  RGMII_TX_CTL, RGMII_TXC,
    output wire [3:0]  FMC_PHY_RESET_N,
    output wire [3:0]  FMC_MDC,
    inout  wire [3:0]  FMC_MDIO,
    output wire [7:0]  LED
);
    wire clk_in, clk_feedback, clk_feedback_buf, clocks_locked;
    wire clk_125_raw, clk_50_raw;
    wire clk_125, clk_50, clk_delay_ref;
    IBUFDS u_sysclk (.I(USER_SI570_SYSCLK_P), .IB(USER_SI570_SYSCLK_N), .O(clk_in));

    // 300 MHz / 3 * 10 = 1 GHz VCO. The PHYs delay their TX sampling clocks.
    MMCME4_BASE #(
        .CLKIN1_PERIOD(3.333), .DIVCLK_DIVIDE(3), .CLKFBOUT_MULT_F(10.0),
        .CLKOUT0_DIVIDE_F(8.0), .CLKOUT1_DIVIDE(20)
    ) u_mmcm (
        .CLKIN1(clk_in), .CLKFBIN(clk_feedback_buf), .CLKFBOUT(clk_feedback),
        .CLKOUT0(clk_125_raw), .CLKOUT1(clk_50_raw),
        .LOCKED(clocks_locked), .PWRDWN(1'b0), .RST(CPU_RESET)
    );
    BUFG u_feedback (.I(clk_feedback), .O(clk_feedback_buf));
    BUFG u_clk125 (.I(clk_125_raw), .O(clk_125));
    BUFG u_clk50 (.I(clk_50_raw), .O(clk_50));
    // The 300 MHz system clock is the delay calibration reference. Its
    // 3.3 ns period leaves margin for the controller reset release, which
    // reaches every replica across banks 67 and 68.
    BUFG u_delay_ref (.I(clk_in), .O(clk_delay_ref));

    wire reset_request = CPU_RESET || !clocks_locked;
    (* ASYNC_REG = "TRUE" *) reg [2:0] reset50 = 3'b000;
    always @(posedge clk_50 or posedge reset_request)
        if (reset_request) reset50 <= 0;
        else reset50 <= {reset50[1:0], 1'b1};
    wire rst50_n = reset50[2];

    // UG571 releases the delay cells before the calibration controller. The
    // ports span banks 67 and 68; Vivado replicates the grouped controller.
    // A register drives every replica's reset directly, with no inverter,
    // so the release meets recovery across both banks.
    wire rx_delay_ready;
    (* ASYNC_REG = "TRUE" *) reg [1:0] delay_ctrl_reset_sync;
    reg delay_ctrl_reset = 1'b1;
    always @(posedge clk_delay_ref or negedge rst50_n)
        if (!rst50_n) begin
            delay_ctrl_reset_sync <= 0;
            delay_ctrl_reset <= 1'b1;
        end else begin
            delay_ctrl_reset_sync <= {delay_ctrl_reset_sync[0], 1'b1};
            delay_ctrl_reset <= !delay_ctrl_reset_sync[1];
        end
    (* IODELAY_GROUP = "FMC_RGMII_RX" *)
    IDELAYCTRL #(.SIM_DEVICE("ULTRASCALE")) u_rx_delay_ctrl (
        .REFCLK(clk_delay_ref), .RST(delay_ctrl_reset), .RDY(rx_delay_ready)
    );

    (* ASYNC_REG = "TRUE" *) reg [1:0] delay_ready_sync, loop_request_sync;
    always @(posedge clk_50 or negedge rst50_n)
        if (!rst50_n) delay_ready_sync <= 0;
        else delay_ready_sync <= {delay_ready_sync[0], rx_delay_ready};
    always @(posedge clk_50)
        loop_request_sync <= {loop_request_sync[0], DIP_LOOP};

    wire [3:0] traffic_ready, lane_fault, copper_ready, phy_configured, phy_fault, rx_clock_seen;
    wire [511:0] phy_probes;
    wire [639:0] link_probes;
    wire [3:0] switch_up, mac_reset_n;
    wire [31:0] switch_rx_data, switch_tx_data;
    wire [3:0] switch_rx_valid, switch_rx_sof, switch_rx_last, switch_rx_error;
    wire [3:0] switch_tx_valid, switch_tx_last, switch_tx_ready;
    wire [127:0] switch_rx_drops, switch_tx_frames;
    wire [7:0] csr_araddr;
    wire [3:0] csr_arvalid, csr_arready, csr_rvalid, csr_rready;
    wire [127:0] csr_rdata;
    wire [7:0] csr_rresp;
    genvar port, lane;
    generate
        if (SWITCH_MODE) begin : gen_switch
            (* ASYNC_REG = "TRUE" *) reg [2:0] reset_sync;
            always @(posedge clk_125 or negedge rst50_n)
                if (!rst50_n) reset_sync <= 0;
                else reset_sync <= {reset_sync[1:0], 1'b1};

            fmc_sgmii_switch u_switch (
                .clk(clk_125), .rst_n(reset_sync[2]), .port_up(switch_up), .mac_reset_n(mac_reset_n),
                .rx_data(switch_rx_data), .rx_valid(switch_rx_valid), .rx_sof(switch_rx_sof),
                .rx_last(switch_rx_last), .rx_error(switch_rx_error), .rx_drops(switch_rx_drops),
                .tx_data(switch_tx_data), .tx_valid(switch_tx_valid), .tx_last(switch_tx_last),
                .tx_ready(switch_tx_ready), .tx_frames(switch_tx_frames)
            );
        end else begin : gen_endpoints
            assign switch_tx_data = 0;
            assign switch_tx_valid = 0;
            assign switch_tx_last = 0;
            assign switch_rx_drops = 0;
            assign switch_tx_frames = 0;
        end

        for (port = 0; port < 4; port = port + 1) begin : gen_port
            localparam [47:0] PORT_MAC = 48'h02_00_00_00_00_01 + port;
            localparam [31:0] PORT_IP = IP_BASE + port;
            localparam integer DELAY_PS = RX_DELAY_PS[16*port +: 16];
            localparam integer TXC_DELAY_PS = TX_DELAY_PS[16*port +: 16];

            // Match each port's RX data to its own RXC insertion delay. With
            // an edge-aligned RXC, the data skip the delay cell, whose own
            // insertion delay would take up setup margin.
            wire clk_rx;
            BUFG u_rxc (.I(RGMII_RXC[port]), .O(clk_rx));
            wire [4:0] rx_pins = {RGMII_RX_CTL[port], RGMII_RXD[4*port +: 4]};
            wire [4:0] rx_delayed;
            if (!PHY_RX_CLOCK_DELAY[port]) begin : gen_rx_direct
                assign rx_delayed = rx_pins;
            end else for (lane = 0; lane < 5; lane = lane + 1) begin : gen_rx_delay
                (* IODELAY_GROUP = "FMC_RGMII_RX" *)
                IDELAYE3 #(
                    .DELAY_FORMAT("TIME"), .DELAY_TYPE("FIXED"), .DELAY_SRC("IDATAIN"),
                    .DELAY_VALUE(DELAY_PS), .REFCLK_FREQUENCY(300.0),
                    .SIM_DEVICE("ULTRASCALE_PLUS")
                ) u_delay (
                    .IDATAIN(rx_pins[lane]), .DATAIN(1'b0), .DATAOUT(rx_delayed[lane]),
                    .CASC_IN(1'b0), .CASC_RETURN(1'b0), .CASC_OUT(),
                    .CE(1'b0), .CLK(clk_50), .INC(1'b0), .LOAD(1'b0),
                    .CNTVALUEIN(9'd0), .CNTVALUEOUT(), .EN_VTC(1'b1), .RST(!rst50_n)
                );
            end

            // Delay the forwarded clock against its data to center the
            // PHY's sampling window. The pins of one port share a bank.
            wire txc_ddr;
            (* IODELAY_GROUP = "FMC_RGMII_RX" *)
            ODELAYE3 #(
                .DELAY_FORMAT("TIME"), .DELAY_TYPE("FIXED"), .DELAY_VALUE(TXC_DELAY_PS),
                .REFCLK_FREQUENCY(300.0), .SIM_DEVICE("ULTRASCALE_PLUS")
            ) u_txc_delay (
                .ODATAIN(txc_ddr), .DATAOUT(RGMII_TXC[port]),
                .CASC_IN(1'b0), .CASC_RETURN(1'b0), .CASC_OUT(),
                .CE(1'b0), .CLK(clk_50), .INC(1'b0), .LOAD(1'b0),
                .CNTVALUEIN(9'd0), .CNTVALUEOUT(), .EN_VTC(1'b1), .RST(!rst50_n)
            );

            wire mdio_i, mdio_o, mdio_oe;
            IOBUF u_mdio_pad (.I(mdio_o), .T(!mdio_oe), .O(mdio_i), .IO(FMC_MDIO[port]));

            fmc_rgmii_mac_lane #(
                .MAC_ADDR(PORT_MAC), .IP_ADDR(PORT_IP), .SWITCH_PORT(SWITCH_MODE),
                .PHY_RX_CLOCK_DELAY(PHY_RX_CLOCK_DELAY[port])
            ) u_lane (
                .clk(clk_125), .clk_mgmt(clk_50), .mgmt_rst_n(rst50_n),
                .delay_ready(delay_ready_sync[1]), .loop_request(loop_request_sync[1]),
                .clk_rx(clk_rx), .rgmii_rxd(rx_delayed[3:0]), .rgmii_rx_ctl(rx_delayed[4]),
                .rgmii_txd(RGMII_TXD[4*port +: 4]), .rgmii_tx_ctl(RGMII_TX_CTL[port]),
                .rgmii_txc(txc_ddr),
                .phy_reset_n(FMC_PHY_RESET_N[port]), .mdc(FMC_MDC[port]),
                .mdio_i(mdio_i), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
                .traffic_ready(traffic_ready[port]), .lane_fault(lane_fault[port]),
                .copper_ready(copper_ready[port]), .phy_configured(phy_configured[port]),
                .phy_fault(phy_fault[port]), .rx_clock_seen(rx_clock_seen[port]),
                .phy_probe(phy_probes[128*port +: 128]), .link_probe(link_probes[160*port +: 160]),
                .switch_up(switch_up[port]), .mac_reset_n(mac_reset_n[port]),
                .switch_tx_data(switch_tx_data[8*port +: 8]), .switch_tx_valid(switch_tx_valid[port]),
                .switch_tx_last(switch_tx_last[port]), .switch_tx_ready(switch_tx_ready[port]),
                .switch_rx_data(switch_rx_data[8*port +: 8]), .switch_rx_valid(switch_rx_valid[port]),
                .switch_rx_sof(switch_rx_sof[port]), .switch_rx_last(switch_rx_last[port]),
                .switch_rx_error(switch_rx_error[port]),
                .switch_rx_drops(switch_rx_drops[32*port +: 32]),
                .switch_tx_count(switch_tx_frames[32*port +: 23]),
                .csr_araddr(csr_araddr), .csr_arvalid(csr_arvalid[port]),
                .csr_arready(csr_arready[port]), .csr_rdata(csr_rdata[32*port +: 32]),
                .csr_rresp(csr_rresp[2*port +: 2]), .csr_rvalid(csr_rvalid[port]),
                .csr_rready(csr_rready[port])
            );
        end
    endgenerate

    fcapz_eio_xilinxus #(.IN_W(512), .OUT_W(1), .CHAIN(2)) u_phy_eio (
        .probe_in(phy_probes), .probe_out()
    );
    fcapz_eio_xilinxus #(.IN_W(640), .OUT_W(1), .CHAIN(3)) u_link_eio (
        .probe_in(link_probes), .probe_out()
    );

    // JTAG reads of each port's MAC counters (fmc_csr_read_mux).
    (* ASYNC_REG = "TRUE" *) reg [2:0] reset125 = 3'b000;
    always @(posedge clk_125 or negedge rst50_n)
        if (!rst50_n) reset125 <= 0;
        else reset125 <= {reset125[1:0], 1'b1};
    wire rst125_n = reset125[2];

    wire [31:0] jtag_araddr, jtag_rdata;
    wire [1:0] jtag_rresp, jtag_bresp;
    wire jtag_awvalid, jtag_awready, jtag_wvalid, jtag_wready, jtag_bvalid, jtag_bready;
    wire jtag_arvalid, jtag_arready, jtag_rvalid, jtag_rready;
    fcapz_ejtagaxi_xilinxus #(.ADDR_W(32), .DATA_W(32), .CHAIN(4)) u_jtag_axi (
        .axi_clk(clk_125), .axi_rst(!rst125_n),
        .m_axi_awaddr(), .m_axi_awlen(), .m_axi_awsize(), .m_axi_awburst(),
        .m_axi_awvalid(jtag_awvalid), .m_axi_awready(jtag_awready), .m_axi_awprot(),
        .m_axi_wdata(), .m_axi_wstrb(), .m_axi_wvalid(jtag_wvalid),
        .m_axi_wready(jtag_wready), .m_axi_wlast(),
        .m_axi_bresp(jtag_bresp), .m_axi_bvalid(jtag_bvalid), .m_axi_bready(jtag_bready),
        .m_axi_araddr(jtag_araddr), .m_axi_arlen(), .m_axi_arsize(), .m_axi_arburst(),
        .m_axi_arvalid(jtag_arvalid), .m_axi_arready(jtag_arready), .m_axi_arprot(),
        .m_axi_rdata(jtag_rdata), .m_axi_rresp(jtag_rresp), .m_axi_rvalid(jtag_rvalid),
        .m_axi_rlast(1'b1), .m_axi_rready(jtag_rready),
        .debug_tck(), .debug_tck_edge(), .debug_axi(), .debug_axi_edge()
    );

    fmc_csr_read_mux u_csr_mux (
        .clk(clk_125), .rst_n(rst125_n), .mac_reset_n(mac_reset_n),
        .s_awvalid(jtag_awvalid), .s_awready(jtag_awready),
        .s_wvalid(jtag_wvalid), .s_wready(jtag_wready),
        .s_bresp(jtag_bresp), .s_bvalid(jtag_bvalid), .s_bready(jtag_bready),
        .s_araddr(jtag_araddr), .s_arvalid(jtag_arvalid), .s_arready(jtag_arready),
        .s_rdata(jtag_rdata), .s_rresp(jtag_rresp), .s_rvalid(jtag_rvalid), .s_rready(jtag_rready),
        .m_araddr(csr_araddr), .m_arvalid(csr_arvalid), .m_arready(csr_arready),
        .m_rdata(csr_rdata), .m_rresp(csr_rresp), .m_rvalid(csr_rvalid), .m_rready(csr_rready)
    );

    // LEDs 0-3: port traffic ready. LEDs 4-7: port PHY, address, or loop fault.
    assign LED = {lane_fault, traffic_ready};
endmodule
