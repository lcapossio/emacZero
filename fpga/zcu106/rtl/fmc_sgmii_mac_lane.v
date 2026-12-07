// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// One independent 1G MAC and demo endpoint on the shared PCS user clock.

module fmc_sgmii_mac_lane #(
    parameter [47:0] MAC_ADDR = 48'h02_00_00_00_00_01,
    parameter [31:0] IP_ADDR = 32'hc0_a8_89_c8,
    parameter SWITCH_PORT = 0
) (
    input  wire         clk,
    input  wire         board_reset,
    input  wire         phy_configured, phy_loop_mode, copper_ready,
    input  wire         pcs_resetdone, pcs_clk_en, pcs_isolate,
    input  wire [15:0]  pcs_status,
    input  wire [7:0]   pcs_rxd,
    input  wire         pcs_rx_dv, pcs_rx_er,
    output wire [7:0]   pcs_txd,
    output wire         pcs_tx_en, pcs_tx_er,
    output wire         pcs_an_enable, pcs_an_restart, pcs_signal_detect,
    output wire         traffic_ready, lane_fault,
    output wire [159:0] link_probe,
    output wire switch_up, mac_reset_n,
    input  wire [7:0] switch_tx_data,
    input  wire switch_tx_valid, switch_tx_last,
    output wire switch_tx_ready,
    output wire [7:0] switch_rx_data,
    output wire switch_rx_valid, switch_rx_sof, switch_rx_last, switch_rx_error,
    input  wire [31:0] switch_rx_drops,
    input  wire [22:0] switch_tx_count
);
    wire rst_n, loop_mode, link_present;

    (* ASYNC_REG = "TRUE" *) reg [2:0] phy_meta, phy_sync;
    always @(posedge clk) begin
        phy_meta <= {phy_configured, phy_loop_mode, copper_ready};
        phy_sync <= phy_meta;
    end
    generate if (SWITCH_PORT) begin : gen_switch_reset
        // Per-port controls enter the live fabric synchronously. The common
        // board reset may assert asynchronously because it also resets the fabric.
        (* ASYNC_REG = "TRUE" *) reg pcs_done_meta, pcs_done_sync;
        reg [2:0] control_reset;
        reg mac_running, mode;
        wire phy_ready = phy_sync[2] && pcs_done_sync && phy_sync[1] == mode;
        always @(posedge clk or posedge board_reset) begin
            if (board_reset) begin
                pcs_done_meta <= 0;
                pcs_done_sync <= 0;
                control_reset <= 0;
                mac_running <= 0;
                mode <= 0;
            end else begin
                pcs_done_meta <= pcs_resetdone;
                pcs_done_sync <= pcs_done_meta;
                if (!mac_running) mode <= phy_sync[1];
                if (!phy_ready) control_reset <= 0;
                else control_reset <= {control_reset[1:0], 1'b1};
                // Link loss flushes frames already handed to the MAC's FIFOs.
                // PCS negotiation stays active independently of the MAC.
                mac_running <= control_reset[2] && phy_ready && link_present;
            end
        end
        assign rst_n = control_reset[2];
        assign mac_reset_n = mac_running;
        assign loop_mode = mode;
    end else begin : gen_endpoint_reset
        wire reset_request = board_reset || !phy_configured || !pcs_resetdone;
        (* ASYNC_REG = "TRUE" *) reg [2:0] reset_sync;
        always @(posedge clk or posedge reset_request)
            if (reset_request) reset_sync <= 0;
            else reset_sync <= {reset_sync[1:0], 1'b1};
        assign rst_n = reset_sync[2];
        assign mac_reset_n = rst_n;
        assign loop_mode = phy_sync[1];
    end endgenerate

    assign switch_up = traffic_ready && !loop_mode;
    assign pcs_signal_detect = phy_sync[2];
    assign pcs_an_enable = !loop_mode;

    // Restart this lane's in-band negotiation after PHY mode changes.
    // The primary PCS reset is reserved for the shared board reset.
    reg [3:0] restart_pulse;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) restart_pulse <= 4'hf;
        else restart_pulse <= {restart_pulse[2:0], 1'b0};
    assign pcs_an_restart = rst_n && pcs_an_enable && restart_pulse[3];

    // Program the existing MAC CSRs before admitting Ethernet traffic.
    // AW and W can be accepted in different cycles; advance only after B.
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

    wire enable_tx, enable_rx, ce_fault;
    wire [7:0] mac_txd;
    wire mac_tx_en, mac_tx_er;
    fmc_sgmii_link_gate u_gate (
        .clk(clk), .rst_n(mac_reset_n && address_ready), .loop_mode(loop_mode),
        .copper_ready(phy_sync[0]), .pcs_status(pcs_status), .pcs_isolate(pcs_isolate),
        .pcs_clk_en(pcs_clk_en), .tx_active(mac_tx_en || mac_tx_er),
        .rx_active(pcs_rx_dv || pcs_rx_er), .enable_tx(enable_tx), .enable_rx(enable_rx),
        .traffic_ready(traffic_ready), .ce_fault(ce_fault), .link_present(link_present)
    );
    assign pcs_txd = enable_tx ? mac_txd : 8'd0;
    assign pcs_tx_en = enable_tx && mac_tx_en;
    assign pcs_tx_er = enable_tx && mac_tx_er;

    wire loop_done, loop_failed;
    wire [31:0] loop_frames, blast_frames;
    zcu106_eth_demo #(.OUR_MAC(MAC_ADDR), .ENABLE_LOOP_TEST(1), .RAW_FRAME_PORT(SWITCH_PORT)) u_demo (
        .clk(clk), .rst_n(mac_reset_n),
        .gmii_txd(mac_txd), .gmii_tx_en(mac_tx_en), .gmii_tx_er(mac_tx_er),
        .gmii_rxd(pcs_rxd), .gmii_rx_dv(enable_rx && pcs_rx_dv),
        .gmii_rx_er(enable_rx && pcs_rx_er), .rx_frame(), .tx_frame(),
        .s_axi_awaddr(awaddr), .s_axi_awvalid(mac_reset_n && aw_pending), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(4'hf), .s_axi_wvalid(mac_reset_n && w_pending),
        .s_axi_wready(wready), .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(1'b1),
        .s_axi_araddr(8'd0), .s_axi_arvalid(1'b0), .s_axi_arready(),
        .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(), .s_axi_rready(1'b1),
        .blast_frames_clear(1'b0), .blast_frames(blast_frames),
        .loop_mode(loop_mode), .loop_start(traffic_ready),
        .loop_done(loop_done), .loop_failed(loop_failed), .loop_frames(loop_frames),
        .clk_125_90(1'b0), .rgmii_rxd(4'd0), .rgmii_rx_ctl(1'b0), .rgmii_rxc(1'b0),
        .rgmii_txd(), .rgmii_tx_ctl(), .rgmii_txc(),
        .raw_tx_data(switch_tx_data), .raw_tx_valid(switch_tx_valid), .raw_tx_last(switch_tx_last),
        .raw_tx_ready(switch_tx_ready), .raw_rx_data(switch_rx_data), .raw_rx_valid(switch_rx_valid),
        .raw_rx_sof(switch_rx_sof), .raw_rx_last(switch_rx_last), .raw_rx_error(switch_rx_error)
    );

    reg [31:0] rx_error_cycles;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) rx_error_cycles <= 0;
        else if (enable_rx && pcs_rx_er) rx_error_cycles <= rx_error_cycles + 1'b1;

    assign lane_fault = address_fault || ce_fault || loop_failed;
    assign link_probe = {SWITCH_PORT ? 16'h1473 : 16'h1463, SWITCH_PORT ? switch_tx_count : 23'd0,
                         address_fault, loop_failed, loop_done,
                         ce_fault, traffic_ready, pcs_isolate, pcs_clk_en, loop_mode,
                         mac_reset_n, loop_frames, SWITCH_PORT ? switch_rx_drops : blast_frames,
                         rx_error_cycles, pcs_status};
endmodule
