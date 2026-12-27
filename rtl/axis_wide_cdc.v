// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// axis_wide_cdc.v - Wide AXI4-Stream user port for eth_mac_sys
//
// Puts a USER_BYTES-wide AXIS port on a user clock in front of the MAC's
// byte-wide AXIS ports on the MAC clock, so the MAC can run at the line byte
// rate (312.5 MHz at 2.5G) while the user logic runs slower and wider (for
// example 32 bits at 125 MHz: 4 Gb/s each way).
//
//   TX: s_axis_* (user_clk, USER_BYTES) -> async FIFO -> unpack -> tx_* (mac_clk, 8)
//   RX: rx_* (mac_clk, 8) -> pack -> async FIFO -> m_axis_* (user_clk, USER_BYTES)
//
// Lane order: frame byte n is in lane n % USER_BYTES (lane 0 = tdata[7:0]).
// Every beat but the last carries USER_BYTES bytes; tkeep is used only on the
// tlast beat, where it must be contiguous from lane 0 (1, 3, 7, F for 4
// bytes). On that beat the bytes up to the highest set tkeep bit are sent; a
// tkeep of 0 sends lane 0 alone. On RX, tkeep is all ones except on the
// tlast beat, lanes past the last byte are 0, m_axis_tsof is set on the first
// beat of a frame and m_axis_terror on the last (as eth_mac_sys sets them on
// its byte port).
//
// The packing and unpacking run on the MAC clock and are one byte per clock;
// the FIFOs cross USER_BYTES-wide words, so the user side needs a clock of at
// least the MAC byte rate / USER_BYTES to keep up. The TX byte output is
// registered.
//
// Depth: eth_mac_sys's GMII transmitter is cut-through. Once a frame starts it
// needs a byte every MAC clock, and a gap aborts the frame (tx_er). The TX FIFO
// has to cover the pointer synchronizers' round trip (two user clocks for a
// freed word to show as space, two MAC clocks for its refill to show as data)
// on top of the clock ratio, so a user clock just above the minimum or a
// shallow FIFO can underrun mid-frame. Verified: the default
// FIFO_ADDR_WIDTH = 5 with USER_BYTES = 4 at 125 MHz against 312.5 MHz,
// back-to-back frames, no TX checksum offload (ETH-MAC-SYS-WIDE-2G5). Other
// depths and ratios are not; a MAC with TX_CSUM_OFFLOAD = 1 buffers whole
// frames before sending and does not underrun.
//
// Reset: assert user_rst_n and mac_rst_n together (their releases may
// differ). Each FIFO resets its write and read pointers on their own sides,
// so resetting one side alone leaves the other pointer where it was, and the
// FIFO can replay words already sent or lose words not yet read.
// Verilog 2001
// =============================================================================

module axis_wide_cdc #(
    parameter USER_BYTES = 4,           // user port width in bytes, >= 2
    parameter FIFO_ADDR_WIDTH = 5,      // words per FIFO = 2^FIFO_ADDR_WIDTH
    parameter FIFO_RAM_STYLE = "DISTRIBUTED"
)(
    input  wire                      user_clk,
    input  wire                      user_rst_n,
    input  wire                      mac_clk,
    input  wire                      mac_rst_n,

    // ---- User TX in (user_clk) ----
    input  wire [8*USER_BYTES-1:0]   s_axis_tdata,
    input  wire [USER_BYTES-1:0]     s_axis_tkeep,
    input  wire                      s_axis_tvalid,
    output wire                      s_axis_tready,
    input  wire                      s_axis_tlast,

    // ---- User RX out (user_clk) ----
    output wire [8*USER_BYTES-1:0]   m_axis_tdata,
    output wire [USER_BYTES-1:0]     m_axis_tkeep,
    output wire                      m_axis_tvalid,
    input  wire                      m_axis_tready,
    output wire                      m_axis_tlast,
    output wire                      m_axis_terror,
    output wire                      m_axis_tsof,

    // ---- MAC TX byte port (mac_clk): to eth_mac_sys s_axis_* ----
    output reg  [7:0]                tx_tdata,
    output reg                       tx_tvalid,
    input  wire                      tx_tready,
    output reg                       tx_tlast,

    // ---- MAC RX byte port (mac_clk): from eth_mac_sys m_axis_* ----
    input  wire [7:0]                rx_tdata,
    input  wire                      rx_tvalid,
    output wire                      rx_tready,
    input  wire                      rx_tlast,
    input  wire                      rx_terror,
    input  wire                      rx_tsof
);

    localparam N  = USER_BYTES;
    localparam IW = (N > 2) ? $clog2(N) : 1;   // lane index width
    localparam DW = 8 * N;
    localparam [IW-1:0] LAST_LANE = N - 1;

    generate
        if (N < 2) begin : gen_width_check
            EMACZERO_CONFIG_ERROR_axis_wide_cdc_USER_BYTES_must_be_at_least_2
                u_bad_width ();
        end
    endgenerate

    // =========================================================================
    // TX: user words -> async FIFO -> bytes on mac_clk
    // =========================================================================
    // FIFO word: {last, keep, data}
    wire [DW+N:0] txf_rd_data;
    wire          txf_empty;
    wire          txf_full;
    wire          txf_rd_en;

    assign s_axis_tready = !txf_full;

    async_fifo #(
        .DATA_WIDTH (DW + N + 1),
        .ADDR_WIDTH (FIFO_ADDR_WIDTH),
        .RAM_STYLE  (FIFO_RAM_STYLE)
    ) u_tx_fifo (
        .wr_clk        (user_clk),
        .wr_rst_n      (user_rst_n),
        .wr_data       ({s_axis_tlast, s_axis_tkeep, s_axis_tdata}),
        .wr_en         (s_axis_tvalid && !txf_full),
        .wr_full       (txf_full),
        .wr_data_count (),
        .rd_clk        (mac_clk),
        .rd_rst_n      (mac_rst_n),
        .rd_data       (txf_rd_data),
        .rd_en         (txf_rd_en),
        .rd_empty      (txf_empty)
    );

    wire [DW-1:0] txh_data = txf_rd_data[DW-1:0];
    wire [N-1:0]  txh_keep = txf_rd_data[DW+N-1:DW];
    wire          txh_last = txf_rd_data[DW+N];

    // Index of the head word's last byte: N-1, or the highest set tkeep bit
    // on a tlast word (0 when tkeep is 0).
    reg [IW-1:0] txh_last_idx;
    integer k;
    always @(*) begin
        txh_last_idx = LAST_LANE;
        if (txh_last) begin
            txh_last_idx = {IW{1'b0}};
            for (k = 1; k < N; k = k + 1)
                if (txh_keep[k]) txh_last_idx = k[IW-1:0];
        end
    end

    reg [IW-1:0] tx_idx;
    wire tx_load     = !tx_tvalid || tx_tready;
    wire tx_word_end = (tx_idx == txh_last_idx);
    assign txf_rd_en = tx_load && !txf_empty && tx_word_end;

    always @(posedge mac_clk or negedge mac_rst_n) begin
        if (!mac_rst_n) begin
            tx_idx    <= {IW{1'b0}};
            tx_tvalid <= 1'b0;
            tx_tdata  <= 8'd0;
            tx_tlast  <= 1'b0;
        end else if (tx_load) begin
            tx_tvalid <= !txf_empty;
            if (!txf_empty) begin
                tx_tdata <= txh_data[8*tx_idx +: 8];
                tx_tlast <= txh_last && tx_word_end;
                tx_idx   <= tx_word_end ? {IW{1'b0}} : tx_idx + 1'b1;
            end
        end
    end

    // =========================================================================
    // RX: bytes on mac_clk -> pack -> async FIFO -> user words
    // =========================================================================
    // FIFO word: {sof, err, last, keep, data}
    wire          rxf_full;
    wire          rxf_empty;
    wire [DW+N+2:0] rxf_rd_data;

    reg  [IW-1:0] rx_idx;
    reg  [DW-1:0] rx_acc;         // bytes 0..rx_idx-1 of the current word
    reg           rx_sof;         // current word is a frame's first

    assign rx_tready = !rxf_full;
    wire rx_take     = rx_tvalid && !rxf_full;
    wire rx_word_end = rx_tlast || (rx_idx == LAST_LANE);

    // Word written on its last byte: earlier lanes from rx_acc, this byte in
    // lane rx_idx, later lanes 0.
    reg [DW-1:0] rx_word;
    reg [N-1:0]  rx_keep;
    integer j;
    always @(*) begin
        for (j = 0; j < N; j = j + 1) begin
            if (j < rx_idx) begin
                rx_word[8*j +: 8] = rx_acc[8*j +: 8];
                rx_keep[j]        = 1'b1;
            end else if (j == rx_idx) begin
                rx_word[8*j +: 8] = rx_tdata;
                rx_keep[j]        = 1'b1;
            end else begin
                rx_word[8*j +: 8] = 8'd0;
                rx_keep[j]        = 1'b0;
            end
        end
    end
    wire rx_word_sof = (rx_idx == 0) ? rx_tsof : rx_sof;

    always @(posedge mac_clk or negedge mac_rst_n) begin
        if (!mac_rst_n) begin
            rx_idx <= {IW{1'b0}};
            rx_acc <= {DW{1'b0}};
            rx_sof <= 1'b0;
        end else if (rx_take) begin
            rx_acc[8*rx_idx +: 8] <= rx_tdata;
            if (rx_idx == 0) rx_sof <= rx_tsof;
            rx_idx <= rx_word_end ? {IW{1'b0}} : rx_idx + 1'b1;
        end
    end

    async_fifo #(
        .DATA_WIDTH (DW + N + 3),
        .ADDR_WIDTH (FIFO_ADDR_WIDTH),
        .RAM_STYLE  (FIFO_RAM_STYLE)
    ) u_rx_fifo (
        .wr_clk        (mac_clk),
        .wr_rst_n      (mac_rst_n),
        .wr_data       ({rx_word_sof, rx_terror && rx_tlast, rx_tlast, rx_keep, rx_word}),
        .wr_en         (rx_take && rx_word_end),
        .wr_full       (rxf_full),
        .wr_data_count (),
        .rd_clk        (user_clk),
        .rd_rst_n      (user_rst_n),
        .rd_data       (rxf_rd_data),
        .rd_en         (m_axis_tready && !rxf_empty),
        .rd_empty      (rxf_empty)
    );

    assign m_axis_tvalid = !rxf_empty;
    assign m_axis_tdata  = rxf_rd_data[DW-1:0];
    assign m_axis_tkeep  = rxf_rd_data[DW+N-1:DW];
    assign m_axis_tlast  = rxf_rd_data[DW+N];
    assign m_axis_terror = rxf_rd_data[DW+N+1];
    assign m_axis_tsof   = rxf_rd_data[DW+N+2];

endmodule
