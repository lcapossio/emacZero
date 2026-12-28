// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// pcs100g_tx.v - 100GBASE-R PCS transmit (IEEE 802.3 clause 82) with CAUI-4
// bit multiplexing (clause 83), for four GTYE4 lanes in 64B/66B asynchronous
// gearbox mode (128-bit TXDATA, 2 x 66-bit units per lane per cycle).
//
// Input: 8 encoded 66-bit blocks per cycle (block 0 first), taken when
// in_ready is high. in_ready is registered and low in the cycles freed for
// alignment markers (about 2.5 cycles every 8192 frames); the source must
// hold or simply not advance while it is low.
//
// Datapath, one stage each:
//   1. scrambler (pcs100g_scrambler) on the 8 payloads
//   2. realign + marker insert: the 20 blocks of one round (one block per
//      PCS lane) take 2.5 cycles, so a round of markers leaves the data half a
//      word (4 blocks) out of step; a held half (o = 1) carries it until the
//      next marker round puts it back
//   3. word register W, per-lane BIP3 (82.2.8)
//   4. per physical lane m: the two blocks of PCS lanes m+4i arrive in fixed
//      slots m and m+4 of W; 10 of them (two rounds = 5 cycles = a frame) are
//      kept, bit-interleaved 5 at a time into a 330-bit superblock
//      (bit 5k+i = bit k of PCS lane m+4i), cut into five 66-bit units
//   5. two units per lane per cycle to the GT
//
// Frame = 5 cycles = 2 rounds (A, B). Every AM_FRAMES frames round A carries
// the 20 markers (16384 blocks per lane in the standard: AM_FRAMES = 8192).
//
// GT mapping (measured on the GTYE4 model, async gearbox, 128-bit): per cycle
// the line sends TXHEADER[4], TXHEADER[3], TXDATA[127] .. TXDATA[64], then
// TXHEADER[1], TXHEADER[0], TXDATA[63] .. TXDATA[0]. So the first unit u of a
// cycle (u[0] first on the line) goes to {TXHEADER[4],TXHEADER[3]} =
// {u[0],u[1]}, TXDATA[127-j] = u[2+j]; the second to TXHEADER[1:0], TXDATA
// [63:0] the same way.
//
// Block conventions as rtl/pcs10gbr*: hdr bit 0 first on the line (data =
// 2'b10, control = 2'b01), payload bit 0 first.
// Verilog 2001
// =============================================================================

module pcs100g_tx #(
    parameter AM_FRAMES = 8192,  // frames between marker rounds
    parameter SCR_POW   = 2      // pcs100g_scrambler POW
) (
    input  wire          clk,
    input  wire          rst_n,

    input  wire [15:0]   in_hdr,       // block k: [2k+1:2k]
    input  wire [511:0]  in_pay,       // block k: [64k+63:64k]
    output reg           in_ready,

    output wire [511:0]  gt_txdata,    // lane m: [128m+127:128m]
    output wire [23:0]   gt_txheader   // lane m: [6m+5:6m]
);

    // ------------------------------------------------------------------
    // Schedule. cyc: cycle in the frame, frm: frame count (am = marker
    // frame), o: a held half is pending. in_ready(t) = consume(state(t));
    // the word taken in t is in the scrambler output in t+1, where stage 2
    // works on the delayed copy (c2, a2, o2) of the state.
    // ------------------------------------------------------------------
    localparam FW = (AM_FRAMES > 1) ? $clog2(AM_FRAMES) : 1;

    reg  [2:0]    cyc;
    reg  [FW-1:0] frm;
    reg           o;
    wire          am = (frm == {FW{1'b0}});
    reg  [2:0]    c2;
    reg           a2, o2;

    wire [2:0]    cyc_n = (cyc == 3'd4) ? 3'd0 : cyc + 3'd1;
    wire [FW-1:0] frm_n = (cyc != 3'd4) ? frm :
                          (frm == AM_FRAMES - 1) ? {FW{1'b0}} : frm + 1'b1;
    wire          am_n  = (frm_n == {FW{1'b0}});
    // o after this cycle: toggles in cycle 2 of a marker frame
    wire          o_n   = (am && cyc == 3'd2) ? ~o : o;

    // stage 2 uses the current word in cycle c of the frame unless
    // the frame is a marker frame and c is 0, 1, or (2 with o set)
    function consume;
        input [2:0] c;
        input       a;
        input       oo;
        begin
            consume = !(a && (c == 3'd0 || c == 3'd1 || (c == 3'd2 && oo)));
        end
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cyc      <= 3'd0;
            frm      <= {FW{1'b0}};
            o        <= 1'b0;
            in_ready <= 1'b0;
            c2       <= 3'd0;
            a2       <= 1'b0;
            o2       <= 1'b0;
        end else begin
            c2       <= cyc;
            a2       <= am;
            o2       <= o;
            cyc      <= cyc_n;
            frm      <= frm_n;
            o        <= o_n;
            in_ready <= consume(cyc_n, am_n, o_n);
        end
    end

    // ------------------------------------------------------------------
    // Stage 1: scrambler (headers ride along)
    // ------------------------------------------------------------------
    wire [511:0] s_pay;
    reg  [15:0]  s_hdr;

    pcs100g_scrambler #(.NB(8), .DESCRAMBLE(0), .POW(SCR_POW)) u_scr (
        .clk(clk), .rst_n(rst_n), .en(in_ready), .din(in_pay), .dout(s_pay)
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            s_hdr <= 16'd0;
        else if (in_ready)
            s_hdr <= in_hdr;
    end

    // 66-bit blocks of the scrambled word, half = 4 blocks
    wire [263:0] cur_lo, cur_hi;
    genvar gb;
    generate for (gb = 0; gb < 4; gb = gb + 1) begin : g_cur
        assign cur_lo[66*gb +: 66] = {s_pay[64*gb +: 64],       s_hdr[2*gb +: 2]};
        assign cur_hi[66*gb +: 66] = {s_pay[64*(gb+4) +: 64],   s_hdr[2*(gb+4) +: 2]};
    end endgenerate

    // ------------------------------------------------------------------
    // Stage 2: realign + markers -> W
    // ------------------------------------------------------------------
    reg  [263:0] held;
    reg  [527:0] w;          // 8 blocks, slot s in [66s+65:66s]
    reg  [7:0]   w_am;       // slot holds a marker
    reg  [2:0]   w_cyc;
    reg  [7:0]   bip [0:19];

    // Table 82-2: {M2, M1, M0} per PCS lane
    function [23:0] am_m;
        input [4:0] l;
        begin
            case (l)
                5'd0:  am_m = 24'h2168C1;  5'd1:  am_m = 24'h8E719D;
                5'd2:  am_m = 24'hE84B59;  5'd3:  am_m = 24'h7B954D;
                5'd4:  am_m = 24'h0907F5;  5'd5:  am_m = 24'hC214DD;
                5'd6:  am_m = 24'h264A9A;  5'd7:  am_m = 24'h66457B;
                5'd8:  am_m = 24'h7624A0;  5'd9:  am_m = 24'hFBC968;
                5'd10: am_m = 24'h996CFD;  5'd11: am_m = 24'h5591B9;
                5'd12: am_m = 24'hB2B95C;  5'd13: am_m = 24'hBDF81A;
                5'd14: am_m = 24'hCAC783;  5'd15: am_m = 24'hCD3635;
                5'd16: am_m = 24'h4C31C4;  5'd17: am_m = 24'hB7D6AD;
                5'd18: am_m = 24'h2A665F;  default: am_m = 24'hE5F0C0;
            endcase
        end
    endfunction

    // marker block: {M0, M1, M2, BIP3, ~M0, ~M1, ~M2, ~BIP3}, control header
    function [65:0] am_blk;
        input [4:0] l;
        input [7:0] b;
        reg   [23:0] m;
        begin
            m = am_m(l);
            am_blk = {~b, ~m, b, m, 2'b01};
        end
    endfunction

    reg [527:0] w_n;
    reg [7:0]   w_am_n;
    integer s;
    always @* begin
        // data placement
        if (o2) begin
            w_n = {cur_lo, held};       // lo = held, hi = cur lo
        end else begin
            w_n = {cur_hi, cur_lo};
        end
        if (a2 && c2 == 3'd2 && !o2)
            w_n[527:264] = cur_lo;      // the half after the markers
        else if (a2 && c2 == 3'd2 && o2)
            w_n[527:264] = held;
        // markers: cycles 0, 1 all slots, cycle 2 slots 0-3
        w_am_n = 8'd0;
        if (a2) begin
            for (s = 0; s < 8; s = s + 1) begin
                if (c2 == 3'd0) begin
                    w_n[66*s +: 66] = am_blk(s, bip[s]);
                    w_am_n[s] = 1'b1;
                end else if (c2 == 3'd1) begin
                    w_n[66*s +: 66] = am_blk(8 + s, bip[8 + s]);
                    w_am_n[s] = 1'b1;
                end else if (c2 == 3'd2 && s < 4) begin
                    w_n[66*s +: 66] = am_blk(16 + s, bip[16 + s]);
                    w_am_n[s] = 1'b1;
                end
            end
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            held  <= 264'd0;
            w     <= 528'd0;
            w_am  <= 8'd0;
            w_cyc <= 3'd0;
        end else begin
            w     <= w_n;
            w_am  <= w_am_n;
            w_cyc <= c2;
            // held <= cur hi whenever the current word is used with a held
            // half pending afterwards (o is the successor of o2)
            if (consume(c2, a2, o2) && o)
                held <= cur_hi;
        end
    end

    // ------------------------------------------------------------------
    // Stage 3: BIP3 per PCS lane, from W
    //   round A: lane l in cycle l/8, slot l%8
    //   round B: lane l in cycle (l+20)/8, slot (l+4)%8
    // A marker restarts the BIP with the marker block itself.
    // ------------------------------------------------------------------
    function [7:0] bip8;
        input [65:0] b;
        integer k;
        begin
            bip8 = 8'd0;
            bip8[3] = b[0];
            bip8[4] = b[1];
            for (k = 2; k < 66; k = k + 1)
                bip8[(k - 2) % 8] = bip8[(k - 2) % 8] ^ b[k];
        end
    endfunction

    wire [7:0] wb [0:7];
    generate for (gb = 0; gb < 8; gb = gb + 1) begin : g_wb
        assign wb[gb] = bip8(w[66*gb +: 66]);
    end endgenerate

    genvar gl;
    generate for (gl = 0; gl < 20; gl = gl + 1) begin : g_bip
        localparam CA = gl / 8;
        localparam SA = gl % 8;
        localparam CB = (gl + 20) / 8;
        localparam SB = (gl + 4) % 8;
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n)
                bip[gl] <= 8'd0;
            else if (w_cyc == CA)
                bip[gl] <= w_am[SA] ? wb[SA] : (bip[gl] ^ wb[SA]);
            else if (w_cyc == CB)
                bip[gl] <= bip[gl] ^ wb[SB];
        end
    end endgenerate

    // ------------------------------------------------------------------
    // Stage 4/5: per physical lane superblocks and units
    // ------------------------------------------------------------------
    // unit k of the superblock of blocks b0..b4 (b_i = PCS lane m+4i)
    function [65:0] unit_of;
        input [329:0] blks;     // b_i in [66i+65:66i]
        input [2:0]   k;
        integer j, n;
        begin
            for (j = 0; j < 66; j = j + 1) begin
                n = 66 * k + j;
                unit_of[j] = blks[66 * (n % 5) + (n / 5)];
            end
        end
    endfunction

    genvar gm;
    generate for (gm = 0; gm < 4; gm = gm + 1) begin : g_lane
        reg  [329:0] sa, sb;   // superblocks A and B: block i at [66i+:66]
        wire [65:0]  wlo = w[66*gm +: 66];
        wire [65:0]  whi = w[66*(gm+4) +: 66];

        // slot m / m+4 of W in cycle c -> blocks
        //   c0: A0 A1  c1: A2 A3  c2: A4 B0  c3: B1 B2  c4: B3 B4
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                sa <= 330'd0;
                sb <= 330'd0;
            end else begin
                case (w_cyc)
                    3'd0: begin sa[0   +: 66] <= wlo; sa[66  +: 66] <= whi; end
                    3'd1: begin sa[132 +: 66] <= wlo; sa[198 +: 66] <= whi; end
                    3'd2: begin sa[264 +: 66] <= wlo; sb[0   +: 66] <= whi; end
                    3'd3: begin sb[66  +: 66] <= wlo; sb[132 +: 66] <= whi; end
                    default: begin sb[198 +: 66] <= wlo; sb[264 +: 66] <= whi; end
                endcase
            end
        end

        // units out, selected in the cycle after the blocks are stored:
        //   W cycle 3: A0 A1, 4: A2 A3, 0: A4 B0, 1: B1 B2, 2: B3 B4
        reg [65:0] u0, u1;
        always @* begin
            case (w_cyc)
                3'd3:    begin u0 = unit_of(sa, 3'd0); u1 = unit_of(sa, 3'd1); end
                3'd4:    begin u0 = unit_of(sa, 3'd2); u1 = unit_of(sa, 3'd3); end
                3'd0:    begin u0 = unit_of(sa, 3'd4); u1 = unit_of(sb, 3'd0); end
                3'd1:    begin u0 = unit_of(sb, 3'd1); u1 = unit_of(sb, 3'd2); end
                default: begin u0 = unit_of(sb, 3'd3); u1 = unit_of(sb, 3'd4); end
            endcase
        end

        reg [127:0] td;
        reg [5:0]   th;
        integer j;
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                td <= 128'd0;
                th <= 6'd0;
            end else begin
                for (j = 0; j < 64; j = j + 1) begin
                    td[127 - j] <= u0[2 + j];
                    td[63 - j]  <= u1[2 + j];
                end
                th <= {1'b0, u0[0], u0[1], 1'b0, u1[0], u1[1]};
            end
        end
        assign gt_txdata[128*gm +: 128] = td;
        assign gt_txheader[6*gm +: 6]   = th;
    end endgenerate

endmodule
