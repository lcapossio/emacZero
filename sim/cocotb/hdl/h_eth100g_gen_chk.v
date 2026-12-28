// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// h_eth100g_gen_chk.v - cocotb harness for the KCU116 100G test path:
// eth100g_test_gen -> h_eth100g_loop (MACs, optionally the PCS) ->
// eth100g_test_chk, on one clock.
// Verilog 2001
// =============================================================================

module h_eth100g_gen_chk #(
    parameter USE_PCS   = 0,
    parameter AM_FRAMES = 16
) (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         ready_in,
    input  wire         link_ok,
    input  wire         en,
    input  wire [15:0]  len_max,
    input  wire         sweep,
    input  wire         inject,
    input  wire         line_inj,
    input  wire         clr,

    output wire [31:0]  frames,
    output wire [31:0]  good,
    output wire [31:0]  bad,
    output wire [31:0]  errs,
    output wire [31:0]  gaps,
    output wire [15:0]  proto,
    output wire [47:0]  good_bytes,
    output wire         aligned
);

    wire [511:0] s_data, m_data;
    wire         s_valid, s_ready, s_sop, s_eop, m_valid, m_sop, m_eop, m_err;
    wire [2:0]   s_ss, s_es, m_ss, m_es;
    wire [3:0]   s_nb, m_nb;

    eth100g_test_gen u_gen (
        .clk(clk), .rst_n(rst_n), .en(en), .len_max(len_max), .sweep(sweep),
        .inject(inject),
        .s_data(s_data), .s_valid(s_valid), .s_ready(s_ready),
        .s_sop(s_sop), .s_sop_seg(s_ss), .s_eop(s_eop), .s_eop_seg(s_es),
        .s_eop_nb(s_nb), .frames(frames)
    );

    h_eth100g_loop #(.USE_PCS(USE_PCS), .AM_FRAMES(AM_FRAMES)) u_loop (
        .clk(clk), .rst_n(rst_n), .ready_in(ready_in), .link_ok(link_ok),
        .line_inj(line_inj),
        .s_data(s_data), .s_valid(s_valid), .s_ready(s_ready),
        .s_sop(s_sop), .s_sop_seg(s_ss), .s_eop(s_eop), .s_eop_seg(s_es),
        .s_eop_nb(s_nb), .s_err(1'b0),
        .m_data(m_data), .m_valid(m_valid), .m_sop(m_sop),
        .m_sop_seg(m_ss), .m_eop(m_eop), .m_eop_seg(m_es), .m_eop_nb(m_nb),
        .m_err(m_err), .stat_crc_err(), .aligned(aligned)
    );

    eth100g_test_chk u_chk (
        .clk(clk), .rst_n(rst_n), .clr(clr),
        .m_data(m_data), .m_valid(m_valid), .m_sop(m_sop),
        .m_sop_seg(m_ss), .m_eop(m_eop), .m_eop_seg(m_es), .m_eop_nb(m_nb),
        .m_err(m_err),
        .good(good), .bad(bad), .errs(errs), .gaps(gaps), .proto(proto),
        .good_bytes(good_bytes), .good_p(), .bad_p()
    );

endmodule
