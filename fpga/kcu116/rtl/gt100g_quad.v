// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// gt100g_quad.v - One GTY quad as a CAUI-4 interface for the emacZero 100G PCS:
// gtye4_common_100g (QPLL0), 4 x gtye4_channel_100g, the user clock buffers
// and the reset sequence (fpga/zcu106/rtl/gt10g_reset.v with the 4 lanes'
// status ANDed).
//
//   tx_clk = TXUSRCLK2, rx_clk = RXUSRCLK2: 195.3125 MHz from lane CLK_LANE's
//   TXOUTCLK / RXOUTCLK (BUFG_GT /2; TXUSRCLK / RXUSRCLK = /1), held in reset
//   until the PMA resets of all lanes are done (as the Wizard's user clock
//   helper). All four lanes run on these clocks: the asynchronous gearbox
//   FIFOs of each lane take the phase difference to its own PMA clock (the
//   other lanes' recovered clocks differ from lane CLK_LANE's only in
//   phase, as they all come from one far-end transmitter). tx_rst_n /
//   rx_rst_n release, in the clock's domain, when the reset sequence is done.
//
// Data per lane m: gt_txdata[128m+127:128m], gt_txheader[6m+5:6m] and the
// same for RX, as rtl/pcs100g_tx.v and rtl/pcs100g_rx.v use them.
// Verilog 2001
// =============================================================================

module gt100g_quad #(
    parameter [2:0] QPLL0_REFCLK_SEL = 3'b010,   // GTREFCLK10 (MGTREFCLK1)
    parameter       CLK_LANE         = 0,    // lane whose out clocks are used
    parameter       HOLD_CYCLES      = 50,
    parameter       TIMEOUT_CYCLES   = 1000000
) (
    input  wire         drpclk,             // free-running
    input  wire         rst,                // drpclk domain, active high
    input  wire         gtrefclk00,
    input  wire         gtrefclk10,

    input  wire [3:0]   gtyrxp,
    input  wire [3:0]   gtyrxn,
    output wire [3:0]   gtytxp,
    output wire [3:0]   gtytxn,

    output wire         tx_clk,
    output wire         tx_rst_n,
    input  wire [511:0] gt_txdata,
    input  wire [23:0]  gt_txheader,

    output wire         rx_clk,
    output wire         rx_rst_n,
    output wire [511:0] gt_rxdata,
    output wire [23:0]  gt_rxheader,
    input  wire [3:0]   gt_rxslip,

    input  wire [2:0]   loopback,           // drpclk domain is fine (static)
    input  wire         rxlpmen,
    input  wire [3:0]   txpolarity,
    input  wire [3:0]   rxpolarity,
    input  wire         rx_restart,         // drpclk domain

    output wire         qpll0lock,
    output wire         tx_done,
    output wire         rx_done,
    output wire [3:0]   rxcdrlock
);

    // ---- QPLL0 ----
    wire qpll0reset, qpll0clk, qpll0refclk;
    gtye4_common_100g #(.QPLL0_REFCLK_SEL(QPLL0_REFCLK_SEL)) u_common (
        .drpclk         (drpclk),
        .gtrefclk00     (gtrefclk00),
        .gtrefclk10     (gtrefclk10),
        .qpll0reset     (qpll0reset),
        .qpll0lock      (qpll0lock),
        .qpll0outclk    (qpll0clk),
        .qpll0outrefclk (qpll0refclk)
    );

    // ---- channels ----
    wire       gttxreset, gtrxreset, txprogdivreset, rxprogdivreset;
    wire       txuserrdy, rxuserrdy;
    wire [3:0] gtpowergood, txpmaresetdone, rxpmaresetdone;
    wire [3:0] txresetdone, rxresetdone, txoutclk, rxoutclk;
    wire       txusrclk, txusrclk2, rxusrclk, rxusrclk2;

    genvar m;
    generate for (m = 0; m < 4; m = m + 1) begin : g_ch
        gtye4_channel_100g u_ch (
            .drpclk          (drpclk),
            .qpll0clk        (qpll0clk),
            .qpll0refclk     (qpll0refclk),
            .gtyrxp          (gtyrxp[m]),
            .gtyrxn          (gtyrxn[m]),
            .gtytxp          (gtytxp[m]),
            .gtytxn          (gtytxn[m]),
            .gttxreset       (gttxreset),
            .gtrxreset       (gtrxreset),
            .txprogdivreset  (txprogdivreset),
            .rxprogdivreset  (rxprogdivreset),
            .txuserrdy       (txuserrdy),
            .rxuserrdy       (rxuserrdy),
            .gtpowergood     (gtpowergood[m]),
            .txpmaresetdone  (txpmaresetdone[m]),
            .rxpmaresetdone  (rxpmaresetdone[m]),
            .txresetdone     (txresetdone[m]),
            .rxresetdone     (rxresetdone[m]),
            .txoutclk        (txoutclk[m]),
            .rxoutclk        (rxoutclk[m]),
            .txusrclk        (txusrclk),
            .txusrclk2       (txusrclk2),
            .rxusrclk        (rxusrclk),
            .rxusrclk2       (rxusrclk2),
            .txdata          (gt_txdata[128*m +: 128]),
            .txheader        (gt_txheader[6*m +: 6]),
            .rxdata          (gt_rxdata[128*m +: 128]),
            .rxheader        (gt_rxheader[6*m +: 6]),
            .rxdatavalid     (),
            .rxheadervalid   (),
            .rxgearboxslip   (gt_rxslip[m]),
            .loopback        (loopback),
            .txpolarity      (txpolarity[m]),
            .rxpolarity      (rxpolarity[m]),
            .txinhibit       (1'b0),
            .rxlpmen         (rxlpmen),
            .txdiffctrl      (5'h18),
            .txmaincursor    (7'h50),
            .txpostcursor    (5'h00),
            .txprecursor     (5'h00),
            .rxcdrlock       (rxcdrlock[m])
        );
    end endgenerate

    // ---- user clocks: lane CLK_LANE's out clocks, /1 and /2 ----
    wire tx_uclk_rst = !(&txpmaresetdone);
    wire rx_uclk_rst = !(&rxpmaresetdone);

    BUFG_GT u_txusrclk (
        .I (txoutclk[CLK_LANE]), .CE (1'b1), .CEMASK (1'b0), .CLR (tx_uclk_rst),
        .CLRMASK (1'b0), .DIV (3'd0), .O (txusrclk)
    );
    BUFG_GT u_txusrclk2 (
        .I (txoutclk[CLK_LANE]), .CE (1'b1), .CEMASK (1'b0), .CLR (tx_uclk_rst),
        .CLRMASK (1'b0), .DIV (3'd1), .O (txusrclk2)
    );
    BUFG_GT u_rxusrclk (
        .I (rxoutclk[CLK_LANE]), .CE (1'b1), .CEMASK (1'b0), .CLR (rx_uclk_rst),
        .CLRMASK (1'b0), .DIV (3'd0), .O (rxusrclk)
    );
    BUFG_GT u_rxusrclk2 (
        .I (rxoutclk[CLK_LANE]), .CE (1'b1), .CEMASK (1'b0), .CLR (rx_uclk_rst),
        .CLRMASK (1'b0), .DIV (3'd1), .O (rxusrclk2)
    );
    assign tx_clk = txusrclk2;
    assign rx_clk = rxusrclk2;

    (* ASYNC_REG = "TRUE" *) reg [1:0] tx_act, rx_act;
    always @(posedge txusrclk2 or posedge tx_uclk_rst)
        if (tx_uclk_rst) tx_act <= 2'b00; else tx_act <= {tx_act[0], 1'b1};
    always @(posedge rxusrclk2 or posedge rx_uclk_rst)
        if (rx_uclk_rst) rx_act <= 2'b00; else rx_act <= {rx_act[0], 1'b1};

    // ---- reset sequence (all 4 lanes together) ----
    gt10g_reset #(
        .HOLD_CYCLES    (HOLD_CYCLES),
        .TIMEOUT_CYCLES (TIMEOUT_CYCLES)
    ) u_reset (
        .clk              (drpclk),
        .rst              (rst),
        .tx_restart       (1'b0),
        .rx_restart       (rx_restart),
        .gtpowergood      (&gtpowergood),
        .qpll0lock        (qpll0lock),
        .tx_usrclk_active (tx_act[1]),
        .rx_usrclk_active (rx_act[1]),
        .txresetdone      (&txresetdone),
        .rxresetdone      (&rxresetdone),
        .qpll0reset       (qpll0reset),
        .gttxreset        (gttxreset),
        .gtrxreset        (gtrxreset),
        .txprogdivreset   (txprogdivreset),
        .rxprogdivreset   (rxprogdivreset),
        .txuserrdy        (txuserrdy),
        .rxuserrdy        (rxuserrdy),
        .tx_done          (tx_done),
        .rx_done          (rx_done)
    );

    // ---- domain resets: async assert, release synchronized ----
    (* ASYNC_REG = "TRUE" *) reg [2:0] tx_rs, rx_rs;
    always @(posedge txusrclk2 or negedge tx_done)
        if (!tx_done) tx_rs <= 3'b000; else tx_rs <= {tx_rs[1:0], 1'b1};
    always @(posedge rxusrclk2 or negedge rx_done)
        if (!rx_done) rx_rs <= 3'b000; else rx_rs <= {rx_rs[1:0], 1'b1};
    assign tx_rst_n = tx_rs[2];
    assign rx_rst_n = rx_rs[2];

endmodule
