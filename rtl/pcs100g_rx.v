// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// pcs100g_rx.v - 100GBASE-R PCS receive (IEEE 802.3 clause 82) from four
// CAUI-4 lanes on GTYE4 transceivers in 64B/66B async gearbox mode, all on
// one RXUSRCLK2 (each lane's gearbox FIFO takes up its phase). Pairs with
// rtl/pcs100g_tx.v.
//
//   pcs100g_rx_lane x4  superblock alignment (RXGEARBOXSLIP), block lock,
//                       marker lock, BIP3; see the LIMITATION there
//   deskew              per lane a DESKEW_DEPTH-deep LUTRAM FIFO of whole
//                       superblocks (one block of each of its 5 PCS lanes);
//                       marker superblocks are not written. Each lane starts
//                       writing after a marker once all lanes have marker
//                       lock; one reader takes a superblock from every lane
//                       when all have one: one round = 20 blocks, one per
//                       PCS lane
//   lane order          with LANE_PERM, the lane carrying PCS lanes m+4i is
//                       found from the markers (any physical lane swap)
//   words               2 rounds -> 5 words of 8 blocks (block 8w+s of the
//                       40); the reader only waits at a round boundary
//   descrambler         feed-forward, on the valid words
//
// Output: out_valid words of 8 blocks (block k in out_hdr[2k+1:2k],
// out_pay[64k+63:64k]), the format pcs100g_tx takes. Marker deletion leaves
// about 2.5 invalid cycles per AM_FRAMES frames; there is no idle insertion.
//
// A deskew fault (overflow, lanes out of step, lane set not 0..3, a lane
// losing marker lock) flushes the FIFOs and starts again.
//
// BER monitor (82.2.18.2.4): hi_ber when BER_COUNT invalid sync headers (all
// lanes) arrive in BER_CYCLES cycles (500 us = 97656 cycles at 195.3125 MHz).
// Verilog 2001
// =============================================================================

module pcs100g_rx #(
    parameter AM_FRAMES    = 8192,   // as pcs100g_tx: 2*AM_FRAMES superblocks
    parameter SLIP_WAIT    = 64,
    parameter DESKEW_DEPTH = 32,     // superblocks per lane, a power of 2
    parameter LANE_PERM    = 1,      // 0: physical lane m must carry m+4i
    parameter BER_CYCLES   = 97656,
    parameter BER_COUNT    = 97
) (
    input  wire          clk,
    input  wire          rst_n,

    input  wire [511:0]  gt_rxdata,     // lane m: [128m+127:128m]
    input  wire [23:0]   gt_rxheader,   // lane m: [6m+5:6m]
    output wire [3:0]    gt_rxslip,     // RXGEARBOXSLIP, per lane

    output reg           out_valid,
    output reg  [15:0]   out_hdr,
    output wire [511:0]  out_pay,

    output wire [3:0]    block_lock,
    output wire [3:0]    am_lock,
    output reg           aligned,
    output reg           hi_ber,
    output reg  [19:0]   bip_err,       // pulse, bit 5p+i: lane p, block i
    output reg           deskew_err     // pulse: a deskew fault
);

    localparam DW = $clog2(DESKEW_DEPTH);

    // ------------------------------------------------------------------
    // Lanes
    // ------------------------------------------------------------------
    wire [3:0]    sb_valid, sb_am_pos, sb_am_mid, sb_first;
    wire [1319:0] sb_data;
    wire [7:0]    lane_id;
    wire [19:0]   lane_bip;
    wire [11:0]   lane_shbad;

    genvar gp;
    generate for (gp = 0; gp < 4; gp = gp + 1) begin : g_lane
        pcs100g_rx_lane #(.AM_SB(2 * AM_FRAMES), .SLIP_WAIT(SLIP_WAIT)) u_lane (
            .clk(clk), .rst_n(rst_n),
            .rxdata(gt_rxdata[128*gp +: 128]), .rxheader(gt_rxheader[6*gp +: 6]),
            .slip(gt_rxslip[gp]),
            .sb_valid(sb_valid[gp]), .sb_data(sb_data[330*gp +: 330]),
            .sb_am_pos(sb_am_pos[gp]), .sb_am_mid(sb_am_mid[gp]),
            .sb_first(sb_first[gp]),
            .block_lock(block_lock[gp]), .am_lock(am_lock[gp]),
            .lane_id(lane_id[2*gp +: 2]), .bip_err(lane_bip[5*gp +: 5]),
            .sh_bad(lane_shbad[3*gp +: 3])
        );
    end endgenerate

    always @(posedge clk or negedge rst_n)
        if (!rst_n)
            bip_err <= 20'd0;
        else
            bip_err <= lane_bip;

    // ------------------------------------------------------------------
    // Deskew control
    //   A_IDLE: wait for marker lock on all lanes, take the lane order,
    //           start half a marker period after a lane 0 marker
    //   A_FILL: each lane writes from its next marker; first read -> A_RUN
    // Starting mid-period means every lane's next marker is the same one
    // (no race) while the lane skew is under half a marker period.
    // ------------------------------------------------------------------
    localparam A_IDLE = 2'd0, A_FILL = 2'd1, A_RUN = 2'd2;
    reg  [1:0]     a_st;
    reg  [3:0]     wr_on;
    reg  [DW-1:0]  wptr [0:3];
    reg  [DW-1:0]  rptr;
    reg  [1:0]     sel [0:3];       // PCS lanes m+4i come from lane sel[m]
    wire           rd_req;          // a round could be taken
    wire           rd;              // reader takes a round this cycle
    reg            fault;

    // lane order from the marker lane ids
    reg  [7:0]     sel_n;
    reg            perm_ok;
    integer m, q;
    always @* begin
        sel_n   = 8'd0;
        perm_ok = 1'b1;
        for (m = 0; m < 4; m = m + 1) begin
            if (LANE_PERM != 0) begin
                q = 0;
                for (q = 0; q < 4; q = q + 1)
                    if (lane_id[2*q +: 2] == m)
                        sel_n[2*m +: 2] = q;
            end else
                sel_n[2*m +: 2] = m;
        end
        // a permutation: every id 0..3 present (4 ids, 4 values)
        for (m = 0; m < 4; m = m + 1)
            if (lane_id[2*sel_n[2*m +: 2] +: 2] != m)
                perm_ok = 1'b0;
    end

    wire [3:0] we;
    wire [3:0] nonempty;
    wire [3:0] full;
    generate for (gp = 0; gp < 4; gp = gp + 1) begin : g_ptr
        assign we[gp]       = wr_on[gp] && sb_valid[gp] && !sb_am_pos[gp];
        assign nonempty[gp] = (wptr[gp] != rptr);
        assign full[gp]     = ((wptr[gp] + 1'b1) == rptr);
    end endgenerate

    // fault: overflow, a lane out of marker lock, or lanes out of step
    // (first-after-marker flags differ in one round)
    wire [3:0] rd_first;
    wire       step_err = rd_req && !(rd_first == 4'h0 || rd_first == 4'hF);

    always @* begin
        fault = 1'b0;
        if (a_st != A_IDLE) begin
            if (am_lock != 4'hF)       fault = 1'b1;
            if (|(we & full))          fault = 1'b1;
            if (step_err)              fault = 1'b1;
        end
    end

    integer k;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            a_st       <= A_IDLE;
            wr_on      <= 4'd0;
            rptr       <= {DW{1'b0}};
            aligned    <= 1'b0;
            deskew_err <= 1'b0;
            for (k = 0; k < 4; k = k + 1) begin
                wptr[k] <= {DW{1'b0}};
                sel[k]  <= k;
            end
        end else begin
            deskew_err <= fault;
            if (fault) begin
                a_st    <= A_IDLE;
                wr_on   <= 4'd0;
                rptr    <= {DW{1'b0}};
                aligned <= 1'b0;
                for (k = 0; k < 4; k = k + 1)
                    wptr[k] <= {DW{1'b0}};
            end else begin
                for (k = 0; k < 4; k = k + 1) begin
                    if (we[k])
                        wptr[k] <= wptr[k] + 1'b1;
                    if (a_st == A_FILL && sb_valid[k] && sb_am_pos[k])
                        wr_on[k] <= 1'b1;
                end
                if (rd)
                    rptr <= rptr + 1'b1;
                case (a_st)
                    A_IDLE:
                        if (am_lock == 4'hF && perm_ok && sb_am_mid[0]) begin
                            a_st <= A_FILL;
                            for (k = 0; k < 4; k = k + 1)
                                sel[k] <= sel_n[2*k +: 2];
                        end
                    A_FILL:
                        if (rd) begin
                            a_st    <= A_RUN;
                            aligned <= 1'b1;
                        end
                    default: ;
                endcase
            end
        end
    end

    // ------------------------------------------------------------------
    // FIFOs (distributed RAM, asynchronous read): {first, superblock}
    // ------------------------------------------------------------------
    wire [330:0] rdat [0:3];
    generate for (gp = 0; gp < 4; gp = gp + 1) begin : g_mem
        (* ram_style = "distributed" *)
        reg [330:0] mem [0:DESKEW_DEPTH-1];
        always @(posedge clk)
            if (we[gp])
                mem[wptr[gp]] <= {sb_first[gp], sb_data[330*gp +: 330]};
        assign rdat[gp]     = mem[rptr];
        assign rd_first[gp] = rdat[gp][330];
    end endgenerate

    // superblock of PCS lanes m+4i
    wire [329:0] sbm [0:3];
    generate for (gp = 0; gp < 4; gp = gp + 1) begin : g_sel
        if (LANE_PERM != 0) begin : g_p
            assign sbm[gp] = rdat[sel[gp]][329:0];
        end else begin : g_n
            assign sbm[gp] = rdat[gp][329:0];
        end
    end endgenerate

    // ------------------------------------------------------------------
    // Rounds -> words. rc: 0 read A, 1, 2 read B, 3, 4. A read waits until
    // every lane has a superblock; the word index ws follows one cycle
    // later, from rounds RA (A) and RB (B), indexed by PCS lane.
    // ------------------------------------------------------------------
    reg  [2:0]    rc;
    reg  [2:0]    ws;
    reg           wv;
    reg  [1319:0] ra, rb;           // PCS lane j in [66j+65:66j]
    wire          need = (rc == 3'd0 || rc == 3'd2);
    assign rd_req = (a_st != A_IDLE) && need && (nonempty == 4'hF);
    assign rd     = rd_req && !fault;

    reg [1319:0] round_n;
    integer j;
    always @* begin
        for (j = 0; j < 20; j = j + 1)
            round_n[66*j +: 66] = sbm[j % 4][66*(j / 4) +: 66];
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rc <= 3'd0;
            ws <= 3'd0;
            wv <= 1'b0;
        end else if (fault || a_st == A_IDLE) begin
            rc <= 3'd0;
            wv <= 1'b0;
        end else begin
            wv <= 1'b0;
            if (!need || rd) begin
                ws <= rc;
                wv <= 1'b1;
                rc <= (rc == 3'd4) ? 3'd0 : rc + 3'd1;
            end
        end
    end

    always @(posedge clk) begin
        if (rd && rc == 3'd0) ra <= round_n;
        if (rd && rc == 3'd2) rb <= round_n;
    end

    // word ws, slot s = block 8 ws + s of the 40 (A: 0-19, B: 20-39)
    reg [527:0] word;
    integer s;
    always @* begin
        for (s = 0; s < 8; s = s + 1) begin
            case (ws)
                3'd0:    word[66*s +: 66] = ra[66*s +: 66];
                3'd1:    word[66*s +: 66] = ra[66*(8 + s) +: 66];
                3'd2:    word[66*s +: 66] = (s < 4) ? ra[66*(16 + s) +: 66]
                                                    : rb[66*(s - 4) +: 66];
                3'd3:    word[66*s +: 66] = rb[66*(4 + s) +: 66];
                default: word[66*s +: 66] = rb[66*(12 + s) +: 66];
            endcase
        end
    end

    // ------------------------------------------------------------------
    // Descrambler (registered); headers follow
    // ------------------------------------------------------------------
    wire [511:0] w_pay;
    wire [15:0]  w_hdr;
    genvar gb;
    generate for (gb = 0; gb < 8; gb = gb + 1) begin : g_split
        assign w_hdr[2*gb +: 2]  = word[66*gb +: 2];
        assign w_pay[64*gb +: 64] = word[66*gb + 2 +: 64];
    end endgenerate

    pcs100g_scrambler #(.NB(8), .DESCRAMBLE(1)) u_desc (
        .clk(clk), .rst_n(rst_n), .en(wv), .din(w_pay), .dout(out_pay)
    );

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            out_hdr   <= 16'd0;
        end else begin
            out_valid <= wv;
            if (wv)
                out_hdr <= w_hdr;
        end
    end

    // ------------------------------------------------------------------
    // BER monitor
    // ------------------------------------------------------------------
    localparam BW = $clog2(BER_CYCLES + 1);
    localparam NW = $clog2(BER_COUNT + 21);   // count + one cycle's 20
    reg  [BW-1:0] ber_t;
    reg  [NW-1:0] ber_n;
    reg  [4:0]    shb;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            shb <= 5'd0;
        end else begin
            shb <= (block_lock[0] ? lane_shbad[2:0]  : 3'd0) +
                   (block_lock[1] ? lane_shbad[5:3]  : 3'd0) +
                   (block_lock[2] ? lane_shbad[8:6]  : 3'd0) +
                   (block_lock[3] ? lane_shbad[11:9] : 3'd0);
        end
    end

    // ber_hit: the count including this cycle's errors reaches BER_COUNT
    // (ber_n stops counting there). The last cycle of a window counts too:
    // a window that reaches BER_COUNT in its last cycles raises hi_ber.
    wire [NW:0] ber_sum = {1'b0, ber_n} + {{(NW - 4){1'b0}}, shb};
    wire       ber_hit = (ber_sum >= BER_COUNT);
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            ber_t  <= {BW{1'b0}};
            ber_n  <= {NW{1'b0}};
            hi_ber <= 1'b0;
        end else begin
            if (ber_t == BER_CYCLES - 1) begin
                ber_t  <= {BW{1'b0}};
                ber_n  <= {NW{1'b0}};
                hi_ber <= ber_hit;
            end else begin
                ber_t <= ber_t + 1'b1;
                if (ber_n < BER_COUNT)
                    ber_n <= ber_sum[NW-1:0];
                if (ber_hit)
                    hi_ber <= 1'b1;
            end
        end
    end

endmodule
