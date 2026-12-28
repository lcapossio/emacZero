// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// eth100g_test_gen.v - Line-rate test frame source for the 512-bit segmented
// input of eth_mac_100g_tx (8 segments of 8 bytes, byte 0 = bits [7:0]).
//
// Frames are packed back to back: the next frame starts in the segment after
// the end of the previous one, so the MAC's inter-packet gap (and its DIC)
// is the only gap and the link runs at line rate. A beat carries at most one
// end and one start, the end first, as the MAC requires; a frame that fits
// in one beat starts in segment 0.
//
// Frame contents (len bytes, no FCS; the MAC appends it), 64-bit words:
//   word 0      {16'hC0DE, len[15:0], seq[31:0]}   (bytes 0-3 seq, 4-5 len)
//   word i > 0  {~i[15:0], i[15:0] ^ 16'h5A5A, ~i[15:0], i[15:0]}
// where seq counts frames from 0 and len is the frame's own length;
// eth100g_test_chk.v checks the same layout. The headers are not Ethernet
// addresses: the frames only make sense on a loopback.
//
// Length: len_max (60..65535) for every frame, or, with sweep, 60, 61, ...
// len_max and around again. len_max and sweep are sampled one frame ahead
// (the first frame after reset is 60 bytes).
//
// inject: one bit error per rising edge, in the next beat whose segment 0
// carries frame data. A continuing frame's word gets bit 0 flipped (byte 0,
// valid even in a short last word); a frame's word 0 gets bit 48 (the
// 16'hC0DE marker, which the checker compares; bit 0 would hit seq, which it
// takes as data). The FCS covers the error, so the receiving MAC passes the
// frame and only the checker's compare finds it.
// Verilog 2001
// =============================================================================

module eth100g_test_gen (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         en,           // start new frames
    input  wire [15:0]  len_max,
    input  wire         sweep,
    input  wire         inject,       // rising edge: one bit error

    output reg  [511:0] s_data,
    output reg          s_valid,
    input  wire         s_ready,
    output reg          s_sop,
    output reg  [2:0]   s_sop_seg,
    output reg          s_eop,
    output reg  [2:0]   s_eop_seg,
    output reg  [3:0]   s_eop_nb,

    output reg  [31:0]  frames        // frames started
);

    function [63:0] word;
        input [15:0] i;
        input [31:0] seq;
        input [15:0] len;
        begin
            if (i == 16'd0) word = {16'hC0DE, len, seq};
            else            word = {~i, i ^ 16'h5A5A, ~i, i};
        end
    endfunction

    // ---- state ----
    reg        in_f;          // a frame continues into the next beat
    reg [15:0] rem;           // its bytes still to send
    reg [15:0] wi;            // its next word index
    reg [31:0] seq;           // its sequence number
    reg [15:0] len;           // its length
    reg [15:0] nlen;          // the length of the next frame
    reg        inj_d, inj_p;

    wire adv = !s_valid || s_ready;

    // ---- next beat ----
    // A: the open frame, in segments 0 .. na-1 (na = 0 if none)
    wire [15:0] remA_up = rem + 16'd7;
    wire        a_end   = in_f && (rem <= 16'd64);
    wire [3:0]  na      = !in_f ? 4'd0 : a_end ? remA_up[6:3] : 4'd8;
    // B: a new frame from segment na (if one fits)
    wire        b_go    = en && (na <= 4'd7);
    wire [3:0]  freeB   = 4'd8 - na;                       // segments for B
    wire [15:0] bbytes  = {9'd0, freeB, 3'd0};
    wire        b_end   = b_go && (nlen <= bbytes);        // only when na == 0
    wire [15:0] remB_up = nlen + 16'd7;
    wire [3:0]  bseg_e  = remB_up[6:3] - 4'd1;             // B's last segment

    reg [511:0] d;
    integer j;
    always @* begin
        d = 512'd0;
        for (j = 0; j < 8; j = j + 1) begin
            if (j < na)
                d[64*j +: 64] = word(wi + j[15:0], seq, len);
            else if (b_go)
                d[64*j +: 64] = word(j[15:0] - {12'd0, na}, seq + 32'd1, nlen);
        end
    end

    wire [15:0] nlen_next = !sweep              ? len_max :
                            (nlen >= len_max)   ? 16'd60  : nlen + 16'd1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s_valid <= 1'b0;
            s_data  <= 512'd0;
            s_sop   <= 1'b0; s_sop_seg <= 3'd0;
            s_eop   <= 1'b0; s_eop_seg <= 3'd0; s_eop_nb <= 4'd8;
            in_f    <= 1'b0;
            rem     <= 16'd0;
            wi      <= 16'd0;
            seq     <= 32'hFFFFFFFF;           // the first frame is 0
            len     <= 16'd60;
            nlen    <= 16'd60;
            frames  <= 32'd0;
            inj_d   <= 1'b0;
            inj_p   <= 1'b0;
        end else begin
            inj_d <= inject;
            if (inject && !inj_d) inj_p <= 1'b1;
            if (adv) begin
                s_valid   <= in_f || b_go;
                s_data    <= d;
                s_sop     <= b_go;
                s_sop_seg <= na[2:0];
                s_eop     <= a_end || b_end;
                s_eop_seg <= a_end ? na[2:0] - 3'd1 : bseg_e[2:0];
                s_eop_nb  <= a_end ? {1'b0, rem[2:0]} + {rem[2:0] == 3'd0, 3'd0}
                                   : {1'b0, nlen[2:0]} + {nlen[2:0] == 3'd0, 3'd0};
                if (inj_p && (in_f || (b_go && na == 4'd0))) begin
                    if (in_f)
                        s_data[0]  <= ~d[0];
                    else
                        s_data[48] <= ~d[48];
                    inj_p <= 1'b0;
                end
                if (b_go) begin
                    in_f   <= !b_end;
                    rem    <= nlen - bbytes;
                    wi     <= {12'd0, freeB};
                    seq    <= seq + 32'd1;
                    len    <= nlen;
                    nlen   <= (nlen_next < 16'd60) ? 16'd60 : nlen_next;
                    frames <= frames + 32'd1;
                end else if (in_f) begin
                    in_f <= !a_end;
                    rem  <= rem - 16'd64;
                    wi   <= wi + 16'd8;
                end
            end
        end
    end

endmodule
