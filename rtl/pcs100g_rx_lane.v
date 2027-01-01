// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// pcs100g_rx_lane.v - one CAUI-4 physical lane of the 100GBASE-R receive PCS
// (rtl/pcs100g_rx.v): superblock alignment, block lock, alignment marker
// lock and BIP3 check for the 5 PCS lanes bit-multiplexed on the lane.
//
// Input: one GTYE4 lane in 64B/66B async gearbox mode, 128-bit RXDATA plus
// RXHEADER, read as two 66-bit units per cycle in wire order (the mirror of
// rtl/pcs100g_tx.v): unit 0 = {RXHEADER[4], RXHEADER[3], RXDATA[127..64]},
// unit 1 = {RXHEADER[1], RXHEADER[0], RXDATA[63..0]}, first bit first.
//
// A superblock is 5 units = 330 bits = one 66-bit block of each of the 5
// PCS lanes, bit-interleaved (bit 5k+i = bit k of block i). It sits on a
// 66-bit unit boundary, but which unit of every 5 starts it is unknown, so
// alignment has 66 x 5 hypotheses: RXGEARBOXSLIP moves the stream one bit
// (measured on the GTYE4 model); holding the frame counter for one cycle
// moves the unit phase by 2 (mod 5), so 5 holds visit every phase.
//
// LIMITATION: the 5 PCS lanes of a physical lane must be block-aligned with
// each other and use rtl/pcs100g_tx.v's bit order, as they are when this
// receiver faces pcs100g_tx (any cabling and lane swap). It is not a general
// clause 82/83 receiver for PCS lanes with independent skew.
//
// Block lock (as 82.2.18.2.2, per superblock): 64 valid superblocks (all 5
// sync headers valid) in a row lock; 65 invalid in 1024 drop the lock and
// change the hypothesis. Marker lock (as 82.2.18.2.3): block 0 of a
// superblock matches the marker of PCS lane 0..3, twice AM_SB superblocks
// apart; 4 bad markers in a row drop it. lane_id = that PCS lane, so the
// lane carries PCS lanes lane_id + 4 i (block i).
//
// sb_* describe the superblock in the cycle sb_valid is high; sb_am_pos
// marks one at the expected marker position (deleted by pcs100g_rx),
// sb_am_mid the one half a period later (deskew start reference).
// Verilog 2001
// =============================================================================

module pcs100g_rx_lane #(
    parameter AM_SB     = 16384,  // superblocks per marker period
    parameter SLIP_WAIT = 64      // cycles after RXGEARBOXSLIP before checking
) (
    input  wire          clk,
    input  wire          rst_n,

    input  wire [127:0]  rxdata,
    input  wire [5:0]    rxheader,
    output reg           slip,          // RXGEARBOXSLIP pulse

    output reg           sb_valid,
    output reg  [329:0]  sb_data,       // block i in [66i+65:66i]
    output wire          sb_am_pos,
    output wire          sb_am_mid,     // half a marker period after one
    output reg           sb_first,      // first superblock after a marker

    output reg           block_lock,
    output wire          am_lock,
    output reg  [1:0]    lane_id,
    output reg  [4:0]    bip_err,       // pulse, per block (PCS lane) i
    output reg  [2:0]    sh_bad         // invalid sync headers, this superblock
);

    localparam AW = (AM_SB > 1) ? $clog2(AM_SB) : 1;

    // ------------------------------------------------------------------
    // Input register and units (u[0] first on the wire)
    // ------------------------------------------------------------------
    reg [127:0] rd;
    reg [5:0]   rh;
    always @(posedge clk) begin
        rd <= rxdata;
        rh <= rxheader;
    end

    wire [65:0] u0, u1;
    genvar gj;
    generate for (gj = 0; gj < 64; gj = gj + 1) begin : g_u
        assign u0[2 + gj] = rd[127 - gj];
        assign u1[2 + gj] = rd[63 - gj];
    end endgenerate
    assign u0[1:0] = {rh[3], rh[4]};
    assign u1[1:0] = {rh[0], rh[1]};

    // ------------------------------------------------------------------
    // Units into superblocks A (frame positions 0-4) and B (5-9).
    // fc: cycle in the 5-cycle frame; hold: do not advance this cycle.
    // ------------------------------------------------------------------
    reg  [2:0]   fc;
    reg          hold;
    reg  [329:0] ua, ub;            // unit k in [66k+65:66k]
    reg          pa, pb;            // A / B complete: process this cycle

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            fc <= 3'd0;
            pa <= 1'b0;
            pb <= 1'b0;
        end else begin
            if (!hold)
                fc <= (fc == 3'd4) ? 3'd0 : fc + 3'd1;
            pa <= (fc == 3'd2) && !hold;
            pb <= (fc == 3'd4) && !hold;
        end
    end

    always @(posedge clk) begin
        case (fc)
            3'd0:    begin ua[0   +: 66] <= u0; ua[66  +: 66] <= u1; end
            3'd1:    begin ua[132 +: 66] <= u0; ua[198 +: 66] <= u1; end
            3'd2:    begin ua[264 +: 66] <= u0; ub[0   +: 66] <= u1; end
            3'd3:    begin ub[66  +: 66] <= u0; ub[132 +: 66] <= u1; end
            default: begin ub[198 +: 66] <= u0; ub[264 +: 66] <= u1; end
        endcase
    end

    // deinterleave: block i bit k = superblock bit 5k + i
    function [329:0] deint;
        input [329:0] sbits;
        integer i, k;
        begin
            for (i = 0; i < 5; i = i + 1)
                for (k = 0; k < 66; k = k + 1)
                    deint[66 * i + k] = sbits[5 * k + i];
        end
    endfunction

    // sync headers: block i bits 0, 1 = superblock bits i, 5 + i
    function [2:0] nbad;
        input [9:0] h;
        integer i;
        begin
            nbad = 3'd0;
            for (i = 0; i < 5; i = i + 1)
                if (h[i] == h[5 + i])
                    nbad = nbad + 3'd1;
        end
    endfunction

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sb_valid <= 1'b0;
            sh_bad   <= 3'd0;
        end else begin
            sb_valid <= pa | pb;
            sh_bad   <= pa ? nbad(ua[9:0]) : pb ? nbad(ub[9:0]) : 3'd0;
        end
    end

    always @(posedge clk)
        if (pa | pb)
            sb_data <= deint(pa ? ua : ub);

    // ------------------------------------------------------------------
    // Block lock and hypothesis search
    // ------------------------------------------------------------------
    localparam WW = (SLIP_WAIT > 1) ? $clog2(SLIP_WAIT + 1) : 1;

    reg  [6:0]  sh_cnt;             // valid in a row (unlocked)
    reg  [9:0]  win_cnt;            // superblocks in the 1024 window
    reg  [6:0]  bad_cnt;            // invalid in the window
    reg  [2:0]  ph_cnt;             // holds since the last slip
    reg  [1:0]  blank;              // superblocks to ignore after a change
    reg  [WW-1:0] wait_cnt;

    wire        sb_ok   = (sh_bad == 3'd0);
    wire        checked = sb_valid && blank == 2'd0 && wait_cnt == {WW{1'b0}};
    wire        lose    = block_lock && checked && !sb_ok && bad_cnt == 7'd64;
    wire        change  = (!block_lock && checked && !sb_ok) || lose;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            block_lock <= 1'b0;
            sh_cnt     <= 7'd0;
            win_cnt    <= 10'd0;
            bad_cnt    <= 7'd0;
            ph_cnt     <= 3'd0;
            blank      <= 2'd2;
            wait_cnt   <= {WW{1'b0}};
            hold       <= 1'b0;
            slip       <= 1'b0;
        end else begin
            hold <= 1'b0;
            slip <= 1'b0;
            if (wait_cnt != {WW{1'b0}})
                wait_cnt <= wait_cnt - 1'b1;
            if (sb_valid && blank != 2'd0 && wait_cnt == {WW{1'b0}})
                blank <= blank - 2'd1;

            if (change) begin
                block_lock <= 1'b0;
                sh_cnt     <= 7'd0;
                win_cnt    <= 10'd0;
                bad_cnt    <= 7'd0;
                blank      <= 2'd2;
                if (ph_cnt != 3'd4) begin
                    ph_cnt <= ph_cnt + 3'd1;
                    hold   <= 1'b1;
                end else begin
                    ph_cnt   <= 3'd0;
                    slip     <= 1'b1;
                    wait_cnt <= SLIP_WAIT;
                end
            end else if (checked) begin
                if (!block_lock) begin
                    if (sh_cnt == 7'd63) begin
                        block_lock <= 1'b1;
                        sh_cnt     <= 7'd0;
                    end else
                        sh_cnt <= sh_cnt + 7'd1;
                end else begin
                    if (win_cnt == 10'd1023) begin
                        win_cnt <= 10'd0;
                        bad_cnt <= 7'd0;
                    end else begin
                        win_cnt <= win_cnt + 10'd1;
                        if (!sb_ok)
                            bad_cnt <= bad_cnt + 7'd1;
                    end
                end
            end
        end
    end

    // ------------------------------------------------------------------
    // Marker detection on block 0: control header, M0..M2 and ~M0..~M2
    // of PCS lane 0..3 (Table 82-2)
    // ------------------------------------------------------------------
    function [23:0] am_m;           // {M2, M1, M0}
        input [1:0] l;
        begin
            case (l)
                2'd0:    am_m = 24'h2168C1;
                2'd1:    am_m = 24'h8E719D;
                2'd2:    am_m = 24'hE84B59;
                default: am_m = 24'h7B954D;
            endcase
        end
    endfunction

    wire [65:0] b0 = sb_data[65:0];
    reg  [3:0]  am_hit;
    integer c;
    always @* begin
        for (c = 0; c < 4; c = c + 1)
            am_hit[c] = (b0[1:0] == 2'b01) &&
                        (b0[25:2]  ==  am_m(c)) &&
                        (b0[57:34] == ~am_m(c));
    end
    wire        is_am = |am_hit;
    wire [1:0]  hit_id = am_hit[3] ? 2'd3 : am_hit[2] ? 2'd2 :
                         am_hit[1] ? 2'd1 : 2'd0;

    // ------------------------------------------------------------------
    // Marker lock: S_SRCH -> S_CHK (one marker seen) -> S_LCK
    // ------------------------------------------------------------------
    localparam S_SRCH = 2'd0, S_CHK = 2'd1, S_LCK = 2'd2;
    reg [1:0]    am_st;
    reg [AW-1:0] am_cnt;            // superblocks since the last marker slot
    reg [1:0]    miss;
    reg          prev_pos;

    wire at_slot = (am_cnt == {AW{1'b0}});
    wire good_am = is_am && hit_id == lane_id;
    assign am_lock   = (am_st == S_LCK);
    assign sb_am_pos = am_lock && at_slot;
    assign sb_am_mid = am_lock && sb_valid && (am_cnt == AM_SB / 2);

    wire [AW-1:0] am_cnt_n = (am_cnt == AM_SB - 1) ? {AW{1'b0}} : am_cnt + 1'b1;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            am_st    <= S_SRCH;
            am_cnt   <= {AW{1'b0}};
            miss     <= 2'd0;
            lane_id  <= 2'd0;
            prev_pos <= 1'b0;
        end else if (!block_lock) begin
            am_st    <= S_SRCH;
            miss     <= 2'd0;
            prev_pos <= 1'b0;
        end else if (sb_valid) begin
            am_cnt   <= am_cnt_n;
            prev_pos <= sb_am_pos;
            case (am_st)
                S_SRCH:
                    if (is_am) begin
                        am_st   <= S_CHK;
                        lane_id <= hit_id;
                        am_cnt  <= (AM_SB > 1) ? 1 : 0;
                    end
                S_CHK:
                    if (at_slot) begin
                        if (good_am) begin
                            am_st <= S_LCK;
                            miss  <= 2'd0;
                        end else if (is_am) begin
                            lane_id <= hit_id;   // restart from this one
                            am_cnt  <= (AM_SB > 1) ? 1 : 0;
                        end else
                            am_st <= S_SRCH;
                    end
                default:
                    if (at_slot) begin
                        if (good_am)
                            miss <= 2'd0;
                        else if (miss == 2'd3)
                            am_st <= S_SRCH;
                        else
                            miss <= miss + 2'd1;
                    end
            endcase
        end
    end

    always @* sb_first = prev_pos;

    // ------------------------------------------------------------------
    // BIP3 per PCS lane (82.2.8): from (and including) one marker to the
    // next; checked at every marker slot while locked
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

    // accumulators started at a marker: one seen while searching, or any
    // marker slot while locked (a bit error in the marker does not move the
    // slot, so the next period is still checked)
    reg        bip_ok;
    // restart the accumulators: a marker while searching, or any marker slot
    wire       bip_rs = sb_valid && block_lock &&
                        ((am_st == S_SRCH && is_am) || (am_st != S_SRCH && at_slot));
    genvar gi;
    generate for (gi = 0; gi < 5; gi = gi + 1) begin : g_bip
        wire [65:0] blk = sb_data[66*gi +: 66];
        wire [7:0]  bb  = bip8(blk);
        reg  [7:0]  acc;
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                acc        <= 8'd0;
                bip_err[gi] <= 1'b0;
            end else begin
                bip_err[gi] <= 1'b0;
                if (sb_valid && block_lock) begin
                    if (bip_rs) begin
                        if (sb_am_pos && bip_ok)
                            bip_err[gi] <= (blk[33:26] != acc);
                        acc <= bb;
                    end else
                        acc <= acc ^ bb;
                end
            end
        end
    end endgenerate

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)
            bip_ok <= 1'b0;
        else if (!block_lock)
            bip_ok <= 1'b0;
        else if (bip_rs)
            bip_ok <= is_am || am_lock;
        else if (am_st == S_SRCH)
            bip_ok <= 1'b0;
    end

endmodule
