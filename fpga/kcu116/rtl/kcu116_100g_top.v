// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// kcu116_100g_top.v - 100GBASE-R (CAUI-4, no RS-FEC) on the four SFP28 cages
// of the AMD KCU116 (XCKU5P), one 25.78125 Gb/s lane per cage, as a loopback
// test: every cage needs a loopback (SFP28 loopback modules, or TX to RX
// fibres), or the GTs loop back internally (EIO LOOPBACK).
//
//   eth100g_test_gen -> eth_mac_100g_tx -> eth100g_line_inject ->
//   pcs100g_tx -> gt100g_quad (4 x GTYE4, 64B66B async gearbox) -> SFP0..3
//   SFP0..3 -> gt100g_quad -> pcs100g_rx -> eth_mac_100g_rx ->
//   eth100g_test_chk
//
// No AMD IP: the clean-room PCS and MAC (rtl/pcs100g*.v, rtl/eth_mac_100g*.v,
// rtl/eth100g_crc.v) and the GTYE4_COMMON / GTYE4_CHANNEL primitives
// instantiated directly (gtye4_common_100g.v, gtye4_channel_100g.v), reset by
// fpga/zcu106/rtl/gt10g_reset.v.
//
// Clocks:
//   clk_50   SYSCLK_300 / 6, free-running: GT DRP / reset clock, EIO
//            control synchronizers, LEDs
//   refclk   USER_MGT_SI570 156.25 MHz (its power-up frequency), Quad 226
//            MGTREFCLK1 -> QPLL0 of the same quad (GTREFCLK01);
//            QPLL0 12.890625 GHz (fractional-N x82.5)
//   tx_clk   195.3125 MHz, BUFG_GT /2 of lane 0's TXOUTCLK (TXUSRCLK2 of all
//            four lanes): generator, TX MAC, TX PCS
//   rx_clk   195.3125 MHz, BUFG_GT /2 of lane 0's RXOUTCLK (RXUSRCLK2 of all
//            four lanes; each lane's gearbox FIFO takes the phase difference
//            to its own recovered clock): RX PCS, RX MAC, checker
// The generator and checker run on the GT clocks, so there is no
// application clock and no clock crossing in the data path.
//
// Control and status over an fcapz EIO on USER3 (CHAIN 3); host side
// scripts/kcu116_100g_test.py.
// eio-write [63:0] (TCK domain; power-up value 0 = normal operation,
// generator off):
//   [2:0]  LOOPBACK ^ LOOPBACK_DEFAULT (0 normal, 2 near-end PMA, 1 near-end
//          PCS); do an RX restart ([4]) after a change
//   [3]    RX LPM (0 = DFE)      [4] RX path restart (rising edge)
//   [5]    full GT reset (level)  [6] generator on
//   [7]    length sweep (60 .. [31:16])
//   [8]    inject a payload bit error at the generator (rising edge: the
//          checker's payload compare sees it, the FCS covers it)
//   [9]    inject a line bit error after the TX MAC (rising edge: the RX
//          MAC's FCS check sees it, m_err)
//   [10]   clear the checker and PCS counters (level)
//   [11]   lasers off (TX_DISABLE_B low on all cages)
//   [15:12] TX polarity per lane   [19:16] RX polarity per lane
//   [47:32] frame length in bytes without FCS (60..65535; below 60 reads as
//          60); static: change it with the generator off
//   [63:48] unused
// eio-read [IN_W-1:0]: see the probe assignment at the bottom of this file.
// Counters cross from their clock domains unsynchronized: read twice if a
// value must be exact.
//
// LEDs: 0 QPLL0 lock   1 TX reset done
//       2 RX reset done
//       3 block lock on all four lanes
//       4 PCS aligned (blinks with a high BER)
//       5 good test frame in the last ~0.1 s
//       6 bad test frame since the last clear (sticky)
//       7 heartbeat (clk_50)
// Verilog 2001
// =============================================================================

module kcu116_100g_top #(
    parameter [2:0] LOOPBACK_DEFAULT = 3'b000
) (
    input  wire       SYSCLK_300_P,          // 300 MHz
    input  wire       SYSCLK_300_N,
    input  wire       CPU_RESET,             // active high

    input  wire       SFP_REFCLK_P,          // 156.25 MHz
    input  wire       SFP_REFCLK_N,
    output wire [3:0] SFP_TX_P,
    output wire [3:0] SFP_TX_N,
    input  wire [3:0] SFP_RX_P,
    input  wire [3:0] SFP_RX_N,
    output wire [3:0] SFP_TX_DISABLE_B,      // high = laser on

    output wire [7:0] LED
);

    // =========================================================================
    // Free-running 50 MHz control clock and reset
    // =========================================================================
    wire clk_300_ibuf, clk_50;

    IBUFDS u_sysclk_ibuf (
        .I  (SYSCLK_300_P),
        .IB (SYSCLK_300_N),
        .O  (clk_300_ibuf)
    );

    BUFGCE_DIV #(.BUFGCE_DIVIDE(6)) u_clk_50_buf (
        .I   (clk_300_ibuf),
        .CE  (1'b1),
        .CLR (1'b0),
        .O   (clk_50)
    );

    (* ASYNC_REG = "TRUE" *) reg [2:0] rst50_sync;
    always @(posedge clk_50 or posedge CPU_RESET) begin
        if (CPU_RESET) rst50_sync <= 3'b000;
        else           rst50_sync <= {rst50_sync[1:0], 1'b1};
    end
    wire rst_50 = !rst50_sync[2];

    // =========================================================================
    // EIO
    // =========================================================================
    localparam IN_W = 512;
    wire [63:0]     ctrl;
    wire [IN_W-1:0] probe;

    fcapz_eio_xilinxus #(
        .IN_W  (IN_W),
        .OUT_W (64),
        .CHAIN (3)
    ) u_eio (
        .probe_in  (probe),
        .probe_out (ctrl)
    );

    // clk_50 side: resets, restart, lasers
    (* ASYNC_REG = "TRUE" *) reg [1:0] s50_gtr, s50_rxr;
    reg rxr_d;
    always @(posedge clk_50) begin
        s50_gtr <= {s50_gtr[0], ctrl[5]};
        s50_rxr <= {s50_rxr[0], ctrl[4]};
        rxr_d   <= s50_rxr[1];
    end
    wire rx_restart = s50_rxr[1] && !rxr_d;

    // =========================================================================
    // Reference clock and the transceiver quad
    // =========================================================================
    wire refclk, refclk_div2;

    IBUFDS_GTE4 #(
        .REFCLK_EN_TX_PATH  (1'b0),
        .REFCLK_HROW_CK_SEL (2'b00),     // ODIV2 = O (for the frequency meter)
        .REFCLK_ICNTL_RX    (2'b00)
    ) u_refclk_ibuf (
        .I     (SFP_REFCLK_P),
        .IB    (SFP_REFCLK_N),
        .CEB   (1'b0),
        .O     (refclk),
        .ODIV2 (refclk_div2)
    );

    wire refclk_fab;
    BUFG_GT u_refclk_fab (
        .I (refclk_div2), .CE (1'b1), .CEMASK (1'b0), .CLR (1'b0),
        .CLRMASK (1'b0), .DIV (3'd0), .O (refclk_fab)
    );

    wire         tx_clk, tx_rst_n, rx_clk, rx_rst_n;
    wire [511:0] gt_txdata, gt_rxdata;
    wire [23:0]  gt_txheader, gt_rxheader;
    wire [3:0]   gt_rxslip, rxcdrlock;
    wire         qpll0lock, tx_done, rx_done;
    reg  [3:0]   txpol, rxpol;

    gt100g_quad #(
        .QPLL0_REFCLK_SEL (3'b010),      // GTREFCLK01 = MGTREFCLK1
        .CLK_LANE         (0)
    ) u_quad (
        .drpclk      (clk_50),
        .rst         (rst_50 || s50_gtr[1]),
        .gtrefclk00  (1'b0),
        .gtrefclk01  (refclk),
        .gtyrxp      (SFP_RX_P),
        .gtyrxn      (SFP_RX_N),
        .gtytxp      (SFP_TX_P),
        .gtytxn      (SFP_TX_N),
        .tx_clk      (tx_clk),
        .tx_rst_n    (tx_rst_n),
        .gt_txdata   (gt_txdata),
        .gt_txheader (gt_txheader),
        .rx_clk      (rx_clk),
        .rx_rst_n    (rx_rst_n),
        .gt_rxdata   (gt_rxdata),
        .gt_rxheader (gt_rxheader),
        .gt_rxslip   (gt_rxslip),
        .loopback    (ctrl[2:0] ^ LOOPBACK_DEFAULT),
        .rxlpmen     (ctrl[3]),
        .txpolarity  (txpol),
        .rxpolarity  (rxpol),
        .rx_restart  (rx_restart),
        .qpll0lock   (qpll0lock),
        .tx_done     (tx_done),
        .rx_done     (rx_done),
        .rxcdrlock   (rxcdrlock)
    );

    // =========================================================================
    // TX: generator -> MAC -> line error injector -> PCS (tx_clk)
    // =========================================================================
    (* ASYNC_REG = "TRUE" *) reg [3:0] s_tx0, s_tx1;   // en, sweep, inj, line inj
    (* ASYNC_REG = "TRUE" *) reg [3:0] s_txp0;
    always @(posedge tx_clk) begin
        s_tx0  <= {ctrl[9], ctrl[8], ctrl[7], ctrl[6]};
        s_tx1  <= s_tx0;
        s_txp0 <= ctrl[15:12];
        txpol  <= s_txp0;
    end

    wire [511:0] s_data;
    wire         s_valid, s_ready, s_sop, s_eop;
    wire [2:0]   s_ss, s_es;
    wire [3:0]   s_nb;
    wire [31:0]  gen_frames;

    eth100g_test_gen u_gen (
        .clk       (tx_clk),
        .rst_n     (tx_rst_n),
        .en        (s_tx1[0]),
        .len_max   (ctrl[47:32]),
        .sweep     (s_tx1[1]),
        .inject    (s_tx1[2]),
        .s_data    (s_data),
        .s_valid   (s_valid),
        .s_ready   (s_ready),
        .s_sop     (s_sop),
        .s_sop_seg (s_ss),
        .s_eop     (s_eop),
        .s_eop_seg (s_es),
        .s_eop_nb  (s_nb),
        .frames    (gen_frames)
    );

    wire         pcs_ready;
    wire [15:0]  mac_hdr;
    wire [511:0] mac_pay, mac_pay_i;

    eth_mac_100g_tx u_mac_tx (
        .clk       (tx_clk),
        .rst_n     (tx_rst_n),
        .s_data    (s_data),
        .s_valid   (s_valid),
        .s_ready   (s_ready),
        .s_sop     (s_sop),
        .s_sop_seg (s_ss),
        .s_eop     (s_eop),
        .s_eop_seg (s_es),
        .s_eop_nb  (s_nb),
        .s_err     (1'b0),
        .pcs_ready (pcs_ready),
        .out_hdr   (mac_hdr),
        .out_pay   (mac_pay)
    );

    eth100g_line_inject u_inj (
        .clk     (tx_clk),
        .rst_n   (tx_rst_n),
        .inj     (s_tx1[3]),
        .take    (pcs_ready),
        .hdr     (mac_hdr),
        .pay_in  (mac_pay),
        .pay_out (mac_pay_i)
    );

    pcs100g_tx u_pcs_tx (
        .clk         (tx_clk),
        .rst_n       (tx_rst_n),
        .in_hdr      (mac_hdr),
        .in_pay      (mac_pay_i),
        .in_ready    (pcs_ready),
        .gt_txdata   (gt_txdata),
        .gt_txheader (gt_txheader)
    );

    // =========================================================================
    // RX: PCS -> MAC -> checker (rx_clk)
    // =========================================================================
    (* ASYNC_REG = "TRUE" *) reg [1:0] s_clr;
    (* ASYNC_REG = "TRUE" *) reg [3:0] s_rxp0;
    always @(posedge rx_clk) begin
        s_clr  <= {s_clr[0], ctrl[10]};
        s_rxp0 <= ctrl[19:16];
        rxpol  <= s_rxp0;
    end
    wire clr = s_clr[1];

    wire         pcs_valid, aligned, hi_ber, deskew_err;
    wire [15:0]  pcs_hdr;
    wire [511:0] pcs_pay;
    wire [3:0]   block_lock, am_lock;
    wire [19:0]  bip_err;

    pcs100g_rx u_pcs_rx (
        .clk        (rx_clk),
        .rst_n      (rx_rst_n),
        .gt_rxdata  (gt_rxdata),
        .gt_rxheader(gt_rxheader),
        .gt_rxslip  (gt_rxslip),
        .out_valid  (pcs_valid),
        .out_hdr    (pcs_hdr),
        .out_pay    (pcs_pay),
        .block_lock (block_lock),
        .am_lock    (am_lock),
        .aligned    (aligned),
        .hi_ber     (hi_ber),
        .bip_err    (bip_err),
        .deskew_err (deskew_err)
    );

    wire [511:0] m_data;
    wire         m_valid, m_sop, m_eop, m_err, crc_err;
    wire [2:0]   m_ss, m_es;
    wire [3:0]   m_nb;

    eth_mac_100g_rx u_mac_rx (
        .clk          (rx_clk),
        .rst_n        (rx_rst_n),
        .in_valid     (pcs_valid),
        .in_hdr       (pcs_hdr),
        .in_pay       (pcs_pay),
        .aligned      (aligned),
        .hi_ber       (hi_ber),
        .m_data       (m_data),
        .m_valid      (m_valid),
        .m_sop        (m_sop),
        .m_sop_seg    (m_ss),
        .m_eop        (m_eop),
        .m_eop_seg    (m_es),
        .m_eop_nb     (m_nb),
        .m_err        (m_err),
        .stat_crc_err (crc_err)
    );

    wire [31:0] good, bad, errs, gaps;
    wire [15:0] proto;
    wire [47:0] good_bytes;
    wire        good_p, bad_p;

    eth100g_test_chk u_chk (
        .clk        (rx_clk),
        .rst_n      (rx_rst_n),
        .clr        (clr),
        .m_data     (m_data),
        .m_valid    (m_valid),
        .m_sop      (m_sop),
        .m_sop_seg  (m_ss),
        .m_eop      (m_eop),
        .m_eop_seg  (m_es),
        .m_eop_nb   (m_nb),
        .m_err      (m_err),
        .good       (good),
        .bad        (bad),
        .errs       (errs),
        .gaps       (gaps),
        .proto      (proto),
        .good_bytes (good_bytes),
        .good_p     (good_p),
        .bad_p      (bad_p)
    );

    // PCS statistics (rx_clk): FCS errors, BIP errors (all lanes summed,
    // and which lanes had any), alignment losses, deskew errors
    reg [31:0] crc_cnt, bip_cnt;
    reg [19:0] bip_lanes;
    reg [15:0] align_loss, dsk_cnt;
    reg        al_d, bad_seen;
    reg [4:0]  bip_pop;
    integer    b;
    always @* begin
        bip_pop = 5'd0;
        for (b = 0; b < 20; b = b + 1) bip_pop = bip_pop + {4'd0, bip_err[b]};
    end
    always @(posedge rx_clk or negedge rx_rst_n) begin
        if (!rx_rst_n) begin
            crc_cnt <= 32'd0; bip_cnt <= 32'd0; bip_lanes <= 20'd0;
            align_loss <= 16'd0; dsk_cnt <= 16'd0; al_d <= 1'b0;
            bad_seen <= 1'b0;
        end else begin
            al_d <= aligned;
            if (clr) begin
                crc_cnt <= 32'd0; bip_cnt <= 32'd0; bip_lanes <= 20'd0;
                align_loss <= 16'd0; dsk_cnt <= 16'd0; bad_seen <= 1'b0;
            end else begin
                if (crc_err)          crc_cnt    <= crc_cnt + 32'd1;
                bip_cnt   <= bip_cnt + {27'd0, bip_pop};
                bip_lanes <= bip_lanes | bip_err;
                if (al_d && !aligned) align_loss <= align_loss + 16'd1;
                if (deskew_err)       dsk_cnt    <= dsk_cnt + 16'd1;
                if (bad_p)            bad_seen   <= 1'b1;
            end
        end
    end

    // =========================================================================
    // Frequency meters: cycles per 2^22 clk_50 cycles (83.9 ms window);
    // 156.25 MHz reads about 13,107,200, 195.3125 MHz about 16,384,000
    // =========================================================================
    reg [21:0] fm_div = 22'd0;
    reg        fm_tog = 1'b0;
    always @(posedge clk_50) begin
        fm_div <= fm_div + 22'd1;
        if (fm_div == 22'h3FFFFF) fm_tog <= ~fm_tog;
    end

    wire [24:0] fm_ref, fm_tx, fm_rx;
    freq_meter_100g u_fm_ref (.clk (refclk_fab), .tog (fm_tog), .meas (fm_ref));
    freq_meter_100g u_fm_tx  (.clk (tx_clk),     .tog (fm_tog), .meas (fm_tx));
    freq_meter_100g u_fm_rx  (.clk (rx_clk),     .tog (fm_tog), .meas (fm_rx));

    // =========================================================================
    // LEDs and lasers
    // =========================================================================
    // good frame seen: a toggle per good frame, stretched to ~0.1 s on clk_50
    reg good_tog;
    always @(posedge rx_clk or negedge rx_rst_n)
        if (!rx_rst_n) good_tog <= 1'b0;
        else if (good_p) good_tog <= ~good_tog;
    (* ASYNC_REG = "TRUE" *) reg [2:0] s_gt;
    reg [22:0] good_led_cnt;
    always @(posedge clk_50) begin
        s_gt <= {s_gt[1:0], good_tog};
        if (s_gt[2] != s_gt[1]) good_led_cnt <= 23'h7FFFFF;
        else if (good_led_cnt != 23'd0) good_led_cnt <= good_led_cnt - 23'd1;
    end

    reg [25:0] hb = 26'd0;
    always @(posedge clk_50) hb <= hb + 26'd1;

    assign LED = {hb[25], bad_seen, good_led_cnt != 23'd0,
                  aligned && (!hi_ber || hb[22]), &block_lock,
                  rx_done, tx_done, qpll0lock};

    assign SFP_TX_DISABLE_B = {4{!ctrl[11]}};

    // =========================================================================
    // EIO status (eio-read), 512 bits:
    //   [31:0]    {16'h100E marker, 16'd1 layout}
    //   [63:32]   status: [32] qpll0lock [33] tx_done [34] rx_done
    //             [36:35] 0 [37] aligned [38] hi_ber
    //             [39] bad_seen [43:40] block_lock [47:44] am_lock
    //             [51:48] rxcdrlock [55:52] TX polarity [59:56] RX polarity
    //             [62:60] LOOPBACK
    //   [95:64]   generator frames (tx_clk)
    //   [127:96]  good frames      [159:128] bad frames
    //   [191:160] frames with m_err (FCS / decode errors)
    //   [223:192] sequence gaps    [239:224] interface protocol errors
    //   [255:240] alignment losses [303:256] good bytes (no FCS)
    //   [319:304] deskew errors    [351:320] FCS errors (stat_crc_err)
    //   [383:352] BIP errors (all lanes)   [403:384] lanes with BIP errors
    //   [415:404] 0
    //   [440:416] refclk meter  [472:448] tx_clk meter  [504:480] rx_clk meter
    // =========================================================================
    assign probe = {
        7'd0, fm_rx, 7'd0, fm_tx, 7'd0, fm_ref,
        12'd0, bip_lanes, bip_cnt, crc_cnt, dsk_cnt, good_bytes,
        align_loss, proto, gaps, errs, bad, good, gen_frames,
        1'b0, ctrl[2:0] ^ LOOPBACK_DEFAULT, rxpol, txpol, rxcdrlock,
        am_lock, block_lock,
        bad_seen, hi_ber, aligned, 2'b00, rx_done, tx_done,
        qpll0lock,
        16'h100E, 16'd1
    };

endmodule

// Cycles of clk per window; the window is a toggle from another clock
// domain, synchronized here. Holds the last count for a whole window.
module freq_meter_100g (
    input  wire        clk,
    input  wire        tog,
    output reg  [24:0] meas
);
    (* ASYNC_REG = "TRUE" *) reg [2:0] s = 3'd0;
    reg [24:0] cnt = 25'd0;
    initial meas = 25'd0;
    always @(posedge clk) begin
        s <= {s[1:0], tog};
        if (s[2] != s[1]) begin
            meas <= cnt;
            cnt  <= 25'd1;
        end else if (cnt != 25'h1FFFFFF) begin
            cnt  <= cnt + 25'd1;
        end
    end
endmodule
