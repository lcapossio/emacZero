// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// h_pcs100g_loop.v - cocotb harness: pcs100g_tx and pcs100g_rx side by side
// on one clock, not connected; the test carries the GT words between them
// through a bit-level channel model (skew, lane swap, errors, RXGEARBOXSLIP).
// Verilog 2001
// =============================================================================

module h_pcs100g_loop #(
    parameter AM_FRAMES    = 4,
    parameter SLIP_WAIT    = 8,
    parameter DESKEW_DEPTH = 32,
    parameter LANE_PERM    = 1,
    parameter BER_CYCLES   = 2000,
    parameter BER_COUNT    = 97
) (
    input  wire          clk,
    input  wire          rst_n,

    input  wire [15:0]   in_hdr,
    input  wire [511:0]  in_pay,
    output wire          in_ready,
    output wire [511:0]  gt_txdata,
    output wire [23:0]   gt_txheader,

    input  wire [511:0]  gt_rxdata,
    input  wire [23:0]   gt_rxheader,
    output wire [3:0]    gt_rxslip,
    output wire          out_valid,
    output wire [15:0]   out_hdr,
    output wire [511:0]  out_pay,
    output wire [3:0]    block_lock,
    output wire [3:0]    am_lock,
    output wire          aligned,
    output wire          hi_ber,
    output wire [19:0]   bip_err,
    output wire          deskew_err
);

    pcs100g_tx #(.AM_FRAMES(AM_FRAMES)) u_tx (
        .clk(clk), .rst_n(rst_n),
        .in_hdr(in_hdr), .in_pay(in_pay), .in_ready(in_ready),
        .gt_txdata(gt_txdata), .gt_txheader(gt_txheader)
    );

    pcs100g_rx #(
        .AM_FRAMES(AM_FRAMES), .SLIP_WAIT(SLIP_WAIT),
        .DESKEW_DEPTH(DESKEW_DEPTH), .LANE_PERM(LANE_PERM),
        .BER_CYCLES(BER_CYCLES), .BER_COUNT(BER_COUNT)
    ) u_rx (
        .clk(clk), .rst_n(rst_n),
        .gt_rxdata(gt_rxdata), .gt_rxheader(gt_rxheader), .gt_rxslip(gt_rxslip),
        .out_valid(out_valid), .out_hdr(out_hdr), .out_pay(out_pay),
        .block_lock(block_lock), .am_lock(am_lock), .aligned(aligned),
        .hi_ber(hi_ber), .bip_err(bip_err), .deskew_err(deskew_err)
    );

endmodule
