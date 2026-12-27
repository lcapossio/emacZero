// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// sfp_stream_node.v - Line-rate traffic generator and checker on one MAC
//
// eth_mac_sys (GMII, 2500BASE-X byte rate, both checksum offloads built) runs
// on mac_clk, the PCS/PMA userclk2, as system clock and GMII clock. Its AXIS
// ports go through axis_wide_cdc to a 32-bit port on user_clk (125 MHz),
// where a generator sends frames as fast as the MAC takes them and a checker
// verifies every frame from the other node.
//
// Frame (len bytes before the FCS, 60..1514):
//   [0..5] FF:FF:FF:FF:FF:FF  [6..11] 02:00:00:00:00:NODE_ID
//   [12..13] 0x88B5  [14..17] sequence number (big endian)
//   [18..19] len (big endian)  [20..] byte i = (i + seq) & 0xFF
// The checker takes a frame as good when its header (with PEER_ID as the
// source MAC's last byte), length field, actual length and every payload byte
// match and it has no terror. Its sequence number should be the last one plus
// 1; a jump forward counts the missing frames as lost (the first frame after
// a clear sets the reference). A sequence number at or behind the expected
// one (a duplicate or a reordered frame) counts in rx_seqerr and leaves the
// expected number alone, so it cannot cancel an earlier gap. A frame that is
// not good counts as bad and takes up the next sequence number, so a damaged
// frame that still arrives is bad, not also lost.
//
// ctrl (user_clk, already synchronized): run, clear, len. While run is high
// the generator sends back to back; when it drops, the frame in progress
// finishes. clear zeroes the counters and the sequence numbers.
// The rate meter counts good bytes over each 2^WIN_BITS user_clk cycles
// (2^28: 2.147 s at 125 MHz) and holds the last complete window; a frame
// that completes on the window's last cycle counts in the next window.
// Verilog 2001
// =============================================================================

module sfp_stream_node #(
    parameter [7:0] NODE_ID = 8'h01,
    parameter [7:0] PEER_ID = 8'h02,     // NODE_ID of the node sending to this one
    parameter WIN_BITS = 28              // rate window = 2^WIN_BITS user_clk
)(
    input  wire        user_clk,
    input  wire        user_rst_n,
    input  wire        mac_clk,          // userclk2, 312.5 MHz
    input  wire        mac_rst_n,

    input  wire        run,
    input  wire        clear,
    input  wire [10:0] len,              // 60..1514, clamped

    // GMII to / from the PCS/PMA (mac_clk)
    output wire [7:0]  gmii_txd,
    output wire        gmii_tx_en,
    output wire        gmii_tx_er,
    input  wire [7:0]  gmii_rxd,
    input  wire        gmii_rx_dv,
    input  wire        gmii_rx_er,

    // Counters (user_clk)
    output reg  [31:0] tx_frames,
    output reg  [31:0] rx_good,
    output reg  [31:0] rx_bad,
    output reg  [31:0] rx_lost,
    output reg  [31:0] rx_seqerr,        // duplicate or reordered good frames
    output reg  [47:0] rx_bytes,         // bytes of good frames, before FCS
    output reg  [31:0] win_bytes         // good bytes in the last window
);

    // =========================================================================
    // MAC and wide port
    // =========================================================================
    wire [31:0] s_tdata, m_tdata;
    wire [3:0]  s_tkeep, m_tkeep;
    wire        s_tvalid, s_tready, s_tlast;
    wire        m_tvalid, m_tlast, m_terror, m_tsof;

    wire [7:0] mtx_tdata, mrx_tdata;
    wire       mtx_tvalid, mtx_tready, mtx_tlast;
    wire       mrx_tvalid, mrx_tready, mrx_tlast, mrx_terror, mrx_tsof;

    axis_wide_cdc #(.USER_BYTES(4)) u_wide (
        .user_clk      (user_clk),
        .user_rst_n    (user_rst_n),
        .mac_clk       (mac_clk),
        .mac_rst_n     (mac_rst_n),
        .s_axis_tdata  (s_tdata),
        .s_axis_tkeep  (s_tkeep),
        .s_axis_tvalid (s_tvalid),
        .s_axis_tready (s_tready),
        .s_axis_tlast  (s_tlast),
        .m_axis_tdata  (m_tdata),
        .m_axis_tkeep  (m_tkeep),
        .m_axis_tvalid (m_tvalid),
        .m_axis_tready (1'b1),
        .m_axis_tlast  (m_tlast),
        .m_axis_terror (m_terror),
        .m_axis_tsof   (m_tsof),
        .tx_tdata      (mtx_tdata),
        .tx_tvalid     (mtx_tvalid),
        .tx_tready     (mtx_tready),
        .tx_tlast      (mtx_tlast),
        .rx_tdata      (mrx_tdata),
        .rx_tvalid     (mrx_tvalid),
        .rx_tready     (mrx_tready),
        .rx_tlast      (mrx_tlast),
        .rx_terror     (mrx_terror),
        .rx_tsof       (mrx_tsof)
    );

    eth_mac_sys #(
        .PHY_INTERFACE   ("GMII"),
        .MAX_FRAME       (1518),
        .TX_CSUM_OFFLOAD (1),
        .RX_CSUM_OFFLOAD (1),
        .GMII_LINE_RATE  (2500),
        .CLK_FREQ_HZ     (312_500_000),
        .TXRX_EN_AT_RESET(1)             // no CSR writes: TX/RX run from reset
    ) u_mac (
        .clk            (mac_clk),
        .rst_n          (mac_rst_n),
        .s_axi_awaddr   (8'd0),
        .s_axi_awvalid  (1'b0),
        .s_axi_awready  (),
        .s_axi_wdata    (32'd0),
        .s_axi_wstrb    (4'd0),
        .s_axi_wvalid   (1'b0),
        .s_axi_wready   (),
        .s_axi_bresp    (),
        .s_axi_bvalid   (),
        .s_axi_bready   (1'b1),
        .s_axi_araddr   (8'd0),
        .s_axi_arvalid  (1'b0),
        .s_axi_arready  (),
        .s_axi_rdata    (),
        .s_axi_rresp    (),
        .s_axi_rvalid   (),
        .s_axi_rready   (1'b1),
        .s_axis_tdata   (mtx_tdata),
        .s_axis_tvalid  (mtx_tvalid),
        .s_axis_tready  (mtx_tready),
        .s_axis_tlast   (mtx_tlast),
        .m_axis_tdata   (mrx_tdata),
        .m_axis_tvalid  (mrx_tvalid),
        .m_axis_tready  (mrx_tready),
        .m_axis_tlast   (mrx_tlast),
        .m_axis_terror  (mrx_terror),
        .m_axis_tsof    (mrx_tsof),
        .mii_txd        (),
        .mii_tx_en      (),
        .mii_tx_clk     (1'b0),
        .mii_rxd        (4'd0),
        .mii_rx_dv      (1'b0),
        .mii_rx_er      (1'b0),
        .mii_rx_clk     (1'b0),
        .mii_col        (1'b0),
        .mii_crs        (1'b0),
        .clk_125        (mac_clk),
        .clk_125_90     (mac_clk),
        .clk_25         (1'b0),
        .clk_2_5        (1'b0),
        .rgmii_txd      (),
        .rgmii_tx_ctl   (),
        .rgmii_txc      (),
        .rgmii_rxd      (4'd0),
        .rgmii_rx_ctl   (1'b0),
        .rgmii_rxc      (1'b0),
        .phy_gmii_txd   (gmii_txd),
        .phy_gmii_tx_en (gmii_tx_en),
        .phy_gmii_tx_er (gmii_tx_er),
        .phy_gmii_txc   (),
        .phy_gmii_rx_clk(mac_clk),
        .phy_gmii_rxd   (gmii_rxd),
        .phy_gmii_rx_dv (gmii_rx_dv),
        .phy_gmii_rx_er (gmii_rx_er),
        .mdc            (),
        .mdio_i         (1'b1),
        .mdio_o         (),
        .mdio_oe        (),
        .cfg_ip_addr    (),
        .irq            ()
    );

    // =========================================================================
    // Frame bytes: byte i of a frame with sequence number seq and length L
    // =========================================================================
    function [7:0] fbyte;
        input [10:0] i;
        input [31:0] seq;
        input [10:0] l;
        begin
            case (i)
                11'd0, 11'd1, 11'd2, 11'd3, 11'd4, 11'd5: fbyte = 8'hFF;
                11'd6:  fbyte = 8'h02;
                11'd11: fbyte = NODE_ID;
                11'd7, 11'd8, 11'd9, 11'd10: fbyte = 8'h00;
                11'd12: fbyte = 8'h88;
                11'd13: fbyte = 8'hB5;
                11'd14: fbyte = seq[31:24];
                11'd15: fbyte = seq[23:16];
                11'd16: fbyte = seq[15:8];
                11'd17: fbyte = seq[7:0];
                11'd18: fbyte = {5'd0, l[10:8]};
                11'd19: fbyte = l[7:0];
                default: fbyte = i[7:0] + seq[7:0];
            endcase
        end
    endfunction

    // =========================================================================
    // Generator
    // =========================================================================
    wire [10:0] len_c = (len < 11'd60) ? 11'd60 : (len > 11'd1514) ? 11'd1514 : len;

    reg         g_active;
    reg  [10:0] g_pos;            // byte index of the current beat
    reg  [10:0] g_len;
    reg  [31:0] g_seq;

    assign s_tvalid = g_active;
    assign s_tlast  = (g_pos + 11'd4 >= g_len);
    assign s_tkeep  = !s_tlast ? 4'hF :
                      (g_len - g_pos == 11'd1) ? 4'h1 :
                      (g_len - g_pos == 11'd2) ? 4'h3 :
                      (g_len - g_pos == 11'd3) ? 4'h7 : 4'hF;
    assign s_tdata  = {fbyte(g_pos + 11'd3, g_seq, g_len), fbyte(g_pos + 11'd2, g_seq, g_len),
                       fbyte(g_pos + 11'd1, g_seq, g_len), fbyte(g_pos,          g_seq, g_len)};

    always @(posedge user_clk or negedge user_rst_n) begin
        if (!user_rst_n) begin
            g_active  <= 1'b0;
            g_pos     <= 11'd0;
            g_len     <= 11'd60;
            g_seq     <= 32'd0;
            tx_frames <= 32'd0;
        end else begin
            if (!g_active) begin
                if (clear) begin
                    g_seq     <= 32'd0;
                    tx_frames <= 32'd0;
                end else if (run) begin
                    g_active <= 1'b1;
                    g_pos    <= 11'd0;
                    g_len    <= len_c;
                end
            end else if (s_tready) begin
                if (s_tlast) begin
                    g_active  <= 1'b0;
                    g_seq     <= g_seq + 32'd1;
                    tx_frames <= tx_frames + 32'd1;
                end else begin
                    g_pos <= g_pos + 11'd4;
                end
            end
        end
    end

    // =========================================================================
    // Checker
    // =========================================================================
    reg  [10:0] c_pos;            // byte index of the current beat
    reg  [31:0] c_seq;            // sequence number, from bytes 14..17
    reg  [10:0] c_lenf;           // length field, from bytes 18..19
    reg         c_ok;             // frame good so far
    reg         c_synced;         // a good frame has set the reference
    reg  [31:0] c_next;           // expected sequence number

    // Sequence number and length as they stand after this beat (bytes 14..19
    // span beats 3 and 4), for comparing payload bytes in later beats.
    wire [31:0] seq_now = (c_pos == 11'd12) ? {m_tdata[23:16], m_tdata[31:24], 16'd0} :
                          (c_pos == 11'd16) ? {c_seq[31:16], m_tdata[7:0], m_tdata[15:8]} : c_seq;
    wire [10:0] lenf_now = (c_pos == 11'd16) ? {m_tdata[18:16], m_tdata[31:24]} : c_lenf;

    // Per-lane compare. Header bytes 0..13 against fixed values; 14..19 are
    // captured (the length field must match the actual length at tlast);
    // payload bytes against (i + seq).
    reg  [3:0] lane_ok;
    reg [10:0] bi;
    reg  [7:0] exp_b;
    integer k;
    always @(*) begin
        for (k = 0; k < 4; k = k + 1) begin
            bi = c_pos + k;
            if (bi >= 11'd14 && bi <= 11'd19) begin
                lane_ok[k] = 1'b1;
            end else begin
                // Source MAC byte 11 is the sending node's ID: PEER_ID.
                exp_b = (bi == 11'd11) ? PEER_ID :
                        (bi < 11'd14)  ? fbyte(bi, 32'd0, 11'd0) : (bi[7:0] + seq_now[7:0]);
                lane_ok[k] = !m_tkeep[k] || (m_tdata[8*k +: 8] == exp_b);
            end
        end
    end

    wire [10:0] beat_bytes = m_tkeep[3] ? 11'd4 : m_tkeep[2] ? 11'd3 :
                             m_tkeep[1] ? 11'd2 : 11'd1;
    wire [10:0] frame_len  = c_pos + beat_bytes;
    wire        frame_good = c_ok && (&lane_ok) && !m_terror &&
                             (frame_len == lenf_now) && (frame_len >= 11'd60);

    // A good frame completes on this beat (it counts in the rate window).
    wire        good_done  = m_tvalid && m_tlast && !clear && frame_good;
    // Sequence number distance from the expected one: below 2^31 is a jump
    // forward (that many frames lost), from 2^31 a duplicate or reorder.
    wire [31:0] seq_gap    = seq_now - c_next;

    // Rate window
    reg [WIN_BITS-1:0] win_cnt;
    reg [31:0] win_acc;

    always @(posedge user_clk or negedge user_rst_n) begin
        if (!user_rst_n) begin
            c_pos     <= 11'd0;
            c_seq     <= 32'd0;
            c_lenf    <= 11'd0;
            c_ok      <= 1'b1;
            c_synced  <= 1'b0;
            c_next    <= 32'd0;
            rx_good   <= 32'd0;
            rx_bad    <= 32'd0;
            rx_lost   <= 32'd0;
            rx_seqerr <= 32'd0;
            rx_bytes  <= 48'd0;
            win_cnt   <= {WIN_BITS{1'b0}};
            win_acc   <= 32'd0;
            win_bytes <= 32'd0;
        end else begin
            win_cnt <= win_cnt + 1'b1;
            if (&win_cnt) begin
                win_bytes <= win_acc;
                win_acc   <= good_done ? {21'd0, frame_len} : 32'd0;
            end else if (good_done) begin
                win_acc   <= win_acc + frame_len;
            end

            if (clear) begin
                c_synced <= 1'b0;
                rx_good  <= 32'd0;
                rx_bad   <= 32'd0;
                rx_lost  <= 32'd0;
                rx_seqerr <= 32'd0;
                rx_bytes <= 48'd0;
            end

            if (m_tvalid) begin
                if (m_tlast) begin
                    c_pos <= 11'd0;
                    c_ok  <= 1'b1;
                    if (!clear) begin
                        if (frame_good) begin
                            rx_good  <= rx_good + 32'd1;
                            rx_bytes <= rx_bytes + frame_len;
                            c_synced <= 1'b1;
                            if (!c_synced || !seq_gap[31]) begin
                                if (c_synced)
                                    rx_lost <= rx_lost + seq_gap;
                                c_next <= seq_now + 32'd1;
                            end else begin
                                rx_seqerr <= rx_seqerr + 32'd1;
                            end
                        end else begin
                            // A bad frame takes up one sequence number.
                            rx_bad <= rx_bad + 32'd1;
                            c_next <= c_next + 32'd1;
                        end
                    end
                end else begin
                    c_pos  <= c_pos + 11'd4;
                    c_seq  <= seq_now;
                    c_lenf <= lenf_now;
                    c_ok   <= c_ok && (&lane_ok) && (c_pos == 11'd0 ? m_tsof : !m_tsof);
                end
            end
        end
    end

endmodule
