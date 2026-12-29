// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// eth_mac_100g_rx.v - 100G Ethernet receive MAC with the clause 82 64B/66B
// decoder built in: 8 descrambled blocks per cycle from rtl/pcs100g_rx.v in,
// segmented 512-bit frames out (FCS checked and stripped).
//
// Output (8 segments of 8 bytes, byte 0 = m_data[7:0], same format as the
// eth_mac_100g_tx input):
//   m_valid             a beat with frame data (or an end) in it
//   m_sop, m_sop_seg    a frame starts at segment m_sop_seg
//   m_eop, m_eop_seg,   a frame ends in segment m_eop_seg with m_eop_nb
//   m_eop_nb, m_err     bytes (1..8); m_err: bad FCS, a bad block inside the
//                       frame, a runt (under 64 bytes with the FCS), or the
//                       link went down during it
//   stat_crc_err        pulse with m_eop when the FCS is wrong
// At most one start and one end per beat; when both, the end comes first,
// except for a frame of 64 to 68 bytes (with FCS) after an /S/ in the last
// block of a word: it starts in segment 0 and ends in segment 7 of one beat.
// Segments outside frames carry garbage. There is no back-pressure.
//
// Blocks are mapped in place: a data block is a segment, /T/ with k data
// bytes gives those bytes (shifted down one) in its own segment, /S/ (lane 0
// start; the preamble is dropped) starts the frame in the next segment. The
// 4 FCS bytes are removed by moving the end back: k > 4 ends in the /T/
// segment, k <= 4 one segment earlier, which can be the previous beat, so
// the output runs one beat behind a patch point.
//
// Errors: a control or invalid block inside a frame is kept as data and
// marks the frame bad; /S/ inside a frame ends it (bad) and starts a new one.
// Runts that cannot meet the one-start/one-end rule are dropped: a frame
// ended in the beat it started (or after an /S/ in the last slot of the
// previous beat), and one that started in the previous beat whose FCS-less
// end falls back into that beat (/T/ in slot 0 with 4 or fewer bytes).
// A frame is at least 8 blocks between /S/ and /T/, so these never drop a
// frame of 64 bytes or more. Any other frame under 64 bytes (with the FCS)
// comes out with m_err, even with a good FCS. When the link is down
// (!aligned or hi_ber) the MAC clocks itself with idle beats: a frame in
// progress ends with m_err and the pipeline drains.
//
// Pipeline (advances when in_valid or the link is down): decode to B, CRC
// (eth100g_crc, 4 cycles) from B, 5-beat delay (patch at the first stage),
// output register. Verilog 2001
// =============================================================================

module eth_mac_100g_rx (
    input  wire          clk,
    input  wire          rst_n,

    input  wire          in_valid,
    input  wire [15:0]   in_hdr,        // block k: [2k+1:2k]
    input  wire [511:0]  in_pay,        // block k: [64k+63:64k]
    input  wire          aligned,
    input  wire          hi_ber,

    output reg  [511:0]  m_data,
    output reg           m_valid,
    output reg           m_sop,
    output reg  [2:0]    m_sop_seg,
    output reg           m_eop,
    output reg  [2:0]    m_eop_seg,
    output reg  [3:0]    m_eop_nb,
    output reg           m_err,
    output reg           stat_crc_err
);

    localparam [31:0] RESIDUE = 32'hDEBB20E3;

    wire lk = aligned && !hi_ber;
    wire en = in_valid || !lk;

    // ------------------------------------------------------------------
    // Block classification
    // ------------------------------------------------------------------
    reg  [7:0]   isS, isT, bad;
    reg  [23:0]  kk;                     // k of a /T/ block, 3 bits per slot
    reg  [511:0] sd;                     // segment data, /T/ shifted down
    integer j;
    always @* begin
        for (j = 0; j < 8; j = j + 1) begin
            isS[j]       = 1'b0;
            isT[j]       = 1'b0;
            bad[j]       = 1'b0;
            kk[3*j +: 3] = 3'd0;
            sd[64*j +: 64] = in_pay[64*j +: 64];
            if (lk) begin
                if (in_hdr[2*j +: 2] == 2'b01) begin
                    case (in_pay[64*j +: 8])
                        8'h78: isS[j] = 1'b1;
                        8'h87: begin isT[j] = 1'b1; kk[3*j +: 3] = 3'd0; end
                        8'h99: begin isT[j] = 1'b1; kk[3*j +: 3] = 3'd1; end
                        8'hAA: begin isT[j] = 1'b1; kk[3*j +: 3] = 3'd2; end
                        8'hB4: begin isT[j] = 1'b1; kk[3*j +: 3] = 3'd3; end
                        8'hCC: begin isT[j] = 1'b1; kk[3*j +: 3] = 3'd4; end
                        8'hD2: begin isT[j] = 1'b1; kk[3*j +: 3] = 3'd5; end
                        8'hE1: begin isT[j] = 1'b1; kk[3*j +: 3] = 3'd6; end
                        8'hFF: begin isT[j] = 1'b1; kk[3*j +: 3] = 3'd7; end
                        default: bad[j] = 1'b1;
                    endcase
                end else if (in_hdr[2*j +: 2] != 2'b10) begin
                    bad[j] = 1'b1;
                end
            end
            if (isT[j])
                sd[64*j +: 64] = {8'h00, in_pay[64*j + 8 +: 56]};
        end
    end

    // ------------------------------------------------------------------
    // Frame events in the beat
    // ------------------------------------------------------------------
    reg          inf;                    // in a frame at the beat start
    reg          pend;                   // it started in slot 7, no data yet
    reg          ferr;                   // it is bad so far
    reg          first;                  // it started in the beat before
    reg  [2:0]   sl;                     // the slot of its /S/

    reg  [7:0]   ev;
    reg          has_e;                  // a /T/ or /S/ (or the abort)
    reg  [2:0]   e;                      // the first one
    reg          anyS;
    reg  [2:0]   ls;                     // the last /S/
    reg          t_after;                // a /T/ after it
    reg          start;                  // a new frame continues past the beat
    reg  [7:0]   below_e, above_s;
    reg          err_old, err_new;
    reg          abort;
    reg          eT, eS;                 // kind of the first event
    reg  [2:0]   ek;
    reg          early;                  // its end falls in the previous beat
    integer q;
    always @* begin
        abort = !lk && inf;
        ev    = isS | isT;
        has_e = abort || (|ev);
        e     = 3'd0;
        for (q = 7; q >= 0; q = q - 1)
            if (ev[q])
                e = q[2:0];
        anyS = |isS;
        ls   = 3'd0;
        for (q = 0; q < 8; q = q + 1)
            if (isS[q])
                ls = q[2:0];
        for (q = 0; q < 8; q = q + 1) begin
            below_e[q] = !has_e || (q[2:0] < e);
            above_s[q] = q[2:0] > ls;
        end
        t_after = |(isT & above_s);
        start   = anyS && !t_after;
        err_old = ferr || |(bad & below_e);
        err_new = |(bad & above_s);
        eT      = !abort && isT[e];
        eS      = !abort && isS[e];
        ek      = kk[3*e +: 3];
        early   = (e == 3'd0) && (abort || eS || ek <= 3'd4);
    end

    // ------------------------------------------------------------------
    // Stage B: decoded beat (CRC input) and the patch of the beat before
    // ------------------------------------------------------------------
    reg  [511:0] b_data;
    reg          b_sop, b_eop, b_err;
    reg  [2:0]   b_ss, b_es;
    reg  [3:0]   b_nb;
    reg          c_sop, c_eop;
    reg  [2:0]   c_ss, c_es;
    reg  [3:0]   c_nb;

    reg          n_sop, n_eop, n_err;
    reg  [2:0]   n_ss, n_es;
    reg  [3:0]   n_nb;
    reg          n_ceop;
    reg  [2:0]   n_ces;
    reg  [3:0]   n_cnb;
    reg          pp;                     // patch: end in the beat before
    reg          pdrop;                  // drop the frame started there
    reg  [3:0]   p_nb;
    reg          p_err;
    always @* begin
        // start of a frame
        n_sop = 1'b0;
        n_ss  = 3'd0;
        if (start && ls != 3'd7) begin
            n_sop = 1'b1;
            n_ss  = ls + 3'd1;
        end else if (inf && pend && !has_e) begin
            n_sop = 1'b1;
        end
        // end of the frame in progress (not a dropped runt)
        n_eop = inf && has_e && !pend && !early;
        // runt: fewer than 8 blocks between its /S/ (previous beat, slot
        // sl) and this end, so under 64 bytes with the FCS
        n_err = err_old || eS || (first && e <= sl);
        n_es  = e - 3'd1;
        n_nb  = 4'd8;
        if (eT && ek > 3'd4) begin
            n_es = e;
            n_nb = {1'b0, ek} - 4'd4;
        end else if (eT) begin
            n_nb = {1'b0, ek} + 4'd4;
        end
        pp    = inf && has_e && !pend && early;
        pdrop = b_sop && b_ss != 3'd0;
        p_nb  = eT ? {1'b0, ek} + 4'd4 : 4'd8;
        p_err = err_old || !eT;
        // CRC view: the end with the FCS
        n_ceop = inf && has_e && !pend;
        if (eT && ek != 3'd0) begin
            n_ces = e;
            n_cnb = {1'b0, ek};
        end else if (e == 3'd0) begin
            n_ces = 3'd0;
            n_cnb = 4'd0;
        end else begin
            n_ces = e - 3'd1;
            n_cnb = 4'd8;
        end
    end

    // delay line flags: {sop, ss, eop, es, nb, err, pe}
    localparam FW = 14;
    reg  [FW-1:0] df [0:4];
    reg  [511:0]  dd [0:4];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            inf   <= 1'b0;
            pend  <= 1'b0;
            ferr  <= 1'b0;
            first <= 1'b0;
            sl    <= 3'd0;
            b_sop <= 1'b0; b_eop <= 1'b0; b_err <= 1'b0;
            b_ss  <= 3'd0; b_es  <= 3'd0; b_nb  <= 4'd8;
            c_sop <= 1'b0; c_eop <= 1'b0;
            c_ss  <= 3'd0; c_es  <= 3'd0; c_nb  <= 4'd8;
            for (q = 0; q < 5; q = q + 1)
                df[q] <= {FW{1'b0}};
        end else if (en) begin
            first <= start;
            if (start)
                sl <= ls;
            if (start) begin
                inf  <= 1'b1;
                pend <= (ls == 3'd7);
                ferr <= err_new;
            end else if (has_e) begin
                inf  <= 1'b0;
                pend <= 1'b0;
                ferr <= 1'b0;
            end else begin
                pend <= 1'b0;
                ferr <= inf && err_old;
            end
            b_sop <= n_sop; b_ss <= n_ss;
            b_eop <= n_eop; b_es <= n_es; b_nb <= n_nb; b_err <= n_err;
            c_sop <= n_sop; c_ss <= n_ss;
            c_eop <= n_ceop; c_es <= n_ces; c_nb <= n_cnb;
            // B -> D0 with the patch
            df[0] <= {b_sop && !(pp && pdrop), b_ss,
                      b_eop || (pp && !pdrop),
                      (pp && !pdrop) ? 3'd7 : b_es,
                      (pp && !pdrop) ? p_nb : b_nb,
                      (pp && !pdrop) ? p_err : b_err,
                      pp && !pdrop};
            for (q = 1; q < 5; q = q + 1)
                df[q] <= df[q-1];
        end
    end

    always @(posedge clk) begin
        if (en) begin
            b_data <= sd;
            dd[0]  <= b_data;
            for (q = 1; q < 5; q = q + 1)
                dd[q] <= dd[q-1];
        end
    end

    // ------------------------------------------------------------------
    // CRC over the frame with its FCS
    // ------------------------------------------------------------------
    wire        crc_valid;
    wire [31:0] crc;
    eth100g_crc u_crc (
        .clk(clk), .rst_n(rst_n), .en(en),
        .data(b_data), .sop(c_sop), .sop_seg(c_ss),
        .eop(c_eop), .eop_seg(c_es), .eop_nb(c_nb),
        .crc_valid(crc_valid), .crc(crc)
    );

    // The result for an end in beat n shows with D3 = beat n; D4's own end
    // (not patched) was seen one beat earlier and is held.
    wire now_good = crc_valid && (crc == RESIDUE);
    reg  hold_good;
    reg  oinf;

    wire [FW-1:0] f4  = df[4];
    wire          o_sop = f4[13];
    wire [2:0]    o_ss  = f4[12:10];
    wire          o_eop = f4[9];
    wire [2:0]    o_es  = f4[8:6];
    wire [3:0]    o_nb  = f4[5:2];
    wire          o_err = f4[1];
    wire          o_pe  = f4[0];
    wire          good  = o_pe ? now_good : hold_good;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            hold_good    <= 1'b0;
            oinf         <= 1'b0;
            m_valid      <= 1'b0;
            m_sop        <= 1'b0;
            m_sop_seg    <= 3'd0;
            m_eop        <= 1'b0;
            m_eop_seg    <= 3'd0;
            m_eop_nb     <= 4'd8;
            m_err        <= 1'b0;
            stat_crc_err <= 1'b0;
        end else begin
            m_valid      <= 1'b0;
            stat_crc_err <= 1'b0;
            if (en) begin
                hold_good    <= now_good;
                // a frame that starts and ends in this beat leaves none open
                if (o_sop)
                    oinf <= !(o_eop && o_es >= o_ss);
                else if (o_eop)
                    oinf <= 1'b0;
                m_valid      <= o_sop || o_eop || oinf;
                m_sop        <= o_sop;
                m_sop_seg    <= o_ss;
                m_eop        <= o_eop;
                m_eop_seg    <= o_es;
                m_eop_nb     <= o_nb;
                m_err        <= o_eop && (o_err || !good);
                stat_crc_err <= o_eop && !good;
            end
        end
    end

    always @(posedge clk)
        if (en)
            m_data <= dd[4];

endmodule
