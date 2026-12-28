// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// eth_mac_100g_tx.v - 100G Ethernet transmit MAC with the clause 82 64B/66B
// encoder built in: segmented 512-bit frames in, 8 encoded blocks per cycle
// out to rtl/pcs100g_tx.v (in_hdr / in_pay / in_ready).
//
// Input (8 segments of 8 bytes, byte 0 = s_data[7:0] first on the wire):
//   s_valid / s_ready   one beat per handshake
//   s_sop, s_sop_seg    a frame starts at segment s_sop_seg
//   s_eop, s_eop_seg    a frame ends in segment s_eop_seg with s_eop_nb
//   s_eop_nb            bytes (1..8); s_err with s_eop sends a bad FCS
// At most one start and one end per beat; a frame (destination address to
// payload, 60 bytes or more, no FCS) starts on a segment boundary, and its
// segments are contiguous: once started, s_valid stays high to the end (an
// empty beat inside a frame poisons its FCS). Segments outside frames are
// ignored, so frames may be packed back to back (start in the segment after
// an end) for line rate at any length.
//
// The MAC adds the start block (/S/ + preamble + SFD), the FCS and /T/, and
// idles. Starts are on block boundaries (lane 0); the IPG averages 12 bytes
// with a deficit idle count of 0..DIC_MAX (7 lets every frame length run at
// line rate; the clause 81 bound is unverified here, see the docs). The
// alignment-marker cycles of pcs100g_tx stall the whole MAC (in_ready), so no
// idles are deleted for them (61 ppm below line rate).
//
// Pipeline (all stages advance when pcs_ready and no pack hold):
//   I    input register
//   CRC  eth100g_crc (4 cycles), data in a 4-deep delay line
//   III  encode in place: data / idle / end blocks, /S/ into a free segment,
//        one insertion point per beat for [extra /T/, IPG idles, /S/]
//   IV   expand: 8..12 blocks
//   V    pack into 8-block words: the previous expanded beat is kept; with 8
//        or more blocks pending the input holds for one cycle
// Verilog 2001
// =============================================================================

module eth_mac_100g_tx #(
    parameter DIC_MAX = 7       // deficit idle count limit, 0..7
) (
    input  wire          clk,
    input  wire          rst_n,

    input  wire [511:0]  s_data,
    input  wire          s_valid,
    output wire          s_ready,
    input  wire          s_sop,
    input  wire [2:0]    s_sop_seg,
    input  wire          s_eop,
    input  wire [2:0]    s_eop_seg,
    input  wire [3:0]    s_eop_nb,
    input  wire          s_err,

    input  wire          pcs_ready,
    output wire [15:0]   out_hdr,       // block k: [2k+1:2k]
    output wire [511:0]  out_pay        // block k: [64k+63:64k]
);

    localparam [1:0]  H_DATA = 2'b10;
    localparam [1:0]  H_CTRL = 2'b01;
    localparam [65:0] B_IDLE = {56'd0, 8'h1E, H_CTRL};
    localparam [65:0] B_S    = {8'hD5, 48'h5555_5555_5555, 8'h78, H_CTRL};

    function [7:0] t_type;
        input [2:0] k;
        begin
            case (k)
                3'd0: t_type = 8'h87;  3'd1: t_type = 8'h99;
                3'd2: t_type = 8'hAA;  3'd3: t_type = 8'hB4;
                3'd4: t_type = 8'hCC;  3'd5: t_type = 8'hD2;
                3'd6: t_type = 8'hE1;  default: t_type = 8'hFF;
            endcase
        end
    endfunction

    // ------------------------------------------------------------------
    // Pack state (stage V) decides the hold
    // ------------------------------------------------------------------
    reg  [3:0] r;                    // blocks of the kept beat still to send
    wire       hold = r[3];          // r >= 8
    wire       en   = pcs_ready && !hold;
    assign s_ready = en;

    // ------------------------------------------------------------------
    // Stage I
    // ------------------------------------------------------------------
    reg  [511:0] i_data;
    reg          i_sop, i_eop, i_err, i_bad;
    reg  [2:0]   i_ss, i_es;
    reg  [3:0]   i_nb;
    reg          f_i;                // in a frame (input side)

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            i_sop <= 1'b0; i_eop <= 1'b0; i_err <= 1'b0; i_bad <= 1'b0;
            i_ss  <= 3'd0; i_es  <= 3'd0; i_nb  <= 4'd8;
            f_i   <= 1'b0;
        end else if (en) begin
            i_sop <= s_valid && s_sop;
            i_eop <= s_valid && s_eop;
            i_err <= s_valid && s_eop && s_err;
            i_bad <= f_i && !s_valid;
            i_ss  <= s_sop_seg;
            i_es  <= s_eop_seg;
            i_nb  <= s_eop_nb;
            if (s_valid) begin
                if (s_sop)
                    f_i <= !(s_eop && !f_i);
                else if (s_eop)
                    f_i <= 1'b0;
            end
        end
    end

    always @(posedge clk)
        if (en)
            i_data <= s_data;

    // ------------------------------------------------------------------
    // CRC and the delay line (4 beats)
    // ------------------------------------------------------------------
    /* verilator lint_off UNUSEDSIGNAL */
    wire        crc_valid;           // unused: the end beat is known
    /* verilator lint_on UNUSEDSIGNAL */
    wire [31:0] crc;

    eth100g_crc u_crc (
        .clk(clk), .rst_n(rst_n), .en(en),
        .data(i_data), .sop(i_sop), .sop_seg(i_ss),
        .eop(i_eop), .eop_seg(i_es), .eop_nb(i_nb),
        .crc_valid(crc_valid), .crc(crc)
    );

    reg [511:0] dd [0:3];
    reg [13:0]  dc [0:3];            // {sop, ss, eop, es, nb, err, bad}
    integer q;
    always @(posedge clk) begin
        if (en) begin
            dd[0] <= i_data;
            for (q = 1; q < 4; q = q + 1)
                dd[q] <= dd[q-1];
        end
    end
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (q = 0; q < 4; q = q + 1)
                dc[q] <= 14'd0;
        end else if (en) begin
            dc[0] <= {i_sop, i_ss, i_eop, i_es, i_nb, i_err, i_bad};
            for (q = 1; q < 4; q = q + 1)
                dc[q] <= dc[q-1];
        end
    end

    wire [511:0] d4   = dd[3];
    wire         sop  = dc[3][13];
    wire [2:0]   ss   = dc[3][12:10];
    wire         eop  = dc[3][9];
    wire [2:0]   es   = dc[3][8:6];
    wire [3:0]   nb   = dc[3][5:2];
    wire         err  = dc[3][1];
    wire         bad  = dc[3][0];

    // ------------------------------------------------------------------
    // Stage III: encode in place, choose the insertion
    // ------------------------------------------------------------------
    reg          f;                  // in a frame at the beat start
    reg          fbad;               // frame poisoned
    reg  [2:0]   dic;                // deficit idle count
    reg  [2:0]   lastk;              // data bytes in the last /T/ block
    reg  [1:0]   idles;              // idle blocks since the last /T/ (sat. 3)
    reg          ended;              // a frame has ended since reset

    reg  [527:0] x_n;
    reg  [65:0]  xt_n;               // extra /T/ block
    reg  [3:0]   p_n;
    reg  [2:0]   c_n;
    reg          gt_n, gs_n;
    reg  [1:0]   gi_n;               // inserted idles

    // the end segment, FCS merged
    wire [31:0]  fcs = ~crc ^ {32{err | fbad | bad}};
    reg  [63:0]  eseg;
    reg  [127:0] tail;               // data bytes then FCS, byte 0 first
    reg  [65:0]  e_blk;              // block in segment es
    reg  [65:0]  t_blk;              // extra /T/ (nb >= 4)
    reg  [2:0]   k_end;              // data bytes of this frame's /T/
    integer b, j;
    always @* begin
        eseg = d4[64*es +: 64];
        tail = 128'd0;
        for (b = 0; b < 8; b = b + 1)
            if (b < nb)
                tail[8*b +: 8] = eseg[8*b +: 8];
        tail = tail | ({96'd0, fcs} << (8 * nb));
        if (nb < 4) begin
            k_end = nb[2:0] + 3'd4;
            e_blk = {tail[55:0], t_type(k_end), H_CTRL};
            t_blk = B_IDLE;
        end else begin
            k_end = nb[2:0] - 3'd4;              // nb = 8 -> 4
            if (nb == 4'd8)
                k_end = 3'd4;
            e_blk = {tail[63:0], H_DATA};
            t_blk = {tail[119:64], t_type(k_end), H_CTRL};
        end
    end

    // segment roles. An end belongs to the frame in progress (f), else to a
    // frame that started in this beat (same: 60..64 bytes from segment 0,
    // ending in segment 7). A same-beat frame needs /S/ in front, so its
    // extra /T/ (if any) waits for position 0 of the next beat (dt).
    reg          dt;                 // deferred extra /T/ pending
    reg  [65:0]  dtb;
    wire         eop_v = eop && (f || sop);
    wire         same  = eop_v && !f;
    reg  [7:0]   fdata;              // segment carries frame data
    reg          s_inpl;             // /S/ goes into segment ss-1
    reg  [3:0]   gap;                // idle blocks between /T/ and /S/
    reg  [1:0]   need;               // idle blocks the IPG needs
    reg  [5:0]   ipg;
    reg  [2:0]   kt;
    reg  [4:0]   thr;
    reg  [2:0]   gsum;
    reg  [5:0]   dnew;               // 12 + dic - ipg when ipg < 12 + dic
    always @* begin
        for (j = 0; j < 8; j = j + 1)
            fdata[j] = (f && (!eop_v || j <= es)) ||
                       (sop && j >= ss && (f || !eop_v || j <= es));
        s_inpl = sop && ((f && eop_v) ? ({1'b0, ss} >= {1'b0, es} + 4'd2)
                                      : (ss != 3'd0));
        kt     = (f && eop_v) ? k_end : lastk;
        if (f && eop_v)
            gap = {1'b0, ss} - {1'b0, es} - 4'd1;
        else
            gap = {2'b00, idles} + {1'b0, ss};
        if (s_inpl)
            gap = gap - 4'd1;
        if (gap > 4'd3)
            gap = 4'd3;
        // IPG = 8 - kt + 8 * idle blocks >= 12 - (DIC_MAX - dic)
        thr = 5'd12 - DIC_MAX[4:0] + {2'b00, dic};
        if (!ended && !(f && eop_v))
            need = 2'd0;
        else if (5'd8 - {2'b00, kt} >= thr)
            need = 2'd0;
        else if (5'd16 - {2'b00, kt} >= thr)
            need = 2'd1;
        else
            need = 2'd2;
    end

    always @* begin
        // encode in place
        for (j = 0; j < 8; j = j + 1) begin
            if (fdata[j])
                x_n[66*j +: 66] = {d4[64*j +: 64], H_DATA};
            else
                x_n[66*j +: 66] = B_IDLE;
            if (eop_v && j[2:0] == es)
                x_n[66*j +: 66] = e_blk;
            if (s_inpl && j[2:0] + 3'd1 == ss && j < 7)
                x_n[66*j +: 66] = B_S;
        end
        gt_n = dt || (eop_v && !same && nb >= 4);
        xt_n = dt ? dtb : t_blk;
        gs_n = sop && !s_inpl;
        gi_n = (sop && need > gap[1:0]) ? need - gap[1:0] : 2'd0;
        p_n  = (eop_v && !same) ? {1'b0, es} + 4'd1 : 4'd0;
        c_n  = {2'b00, gt_n} + {1'b0, gi_n} + {2'b00, gs_n};
        gsum = {1'b0, gap[1:0]} + {1'b0, gi_n};
        ipg  = 6'd8 - {3'd0, kt} + {gsum, 3'd0};
        dnew = 6'd12 + {3'd0, dic} - ipg;
    end

    reg  [527:0] x3;
    reg  [65:0]  xt3;
    reg  [3:0]   p3;
    reg  [2:0]   c3;
    reg          gt3, gs3;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            f     <= 1'b0;
            fbad  <= 1'b0;
            dic   <= 3'd0;
            lastk <= 3'd0;
            idles <= 2'd3;
            ended <= 1'b0;
            dt    <= 1'b0;
            dtb   <= B_IDLE;
            x3    <= {8{B_IDLE}};
            xt3   <= B_IDLE;
            p3    <= 4'd0;
            c3    <= 3'd0;
            gt3   <= 1'b0;
            gs3   <= 1'b0;
        end else if (en) begin
            x3  <= x_n;
            xt3 <= xt_n;
            p3  <= p_n;
            c3  <= c_n;
            gt3 <= gt_n;
            gs3 <= gs_n;
            dt  <= same && nb >= 4;
            dtb <= t_blk;
            if (sop)
                f <= !same;
            else if (eop_v)
                f <= 1'b0;
            if (eop_v)
                fbad <= 1'b0;
            else if (bad)
                fbad <= 1'b1;
            if (sop && (ended || (f && eop_v))) begin
                // deficit += 12 - IPG, kept in 0..DIC_MAX
                if (ipg >= 6'd12 + {3'd0, dic})
                    dic <= 3'd0;
                else if (dnew > DIC_MAX[5:0])
                    dic <= DIC_MAX[2:0];
                else
                    dic <= dnew[2:0];
            end
            if (eop_v) begin
                lastk <= k_end;
                ended <= 1'b1;
            end
            // idle blocks after the /T/ block: segments es+1..7 (sat. 3)
            if (eop_v && !(sop && f))
                idles <= (es >= 3'd4) ? 2'd3 - es[1:0] : 2'd3;
            else if (!sop && !f)
                idles <= 2'd3;
        end
    end

    // ------------------------------------------------------------------
    // Stage IV: expand to 8 + c blocks
    // ------------------------------------------------------------------
    reg [791:0] m_n;                 // 12 blocks
    reg [791:0] m4;
    reg [2:0]   c4;
    integer i, ip, ic, ir, ib;
    always @* begin
        ip = {28'd0, p3};
        ic = {29'd0, c3};
        for (i = 0; i < 12; i = i + 1) begin
            if (i < ip)
                m_n[66*i +: 66] = (i < 8) ? x3[66*i +: 66] : B_IDLE;
            else if (i < ip + ic) begin
                if (gt3 && i == ip)
                    m_n[66*i +: 66] = xt3;
                else if (gs3 && i == ip + ic - 1)
                    m_n[66*i +: 66] = B_S;
                else
                    m_n[66*i +: 66] = B_IDLE;
            end else if (i - ic < 8)
                m_n[66*i +: 66] = x3[66*(i - ic) +: 66];
            else
                m_n[66*i +: 66] = B_IDLE;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            m4 <= {12{B_IDLE}};
            c4 <= 3'd0;
        end else if (en) begin
            m4 <= m_n;
            c4 <= c3;
        end
    end

    // ------------------------------------------------------------------
    // Stage V: pack. Word slot o = kept[bse + o] for o < r, else m4[o - r].
    // ------------------------------------------------------------------
    reg [791:0] kept;
    reg [3:0]   bse;
    reg [527:0] w_n;
    reg [527:0] w;
    always @* begin
        ir = {28'd0, r};
        ib = {28'd0, bse};
        for (i = 0; i < 8; i = i + 1) begin
            if (i < ir)
                w_n[66*i +: 66] = (ib + i < 12) ? kept[66*(ib + i) +: 66] : B_IDLE;
            else
                w_n[66*i +: 66] = m4[66*(i - ir) +: 66];
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            kept <= {12{B_IDLE}};
            bse  <= 4'd8;
            r    <= 4'd0;
            w    <= {8{B_IDLE}};
        end else if (pcs_ready) begin
            w <= w_n;
            if (hold) begin
                kept[263:0] <= kept[791:528];
                r           <= r - 4'd8;
            end else begin
                kept <= m4;
                bse  <= 4'd8 - r;
                r    <= r + {1'b0, c4};
            end
        end
    end

    genvar gk;
    generate for (gk = 0; gk < 8; gk = gk + 1) begin : g_out
        assign out_hdr[2*gk +: 2]  = w[66*gk +: 2];
        assign out_pay[64*gk +: 64] = w[66*gk + 2 +: 64];
    end endgenerate

endmodule
