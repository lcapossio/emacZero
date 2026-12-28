// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// eth100g_test_chk.v - Checker for the frames of eth100g_test_gen.v on the
// 512-bit segmented output of eth_mac_100g_rx, at line rate.
//
// Every 64-bit word of a frame is compared with the generator's layout
// (word 0: only the 16'hC0DE marker; seq and len are taken from it), only
// the valid bytes of the last word. A frame is good when every word matches,
// m_err is low and the byte count equals the len in word 0; otherwise bad.
// Each good frame's seq is compared with the previous frame's + 1 (a bad
// frame counts as the expected one): a difference counts one gap (lost
// frames, e.g. across a link drop).
// proto counts beats that break the interface rules (a start inside a
// frame, an end outside one); such a frame counts as bad.
//
// Three register stages: input, per-segment classification, compare; the
// counters follow. Counters wrap; clr (synchronous) zeroes them.
// Verilog 2001
// =============================================================================

module eth100g_test_chk (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         clr,

    input  wire [511:0] m_data,
    input  wire         m_valid,
    input  wire         m_sop,
    input  wire [2:0]   m_sop_seg,
    input  wire         m_eop,
    input  wire [2:0]   m_eop_seg,
    input  wire [3:0]   m_eop_nb,
    input  wire         m_err,

    output reg  [31:0]  good,
    output reg  [31:0]  bad,
    output reg  [31:0]  errs,         // frames with m_err (also in bad)
    output reg  [31:0]  gaps,
    output reg  [15:0]  proto,
    output reg  [47:0]  good_bytes,   // without FCS
    output reg          good_p,       // one cycle per good frame
    output reg          bad_p         // one cycle per bad frame
);

    function [63:0] word;
        input [15:0] i;
        begin
            word = {~i, i ^ 16'h5A5A, ~i, i};
        end
    endfunction

    integer j;

    // =========================================================================
    // Stage 1: input register
    // =========================================================================
    reg [511:0] r_data;
    reg         r_v, r_sop, r_eop, r_err;
    reg [2:0]   r_ss, r_es;
    reg [3:0]   r_nb;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            r_v <= 1'b0; r_sop <= 1'b0; r_eop <= 1'b0; r_err <= 1'b0;
            r_ss <= 3'd0; r_es <= 3'd0; r_nb <= 4'd8; r_data <= 512'd0;
        end else begin
            r_v    <= m_valid;
            r_sop  <= m_valid && m_sop;
            r_eop  <= m_valid && m_eop;
            r_err  <= m_err;
            r_ss   <= m_sop_seg;
            r_es   <= m_eop_seg;
            r_nb   <= m_eop_nb;
            r_data <= m_data;
        end
    end

    // =========================================================================
    // Stage 2: classify segments: A = the frame open at the start of the
    // beat, B = a frame that starts in it
    // =========================================================================
    reg        open;
    reg [15:0] wA;

    wire endA  = open && r_eop && !(r_sop && r_es >= r_ss);   // A's end
    wire abA   = open && r_sop && !endA;                       // start inside A
    wire endB  = !open && r_sop && r_eop && (r_es >= r_ss);
    wire stray = r_eop && !open && !(r_sop && r_es >= r_ss);   // end, no frame
    wire contB = r_sop && !endB;                               // B stays open

    reg [7:0]   inA, inB;
    reg [127:0] idx;
    reg [63:0]  msk;           // byte enables
    reg [15:0]  bytes;
    always @* begin
        for (j = 0; j < 8; j = j + 1) begin
            inA[j] = open && (endA ? (j <= r_es) : abA ? (j < r_ss) : 1'b1);
            inB[j] = r_sop && (j >= r_ss) && (endB ? (j <= r_es) : 1'b1);
            idx[16*j +: 16] = inA[j] ? wA + j[15:0] : j[15:0] - {13'd0, r_ss};
            msk[8*j +: 8]   = ((endA || endB) && j[2:0] == r_es) ?
                              (8'hFF >> (4'd8 - r_nb)) : 8'hFF;
        end
        bytes = endA ? {wA[12:0] + {10'd0, r_es}, 3'd0} + {12'd0, r_nb}
                     : {10'd0, r_es - r_ss, 3'd0} + {12'd0, r_nb};
    end

    reg [511:0] p_data;
    reg [7:0]   p_inA, p_inB;
    reg [127:0] p_idx;
    reg [63:0]  p_msk;
    reg         p_endA, p_abA, p_endB, p_contB, p_err, p_proto;
    reg [2:0]   p_ss;
    reg [15:0]  p_bytes;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            open <= 1'b0; wA <= 16'd0;
            p_inA <= 8'd0; p_inB <= 8'd0;
            p_endA <= 1'b0; p_abA <= 1'b0; p_endB <= 1'b0;
            p_contB <= 1'b0; p_err <= 1'b0; p_proto <= 1'b0;
            p_ss <= 3'd0; p_bytes <= 16'd0; p_idx <= 128'd0; p_msk <= 64'd0;
            p_data <= 512'd0;
        end else begin
            p_data  <= r_data;
            p_inA   <= r_v ? inA : 8'd0;
            p_inB   <= r_v ? inB : 8'd0;
            p_idx   <= idx;
            p_msk   <= msk;
            p_endA  <= endA;
            p_abA   <= abA;
            p_endB  <= endB;
            p_contB <= contB;
            p_err   <= r_err;
            p_proto <= abA || stray;
            p_ss    <= r_ss;
            p_bytes <= bytes;
            if (r_v) begin
                open <= (open && !endA && !abA) || contB;
                wA   <= contB ? {12'd0, 4'd8 - {1'b0, r_ss}} : wA + 16'd8;
            end
        end
    end

    // =========================================================================
    // Stage 3: compare, complete frames
    // =========================================================================
    reg [7:0] ok;
    reg [63:0] m64, cm;
    always @* begin
        for (j = 0; j < 8; j = j + 1) begin
            m64 = {{8{p_msk[8*j+7]}}, {8{p_msk[8*j+6]}}, {8{p_msk[8*j+5]}},
                   {8{p_msk[8*j+4]}}, {8{p_msk[8*j+3]}}, {8{p_msk[8*j+2]}},
                   {8{p_msk[8*j+1]}}, {8{p_msk[8*j]}}};
            cm  = (p_idx[16*j +: 16] == 16'd0) ? (m64 & {16'hFFFF, 48'd0}) : m64;
            ok[j] = (((p_data[64*j +: 64] ^
                       ((p_idx[16*j +: 16] == 16'd0) ? {16'hC0DE, 48'd0}
                                                     : word(p_idx[16*j +: 16])))
                      & cm) == 64'd0);
        end
    end
    wire        badA = |(p_inA & ~ok);
    wire        badB = |(p_inB & ~ok);
    wire [47:0] w0B  = p_data[64*p_ss +: 48];

    reg [31:0] cur_seq;
    reg [15:0] cur_len;
    reg        cur_bad;
    reg        c_v, c_bad, c_err;
    reg [31:0] c_seq;
    reg [15:0] c_bytes;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cur_seq <= 32'd0; cur_len <= 16'd0; cur_bad <= 1'b0;
            c_v <= 1'b0; c_bad <= 1'b0; c_err <= 1'b0; c_seq <= 32'd0;
            c_bytes <= 16'd0;
        end else begin
            c_v <= p_endA || p_abA || p_endB;
            if (p_endA || p_abA) begin
                c_bad   <= cur_bad || badA || p_abA || p_err || (p_bytes != cur_len);
                c_err   <= p_endA && p_err;
                c_seq   <= cur_seq;
                c_bytes <= p_bytes;
            end else begin
                c_bad   <= badB || p_err || (p_bytes != w0B[47:32]);
                c_err   <= p_err;
                c_seq   <= w0B[31:0];
                c_bytes <= p_bytes;
            end
            if (p_contB) begin
                cur_seq <= w0B[31:0];
                cur_len <= w0B[47:32];
                cur_bad <= badB;
            end else if (|p_inA) begin
                cur_bad <= cur_bad || badA;
            end
        end
    end

    // =========================================================================
    // Counters
    // =========================================================================
    reg        have_last;
    reg [31:0] last_seq;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            good <= 32'd0; bad <= 32'd0; errs <= 32'd0; gaps <= 32'd0;
            proto <= 16'd0; good_bytes <= 48'd0; good_p <= 1'b0; bad_p <= 1'b0;
            have_last <= 1'b0; last_seq <= 32'd0;
        end else begin
            good_p <= c_v && !c_bad;
            bad_p  <= c_v && c_bad;
            if (clr) begin
                good <= 32'd0; bad <= 32'd0; errs <= 32'd0; gaps <= 32'd0;
                proto <= 16'd0; good_bytes <= 48'd0; have_last <= 1'b0;
            end else begin
                if (p_proto) proto <= proto + 16'd1;
                if (c_v) begin
                    if (c_bad) bad <= bad + 32'd1;
                    else begin
                        good       <= good + 32'd1;
                        good_bytes <= good_bytes + {32'd0, c_bytes};
                    end
                    if (c_err) errs <= errs + 32'd1;
                    // a bad frame's seq may be damaged: take it as the
                    // expected one
                    if (!c_bad) begin
                        if (have_last && c_seq != last_seq + 32'd1)
                            gaps <= gaps + 32'd1;
                        have_last <= 1'b1;
                        last_seq  <= c_seq;
                    end else begin
                        last_seq  <= last_seq + 32'd1;
                    end
                end
            end
        end
    end

endmodule
