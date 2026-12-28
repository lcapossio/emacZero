// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// eth100g_crc.v - Ethernet CRC-32 over a 512-bit segmented stream: 8 segments
// of 8 bytes per beat, a frame starting at a segment boundary (sop_seg) and
// ending anywhere (eop_seg, eop_nb bytes of that segment), at most one start
// and one end per beat. Used by eth_mac_100g_tx (FCS) and eth_mac_100g_rx
// (check).
//
// Zero-initial-value form: the all-ones preset equals inverting the first 4
// bytes of the frame, after which leading zeros do not matter. Each segment's
// contribution is precomputed already shifted to the end of the beat
// (constant matrix per segment position), so a beat is one XOR plus one
// 512-bit shift of the running value. A frame that ends before the end of
// the beat carries Z trailing zero bytes, removed by multiplying by x^-8Z
// (6 conditional constant steps over two stages).
//
// crc is the CRC register at the end of the frame, before the final
// inversion: FCS = ~crc (byte i = bits 8i+7:8i), and a frame that includes
// a good FCS gives crc == 32'hDEBB20E3. Latency: crc_valid is high in the
// 4th enabled cycle after the beat with the end (read it when en is high).
//
// eop_nb = 0 is allowed with eop_seg = 0 only: the frame ended with the
// previous beat (eth_mac_100g_rx, FCS ending a block before /T/).
// Verilog 2001
// =============================================================================

module eth100g_crc (
    input  wire          clk,
    input  wire          rst_n,
    input  wire          en,

    input  wire [511:0]  data,       // segment j = [64j+63:64j], byte 0 first
    input  wire          sop,
    input  wire [2:0]    sop_seg,
    input  wire          eop,
    input  wire [2:0]    eop_seg,
    input  wire [3:0]    eop_nb,     // 0..8

    output reg           crc_valid,
    output reg  [31:0]   crc
);

    localparam [31:0] POLY = 32'hEDB88320;   // reflected

    // ------------------------------------------------------------------
    // Constant functions (bit-serial reference, evaluated at elaboration)
    // ------------------------------------------------------------------
    function [31:0] f_zero;                   // n zero bits forward
        input [31:0] c;
        input integer n;
        integer i;
        reg [31:0] x;
        begin
            x = c;
            for (i = 0; i < n; i = i + 1)
                x = x[0] ? ((x >> 1) ^ POLY) : (x >> 1);
            f_zero = x;
        end
    endfunction

    function [31:0] f_unshift;                // n zero bits backward
        input [31:0] c;
        input integer n;
        integer i;
        reg [31:0] x;
        begin
            x = c;
            for (i = 0; i < n; i = i + 1)
                x = x[31] ? (((x ^ POLY) << 1) | 32'd1) : (x << 1);
            f_unshift = x;
        end
    endfunction

    function [31:0] f_data64;                 // 64 data bits, bit 0 first
        input [31:0] c;
        input [63:0] d;
        integer i;
        reg [31:0] x;
        begin
            x = c;
            for (i = 0; i < 64; i = i + 1)
                x = (x[0] ^ d[i]) ? ((x >> 1) ^ POLY) : (x >> 1);
            f_data64 = x;
        end
    endfunction

    // segment j of a beat, shifted to the end of the beat: column i = data bit i
    function [2047:0] m_seg;
        input integer j;
        integer i;
        begin
            for (i = 0; i < 64; i = i + 1)
                m_seg[32*i +: 32] = f_zero(f_data64(32'd0, 64'd1 << i), 64 * (7 - j));
        end
    endfunction

    function [1023:0] m_zero;
        input integer n;
        integer i;
        begin
            for (i = 0; i < 32; i = i + 1)
                m_zero[32*i +: 32] = f_zero(32'd1 << i, n);
        end
    endfunction

    function [1023:0] m_unshift;
        input integer n;
        integer i;
        begin
            for (i = 0; i < 32; i = i + 1)
                m_unshift[32*i +: 32] = f_unshift(32'd1 << i, n);
        end
    endfunction

    function [31:0] mul32;
        input [1023:0] m;
        input [31:0]   v;
        integer i;
        begin
            mul32 = 32'd0;
            for (i = 0; i < 32; i = i + 1)
                if (v[i])
                    mul32 = mul32 ^ m[32*i +: 32];
        end
    endfunction

    function [31:0] mul64;
        input [2047:0] m;
        input [63:0]   v;
        integer i;
        begin
            mul64 = 32'd0;
            for (i = 0; i < 64; i = i + 1)
                if (v[i])
                    mul64 = mul64 ^ m[32*i +: 32];
        end
    endfunction

    localparam [1023:0] M_BEAT = m_zero(512);
    localparam [1023:0] M_U1   = m_unshift(8);
    localparam [1023:0] M_U2   = m_unshift(16);
    localparam [1023:0] M_U4   = m_unshift(32);
    localparam [1023:0] M_U8   = m_unshift(64);
    localparam [1023:0] M_U16  = m_unshift(128);
    localparam [1023:0] M_U32  = m_unshift(256);

    // ------------------------------------------------------------------
    // Stage 1: mask the end segment, invert the first 4 bytes of a frame,
    // per-segment contributions
    // ------------------------------------------------------------------
    reg  [255:0] g;                  // segment j contribution [32j+31:32j]
    reg          s1_sop, s1_eop;
    reg  [2:0]   s1_s, s1_e;
    reg  [3:0]   s1_nb;

    genvar gj;
    generate for (gj = 0; gj < 8; gj = gj + 1) begin : g_seg
        localparam [2047:0] MS = m_seg(gj);
        reg [63:0] sd;
        integer b;
        always @* begin
            sd = data[64*gj +: 64];
            if (eop && eop_seg == gj)
                for (b = 0; b < 8; b = b + 1)
                    if (b >= eop_nb)
                        sd[8*b +: 8] = 8'd0;
            if (sop && sop_seg == gj)
                sd[31:0] = ~sd[31:0];
        end
        always @(posedge clk or negedge rst_n)
            if (!rst_n)
                g[32*gj +: 32] <= 32'd0;
            else if (en)
                g[32*gj +: 32] <= mul64(MS, sd);
    end endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s1_sop <= 1'b0;
            s1_eop <= 1'b0;
            s1_s   <= 3'd0;
            s1_e   <= 3'd0;
            s1_nb  <= 4'd0;
        end else if (en) begin
            s1_sop <= sop;
            s1_eop <= eop;
            s1_s   <= sop_seg;
            s1_e   <= eop_seg;
            s1_nb  <= eop_nb;
        end
    end

    // ------------------------------------------------------------------
    // Stage 2: running value, raw CRC of an ending frame and its Z
    // ------------------------------------------------------------------
    reg  [31:0] state;
    reg         in_frame;
    reg  [31:0] raw;
    reg  [5:0]  z;
    reg         s2_v;

    wire        e_prev = (s1_e == 3'd0 && s1_nb == 4'd0);    // ended last beat
    wire        same   = s1_sop && s1_eop && !e_prev && (s1_s <= s1_e);
    wire [31:0] st_sh  = mul32(M_BEAT, state);
    reg  [31:0] p_end, p_start, p_all;
    integer j;
    always @* begin
        p_end   = 32'd0;
        p_start = 32'd0;
        p_all   = 32'd0;
        for (j = 0; j < 8; j = j + 1) begin
            p_all = p_all ^ g[32*j +: 32];
            if (j <= s1_e && (!same || j >= s1_s))
                p_end = p_end ^ g[32*j +: 32];
            if (j >= s1_s)
                p_start = p_start ^ g[32*j +: 32];
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= 32'd0;
            in_frame <= 1'b0;
            raw      <= 32'd0;
            z        <= 6'd0;
            s2_v     <= 1'b0;
        end else if (en) begin
            s2_v <= s1_eop;
            if (s1_eop) begin
                if (e_prev) begin
                    raw <= state;                 // ended with the last beat
                    z   <= 6'd0;
                end else begin
                    raw <= (same ? 32'd0 : st_sh) ^ p_end;
                    z   <= {(3'd7 - s1_e), 3'd0} + {2'b00, 4'd8 - s1_nb};
                end
            end
            if (s1_sop && !same) begin
                state    <= p_start;
                in_frame <= 1'b1;
            end else if (s1_eop) begin
                in_frame <= 1'b0;
            end else if (in_frame) begin
                state <= st_sh ^ p_all;
            end
        end
    end

    // ------------------------------------------------------------------
    // Stages 3, 4: multiply by x^-8Z
    // ------------------------------------------------------------------
    reg  [31:0] u;
    reg  [5:3]  z3;
    reg         s3_v;
    reg  [31:0] ua;
    always @* begin
        ua = raw;
        if (z[0]) ua = mul32(M_U1, ua);
        if (z[1]) ua = mul32(M_U2, ua);
        if (z[2]) ua = mul32(M_U4, ua);
    end

    reg  [31:0] ub;
    always @* begin
        ub = u;
        if (z3[3]) ub = mul32(M_U8, ub);
        if (z3[4]) ub = mul32(M_U16, ub);
        if (z3[5]) ub = mul32(M_U32, ub);
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            u         <= 32'd0;
            z3        <= 3'd0;
            s3_v      <= 1'b0;
            crc       <= 32'd0;
            crc_valid <= 1'b0;
        end else if (en) begin
            u         <= ua;
            z3        <= z[5:3];
            s3_v      <= s2_v;
            crc       <= ub;
            crc_valid <= s3_v;
        end
    end

endmodule
