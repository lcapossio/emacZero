// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// tb_eth_mac_sys_wide.v - eth_mac_sys at the 2.5G byte rate behind a 32-bit
// user port
//
// eth_mac_sys (GMII, GMII_LINE_RATE 2500) runs on one 312.5 MHz clock: system
// clock and both GMII clocks, as on a 2500BASE-X PCS/PMA userclk2. Its AXIS
// ports go through axis_wide_cdc to a 32-bit user port on 125 MHz. The GMII
// TX pins are looped to RX.
//   1. 40 back-to-back 1514-byte frames from the user port: the wire carries
//      one every 1538 byte times (frame, FCS, preamble, 12-byte gap) =
//      4921.6 ns, i.e. full 2.5G line rate.
//   2. The same with 60-byte frames: one every 84 byte times = 268.8 ns.
//   3. 200 frames of random length (60..1514) with random stalls on both
//      user ports.
// Every frame must come back on the user RX port exactly, in order, with
// tsof on its first beat and no terror.
// Verilog 2001
// =============================================================================
`timescale 1ns / 1ps

module tb_eth_mac_sys_wide;

    localparam N = 4;

    reg mclk = 1'b0, uclk = 1'b0;
    always #1.6 mclk = ~mclk;              // 312.5 MHz
    always #4   uclk = ~uclk;              // 125 MHz
    reg rst_n = 1'b0;

    // ---- user port ----
    reg  [8*N-1:0] s_tdata = 0;
    reg  [N-1:0]   s_tkeep = 0;
    reg            s_tvalid = 0, s_tlast = 0;
    wire           s_tready;
    wire [8*N-1:0] m_tdata;
    wire [N-1:0]   m_tkeep;
    wire           m_tvalid, m_tlast, m_terror, m_tsof;
    reg            m_tready = 1'b1;

    // ---- MAC byte ports ----
    wire [7:0] mtx_tdata, mrx_tdata;
    wire       mtx_tvalid, mtx_tready, mtx_tlast;
    wire       mrx_tvalid, mrx_tready, mrx_tlast, mrx_terror, mrx_tsof;

    axis_wide_cdc #(.USER_BYTES(N)) u_wide (
        .user_clk      (uclk),
        .user_rst_n    (rst_n),
        .mac_clk       (mclk),
        .mac_rst_n     (rst_n),
        .s_axis_tdata  (s_tdata),
        .s_axis_tkeep  (s_tkeep),
        .s_axis_tvalid (s_tvalid),
        .s_axis_tready (s_tready),
        .s_axis_tlast  (s_tlast),
        .m_axis_tdata  (m_tdata),
        .m_axis_tkeep  (m_tkeep),
        .m_axis_tvalid (m_tvalid),
        .m_axis_tready (m_tready),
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

    wire [7:0] gmii_txd;
    wire       gmii_tx_en, gmii_tx_er, gmii_txc;
    reg  [7:0] gmii_rxd = 8'd0;
    reg        gmii_rx_dv = 1'b0, gmii_rx_er = 1'b0;
    always @(posedge mclk) begin
        gmii_rxd   <= gmii_txd;
        gmii_rx_dv <= gmii_tx_en;
        gmii_rx_er <= gmii_tx_er;
    end

    eth_mac_sys #(
        .PHY_INTERFACE  ("GMII"),
        .MAX_FRAME      (1518),
        .GMII_LINE_RATE (2500),
        .CLK_FREQ_HZ    (312_500_000),
        .TXRX_EN_AT_RESET(1)             // no CSR writes: TX/RX run from reset
    ) uut (
        .clk            (mclk),
        .rst_n          (rst_n),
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
        .clk_125        (mclk),
        .clk_125_90     (mclk),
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
        .phy_gmii_txc   (gmii_txc),
        .phy_gmii_rx_clk(mclk),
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

    // ---- frames: broadcast, EtherType 0x88B5, sequenced payload ----
    function [7:0] fbyte;
        input integer f, i;
        begin
            if (i < 6)       fbyte = 8'hFF;
            else if (i < 11) fbyte = (i == 6) ? 8'h02 : 8'h00;
            else if (i == 11) fbyte = 8'h09;
            else if (i == 12) fbyte = 8'h88;
            else if (i == 13) fbyte = 8'hB5;
            else if (i == 14) fbyte = f[7:0];
            else if (i == 15) fbyte = f[15:8];
            else             fbyte = (f * 37 + i * 11 + (i >> 8)) & 8'hFF;
        end
    endfunction

    integer flen [0:1023];
    reg stall = 1'b0;

    integer pass_cnt = 0, fail_cnt = 0;
    task check;
        input [511:0] name;
        input         cond;
        begin
            if (cond) begin
                $display("PASS: %0s", name);
                pass_cnt = pass_cnt + 1;
            end else begin
                $display("FAIL: %0s", name);
                fail_cnt = fail_cnt + 1;
            end
        end
    endtask

    // ---- user TX driver ----
    integer tx_frame = 0;
    task send_frame;
        input integer f, len;
        integer i, b;
        begin
            i = 0;
            while (i < len) begin
                @(negedge uclk);
                if (!stall || ($random & 3) != 0) begin
                    for (b = 0; b < N; b = b + 1)
                        s_tdata[8*b +: 8] = (i + b < len) ? fbyte(f, i + b) : 8'h00;
                    s_tlast  = (i + N >= len);
                    s_tkeep  = s_tlast ? ((1 << (len - i)) - 1) : {N{1'b1}};
                    s_tvalid = 1'b1;
                    @(posedge uclk);
                    while (!s_tready) @(posedge uclk);
                    i = i + N;
                    #0.1;
                    s_tvalid = 1'b0;
                end
            end
        end
    endtask

    // ---- user RX monitor ----
    integer rx_frame = 0, rx_pos = 0, errs = 0, b2;
    always @(posedge uclk) m_tready <= !stall || ($random & 3) != 0;
    always @(posedge uclk) begin
        if (m_tvalid && m_tready) begin
            if (m_tsof != (rx_pos == 0) || m_terror) begin
                errs = errs + 1;
                $display("  frame %0d pos %0d: tsof %b terror %b", rx_frame, rx_pos, m_tsof, m_terror);
            end
            for (b2 = 0; b2 < N; b2 = b2 + 1)
                if (m_tkeep[b2] && m_tdata[8*b2 +: 8] != fbyte(rx_frame, rx_pos + b2)) begin
                    errs = errs + 1;
                    if (errs < 10)
                        $display("  frame %0d byte %0d: got %h exp %h", rx_frame, rx_pos + b2,
                                 m_tdata[8*b2 +: 8], fbyte(rx_frame, rx_pos + b2));
                end
            if (m_tlast) begin
                if (rx_pos + 1 + (m_tkeep[3] ? 3 : m_tkeep[2] ? 2 : m_tkeep[1] ? 1 : 0)
                        != flen[rx_frame]) begin
                    errs = errs + 1;
                    $display("  frame %0d: length mismatch", rx_frame);
                end
                rx_frame = rx_frame + 1;
                rx_pos   = 0;
            end else begin
                rx_pos = rx_pos + N;
            end
        end
    end

    // ---- wire: start time of every frame ----
    reg        tx_en_d = 1'b0;
    integer    wire_n = 0;
    real       wire_t [0:1023];
    always @(posedge mclk) begin
        tx_en_d <= gmii_tx_en;
        if (gmii_tx_en && !tx_en_d) begin
            wire_t[wire_n] = $realtime;
            wire_n = wire_n + 1;
        end
    end

    task wait_rx;
        input integer target;
        integer guard;
        begin
            guard = 0;
            while (rx_frame < target && guard < 2_000_000) begin
                @(posedge uclk);
                guard = guard + 1;
            end
        end
    endtask

    integer f, w0, n0;
    real    period;
    initial begin
        repeat (20) @(posedge uclk);
        rst_n = 1'b1;
        repeat (50) @(posedge uclk);

        // ---- 1. 1514-byte frames back to back ----
        w0 = wire_n; n0 = tx_frame;
        for (f = 0; f < 40; f = f + 1) begin
            flen[tx_frame] = 1514;
            send_frame(tx_frame, 1514);
            tx_frame = tx_frame + 1;
        end
        wait_rx(tx_frame);
        period = (wire_t[w0 + 35] - wire_t[w0 + 5]) / 30.0;
        $display("  1514-byte frames: one every %0.1f ns on the wire (line rate 4921.6)", period);
        check("1514-byte frames at 2.5G line rate (within 0.5%)",
              period > 4921.6 * 0.995 && period < 4921.6 * 1.005);
        check("1514-byte frames: all received exactly", rx_frame == tx_frame && errs == 0);

        // ---- 2. 60-byte frames back to back ----
        w0 = wire_n;
        for (f = 0; f < 100; f = f + 1) begin
            flen[tx_frame] = 60;
            send_frame(tx_frame, 60);
            tx_frame = tx_frame + 1;
        end
        wait_rx(tx_frame);
        period = (wire_t[w0 + 90] - wire_t[w0 + 10]) / 80.0;
        $display("  60-byte frames: one every %0.1f ns on the wire (line rate 268.8)", period);
        check("60-byte frames at 2.5G line rate (within 0.5%)",
              period > 268.8 * 0.995 && period < 268.8 * 1.005);
        check("60-byte frames: all received exactly", rx_frame == tx_frame && errs == 0);

        // ---- 3. random lengths, random stalls ----
        stall = 1'b1;
        for (f = 0; f < 200; f = f + 1) begin
            flen[tx_frame] = 60 + ({$random} % 1455);
            send_frame(tx_frame, flen[tx_frame]);
            tx_frame = tx_frame + 1;
        end
        wait_rx(tx_frame);
        check("random lengths with stalls: all received exactly, in order",
              rx_frame == tx_frame && errs == 0);

        if (fail_cnt == 0) begin
            $display("PASS: %0d tests passed", pass_cnt);
            $display("ALL TESTS PASSED");
        end else begin
            $display("FAIL: %0d passed, %0d failed", pass_cnt, fail_cnt);
        end
        $finish;
    end

    initial begin
        #10_000_000;
        $display("FAIL: timeout (tx %0d, rx %0d)", tx_frame, rx_frame);
        $finish;
    end

endmodule
