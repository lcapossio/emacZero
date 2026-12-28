// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// h_eth100g_loop.v - cocotb harness: eth_mac_100g_tx into eth_mac_100g_rx on
// one clock. USE_PCS = 0: blocks go straight across, paced by ready_in (the
// PCS stand-in). USE_PCS = 1: through pcs100g_tx and pcs100g_rx with the GT
// words wired straight across (no skew; the PCS tests cover that).
// eth100g_line_inject sits between the TX MAC and the PCS.
// Verilog 2001
// =============================================================================

module h_eth100g_loop #(
    parameter USE_PCS   = 0,
    parameter DIC_MAX   = 7,
    parameter AM_FRAMES = 16
) (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          ready_in,
    input  wire          link_ok,
    input  wire          line_inj,      // rising edge: one line bit error

    input  wire [511:0]  s_data,
    input  wire          s_valid,
    output wire          s_ready,
    input  wire          s_sop,
    input  wire [2:0]    s_sop_seg,
    input  wire          s_eop,
    input  wire [2:0]    s_eop_seg,
    input  wire [3:0]    s_eop_nb,
    input  wire          s_err,

    output wire [511:0]  m_data,
    output wire          m_valid,
    output wire          m_sop,
    output wire [2:0]    m_sop_seg,
    output wire          m_eop,
    output wire [2:0]    m_eop_seg,
    output wire [3:0]    m_eop_nb,
    output wire          m_err,
    output wire          stat_crc_err,
    output wire          aligned
);

    wire         tx_ready;
    wire [15:0]  tx_hdr;
    wire [511:0] tx_pay, tx_pay_i;
    wire         rx_valid;
    wire [15:0]  rx_hdr;
    wire [511:0] rx_pay;
    wire         rx_aligned, rx_hi_ber;

    eth_mac_100g_tx #(.DIC_MAX(DIC_MAX)) u_mtx (
        .clk(clk), .rst_n(rst_n),
        .s_data(s_data), .s_valid(s_valid), .s_ready(s_ready),
        .s_sop(s_sop), .s_sop_seg(s_sop_seg), .s_eop(s_eop),
        .s_eop_seg(s_eop_seg), .s_eop_nb(s_eop_nb), .s_err(s_err),
        .pcs_ready(tx_ready), .out_hdr(tx_hdr), .out_pay(tx_pay)
    );

    eth100g_line_inject u_inj (
        .clk(clk), .rst_n(rst_n), .inj(line_inj), .take(tx_ready),
        .hdr(tx_hdr), .pay_in(tx_pay), .pay_out(tx_pay_i)
    );

    generate if (USE_PCS) begin : g_pcs
        wire [511:0] gt_data;
        wire [23:0]  gt_hdr;
        wire [3:0]   slip;
        wire [3:0]   blk, aml;
        wire [19:0]  bip;
        wire         dsk;
        pcs100g_tx #(.AM_FRAMES(AM_FRAMES)) u_ptx (
            .clk(clk), .rst_n(rst_n),
            .in_hdr(tx_hdr), .in_pay(tx_pay_i), .in_ready(tx_ready),
            .gt_txdata(gt_data), .gt_txheader(gt_hdr)
        );
        pcs100g_rx #(.AM_FRAMES(AM_FRAMES), .SLIP_WAIT(8),
                     .BER_CYCLES(2000)) u_prx (
            .clk(clk), .rst_n(rst_n),
            .gt_rxdata(gt_data), .gt_rxheader(gt_hdr), .gt_rxslip(slip),
            .out_valid(rx_valid), .out_hdr(rx_hdr), .out_pay(rx_pay),
            .block_lock(blk), .am_lock(aml), .aligned(rx_aligned),
            .hi_ber(rx_hi_ber), .bip_err(bip), .deskew_err(dsk)
        );
    end else begin : g_direct
        assign tx_ready   = ready_in;
        assign rx_valid   = ready_in;
        assign rx_hdr     = tx_hdr;
        assign rx_pay     = tx_pay_i;
        assign rx_aligned = link_ok;
        assign rx_hi_ber  = 1'b0;
    end endgenerate

    assign aligned = rx_aligned;

    eth_mac_100g_rx u_mrx (
        .clk(clk), .rst_n(rst_n),
        .in_valid(rx_valid), .in_hdr(rx_hdr), .in_pay(rx_pay),
        .aligned(rx_aligned), .hi_ber(rx_hi_ber),
        .m_data(m_data), .m_valid(m_valid), .m_sop(m_sop),
        .m_sop_seg(m_sop_seg), .m_eop(m_eop), .m_eop_seg(m_eop_seg),
        .m_eop_nb(m_eop_nb), .m_err(m_err), .stat_crc_err(stat_crc_err)
    );

endmodule
