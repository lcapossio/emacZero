// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// ZCU106 HPC0 and the four-port OP080. DIP0 selects PHY loopback on all ports.

module zcu106_opsero_sgmii_4port_top #(
    parameter SWITCH_MODE = 0
) (
    input  wire       USER_SI570_SYSCLK_P, USER_SI570_SYSCLK_N,
    input  wire       CPU_RESET, DIP_LOOP,
    input  wire       FMC_REFCLK_P, FMC_REFCLK_N,
    input  wire [3:0] FMC_RX_P, FMC_RX_N,
    output wire [3:0] FMC_TX_P, FMC_TX_N,
    input  wire [1:0] FMC_POWER_GOOD,
    output wire [3:0] FMC_PHY_RESET_N,
    output wire       FMC_MDC,
    inout  wire       FMC_MDIO,
    output wire [7:0] LED
);
    wire clk_300, clk_50;
    IBUFDS u_sysclk (.I(USER_SI570_SYSCLK_P), .IB(USER_SI570_SYSCLK_N), .O(clk_300));
    BUFGCE_DIV #(.BUFGCE_DIVIDE(6)) u_clk50 (.I(clk_300), .CE(1'b1), .CLR(1'b0), .O(clk_50));

    (* ASYNC_REG = "TRUE" *) reg [2:0] reset50 = 3'b0;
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
    wire board_reset = !rst50_n || !(&power_good);

    wire [3:0] phy_configured, phy_fault, copper_ready, phy_loop_mode;
    wire [63:0] phy_id1, phy_id2, phy_status, basic_status, phy_last_read;
    wire [15:0] phy_step;
    wire mdio_i, mdio_o, mdio_oe;
    IOBUF u_mdio_pad (.I(mdio_o), .T(!mdio_oe), .O(mdio_i), .IO(FMC_MDIO));
    fmc_sgmii_phy_bank u_phy (
        .clk(clk_50), .rst_n(rst50_n), .power_good(&power_good), .loop_request({4{inputs_sync[2]}}),
        .loop_mode(phy_loop_mode), .phy_reset_n(FMC_PHY_RESET_N), .configured(phy_configured),
        .copper_ready(copper_ready), .fault(phy_fault), .mdc(FMC_MDC),
        .mdio_i(mdio_i), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
        .phy_id1(phy_id1), .phy_id2(phy_id2), .phy_status(phy_status),
        .basic_status(basic_status), .last_read(phy_last_read), .step(phy_step)
    );

    wire gtrefclk, userclk, clk_gmii, rxuserclk, rxuserclk2, pma_reset, mmcm_locked;
    wire [3:0] pcs_resetdone, pcs_clk_en, pcs_isolate;
    wire [63:0] pcs_status;
    wire [31:0] pcs_txd, pcs_rxd;
    wire [3:0] pcs_tx_en, pcs_tx_er, pcs_rx_dv, pcs_rx_er;
    wire [3:0] pcs_an_enable, pcs_an_restart, pcs_signal_detect;

    // The P0 core's TX-derived clocks drive the four lanes. Its reset is
    // independent of the PHY-management state of any individual port.
    pcs_fmc0 u_pcs0 (
        .gtrefclk_p(FMC_REFCLK_P), .gtrefclk_n(FMC_REFCLK_N), .gtrefclk_out(gtrefclk),
        .userclk_out(userclk), .userclk2_out(clk_gmii),
        .rxuserclk_out(rxuserclk), .rxuserclk2_out(rxuserclk2),
        .pma_reset_out(pma_reset), .mmcm_locked_out(mmcm_locked),
        .txp(FMC_TX_P[0]), .txn(FMC_TX_N[0]), .rxp(FMC_RX_P[0]), .rxn(FMC_RX_N[0]),
        .independent_clock_bufg(clk_50), .gtpowergood(), .resetdone(pcs_resetdone[0]),
        .sgmii_clk_r(), .sgmii_clk_f(), .sgmii_clk_en(pcs_clk_en[0]),
        .gmii_txd(pcs_txd[0 +: 8]), .gmii_tx_en(pcs_tx_en[0]), .gmii_tx_er(pcs_tx_er[0]),
        .gmii_rxd(pcs_rxd[0 +: 8]), .gmii_rx_dv(pcs_rx_dv[0]), .gmii_rx_er(pcs_rx_er[0]),
        .gmii_isolate(pcs_isolate[0]), .configuration_vector({pcs_an_enable[0], 4'b0}),
        .an_interrupt(), .an_adv_config_vector(16'h0001), .an_restart_config(pcs_an_restart[0]),
        .speed_is_10_100(1'b0), .speed_is_100(1'b0), .status_vector(pcs_status[0 +: 16]),
        .reset(board_reset), .signal_detect(pcs_signal_detect[0])
    );

    pcs_fmc1 u_pcs1 (
        .gtrefclk(gtrefclk), .txoutclk(), .rxoutclk(), .cplllock(), .mmcm_reset(),
        .userclk(userclk), .userclk2(clk_gmii), .rxuserclk(rxuserclk), .rxuserclk2(rxuserclk2),
        .pma_reset(pma_reset), .mmcm_locked(mmcm_locked),
        .txp(FMC_TX_P[1]), .txn(FMC_TX_N[1]), .rxp(FMC_RX_P[1]), .rxn(FMC_RX_N[1]),
        .independent_clock_bufg(clk_50), .gtpowergood(), .resetdone(pcs_resetdone[1]),
        .sgmii_clk_r(), .sgmii_clk_f(), .sgmii_clk_en(pcs_clk_en[1]),
        .gmii_txd(pcs_txd[8 +: 8]), .gmii_tx_en(pcs_tx_en[1]), .gmii_tx_er(pcs_tx_er[1]),
        .gmii_rxd(pcs_rxd[8 +: 8]), .gmii_rx_dv(pcs_rx_dv[1]), .gmii_rx_er(pcs_rx_er[1]),
        .gmii_isolate(pcs_isolate[1]), .configuration_vector({pcs_an_enable[1], 4'b0}),
        .an_interrupt(), .an_adv_config_vector(16'h0001), .an_restart_config(pcs_an_restart[1]),
        .speed_is_10_100(1'b0), .speed_is_100(1'b0), .status_vector(pcs_status[16 +: 16]),
        .reset(board_reset), .signal_detect(pcs_signal_detect[1])
    );

    pcs_fmc2 u_pcs2 (
        .gtrefclk(gtrefclk), .txoutclk(), .rxoutclk(), .cplllock(), .mmcm_reset(),
        .userclk(userclk), .userclk2(clk_gmii), .rxuserclk(rxuserclk), .rxuserclk2(rxuserclk2),
        .pma_reset(pma_reset), .mmcm_locked(mmcm_locked),
        .txp(FMC_TX_P[2]), .txn(FMC_TX_N[2]), .rxp(FMC_RX_P[2]), .rxn(FMC_RX_N[2]),
        .independent_clock_bufg(clk_50), .gtpowergood(), .resetdone(pcs_resetdone[2]),
        .sgmii_clk_r(), .sgmii_clk_f(), .sgmii_clk_en(pcs_clk_en[2]),
        .gmii_txd(pcs_txd[16 +: 8]), .gmii_tx_en(pcs_tx_en[2]), .gmii_tx_er(pcs_tx_er[2]),
        .gmii_rxd(pcs_rxd[16 +: 8]), .gmii_rx_dv(pcs_rx_dv[2]), .gmii_rx_er(pcs_rx_er[2]),
        .gmii_isolate(pcs_isolate[2]), .configuration_vector({pcs_an_enable[2], 4'b0}),
        .an_interrupt(), .an_adv_config_vector(16'h0001), .an_restart_config(pcs_an_restart[2]),
        .speed_is_10_100(1'b0), .speed_is_100(1'b0), .status_vector(pcs_status[32 +: 16]),
        .reset(board_reset), .signal_detect(pcs_signal_detect[2])
    );

    pcs_fmc3 u_pcs3 (
        .gtrefclk(gtrefclk), .txoutclk(), .rxoutclk(), .cplllock(), .mmcm_reset(),
        .userclk(userclk), .userclk2(clk_gmii), .rxuserclk(rxuserclk), .rxuserclk2(rxuserclk2),
        .pma_reset(pma_reset), .mmcm_locked(mmcm_locked),
        .txp(FMC_TX_P[3]), .txn(FMC_TX_N[3]), .rxp(FMC_RX_P[3]), .rxn(FMC_RX_N[3]),
        .independent_clock_bufg(clk_50), .gtpowergood(), .resetdone(pcs_resetdone[3]),
        .sgmii_clk_r(), .sgmii_clk_f(), .sgmii_clk_en(pcs_clk_en[3]),
        .gmii_txd(pcs_txd[24 +: 8]), .gmii_tx_en(pcs_tx_en[3]), .gmii_tx_er(pcs_tx_er[3]),
        .gmii_rxd(pcs_rxd[24 +: 8]), .gmii_rx_dv(pcs_rx_dv[3]), .gmii_rx_er(pcs_rx_er[3]),
        .gmii_isolate(pcs_isolate[3]), .configuration_vector({pcs_an_enable[3], 4'b0}),
        .an_interrupt(), .an_adv_config_vector(16'h0001), .an_restart_config(pcs_an_restart[3]),
        .speed_is_10_100(1'b0), .speed_is_100(1'b0), .status_vector(pcs_status[48 +: 16]),
        .reset(board_reset), .signal_detect(pcs_signal_detect[3])
    );

    wire [3:0] traffic_ready, lane_fault;
    wire [511:0] phy_probes;
    wire [639:0] link_probes;
    wire [3:0] switch_up, mac_reset_n;
    wire [31:0] switch_rx_data, switch_tx_data;
    wire [3:0] switch_rx_valid, switch_rx_sof, switch_rx_last, switch_rx_error;
    wire [3:0] switch_tx_valid, switch_tx_last, switch_tx_ready;
    wire [127:0] switch_rx_drops, switch_tx_frames;
    genvar port;
    generate
        if (SWITCH_MODE) begin : gen_switch
            (* ASYNC_REG = "TRUE" *) reg [2:0] reset_sync;
            always @(posedge clk_gmii or posedge board_reset)
                if (board_reset) reset_sync <= 0;
                else reset_sync <= {reset_sync[1:0], 1'b1};

            fmc_sgmii_switch u_switch (
                .clk(clk_gmii), .rst_n(reset_sync[2]), .port_up(switch_up), .mac_reset_n(mac_reset_n),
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
        for (port = 0; port < 4; port = port + 1) begin : gen_lane
            localparam [47:0] PORT_MAC = 48'h02_00_00_00_00_01 + port;
            localparam [31:0] PORT_IP = 32'hc0_a8_89_c8 + port;
            fmc_sgmii_mac_lane #(.MAC_ADDR(PORT_MAC), .IP_ADDR(PORT_IP), .SWITCH_PORT(SWITCH_MODE)) u_lane (
                .clk(clk_gmii), .board_reset(board_reset), .phy_configured(phy_configured[port]),
                .phy_loop_mode(phy_loop_mode[port]), .copper_ready(copper_ready[port]),
                .pcs_resetdone(pcs_resetdone[port]), .pcs_clk_en(pcs_clk_en[port]),
                .pcs_isolate(pcs_isolate[port]), .pcs_status(pcs_status[16*port +: 16]),
                .pcs_rxd(pcs_rxd[8*port +: 8]), .pcs_rx_dv(pcs_rx_dv[port]),
                .pcs_rx_er(pcs_rx_er[port]), .pcs_txd(pcs_txd[8*port +: 8]),
                .pcs_tx_en(pcs_tx_en[port]), .pcs_tx_er(pcs_tx_er[port]),
                .pcs_an_enable(pcs_an_enable[port]), .pcs_an_restart(pcs_an_restart[port]),
                .pcs_signal_detect(pcs_signal_detect[port]), .traffic_ready(traffic_ready[port]),
                .lane_fault(lane_fault[port]), .link_probe(link_probes[160*port +: 160]),
                .switch_up(switch_up[port]), .mac_reset_n(mac_reset_n[port]),
                .switch_tx_data(switch_tx_data[8*port +: 8]), .switch_tx_valid(switch_tx_valid[port]),
                .switch_tx_last(switch_tx_last[port]), .switch_tx_ready(switch_tx_ready[port]),
                .switch_rx_data(switch_rx_data[8*port +: 8]), .switch_rx_valid(switch_rx_valid[port]),
                .switch_rx_sof(switch_rx_sof[port]), .switch_rx_last(switch_rx_last[port]),
                .switch_rx_error(switch_rx_error[port]), .switch_rx_drops(switch_rx_drops[32*port +: 32]),
                .switch_tx_count(switch_tx_frames[32*port +: 23])
            );
            assign phy_probes[128*port +: 128] = {
                16'h1462, phy_last_read[16*port +: 16], phy_status[16*port +: 16],
                basic_status[16*port +: 16], phy_id2[16*port +: 16], phy_id1[16*port +: 16],
                20'd0, phy_step[4*port +: 4], power_good, FMC_PHY_RESET_N[port],
                phy_loop_mode[port], phy_fault[port], phy_configured[port], copper_ready[port], 1'b0
            };
        end
    endgenerate

    fcapz_eio_xilinxus #(.IN_W(512), .OUT_W(1), .CHAIN(2)) u_phy_eio (
        .probe_in(phy_probes), .probe_out()
    );
    fcapz_eio_xilinxus #(.IN_W(640), .OUT_W(1), .CHAIN(3)) u_link_eio (
        .probe_in(link_probes), .probe_out()
    );
    assign LED = {phy_fault | lane_fault, traffic_ready};
endmodule
