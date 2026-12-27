// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// tb_eth_pause_speed.v - eth_pause hold-off per speed code
//
// One received PAUSE of QUANTA quanta is signalled once per cfg_speed code on
// the eth_pause_rx event interface (quanta, then a toggle), with PAUSE RX
// enabled and the TX wire idle. tx_paused must stay high for QUANTA ticks of
// that speed's divider. Speed code 11 can
// reach eth_pause on RGMII, where the CSR field passes through; gmii_cdc paces
// 11 at full rate (one byte per media clock), so eth_pause must time it with
// the TICK_DIV_1G divider, not the 10M one.
// Small dividers keep the run short; the hold-off is checked to within one
// tick.
// Verilog 2001
// =============================================================================
`timescale 1ns / 1ps

module tb_eth_pause_speed;

    localparam [15:0] DIV_1G   = 16'd8;
    localparam [15:0] DIV_100M = 16'd20;
    localparam [15:0] DIV_10M  = 16'd50;
    localparam [15:0] QUANTA   = 16'd10;

    reg clk = 1'b0;
    always #5 clk = ~clk;

    reg        rst_n = 1'b0;
    reg  [1:0] cfg_speed = 2'b00;
    reg        rx_tgl = 1'b0;
    wire       tx_paused;
    wire [31:0] rx_cnt;

    eth_pause #(
        .TICK_DIV_1G   (DIV_1G),
        .TICK_DIV_100M (DIV_100M),
        .TICK_DIV_10M  (DIV_10M)
    ) dut (
        .clk                 (clk),
        .rst_n               (rst_n),
        .our_mac             (48'h02_00_00_00_00_01),
        .cfg_speed           (cfg_speed),
        .cfg_pause_rx_en     (1'b1),
        .cfg_pause_tx_send   (1'b0),
        .cfg_pause_tx_quanta (16'd0),
        .rx_level            (12'd0),
        .cfg_auto_en         (1'b0),
        .cfg_auto_xoff       (20'd0),
        .cfg_auto_xon        (20'd0),
        .cfg_auto_refresh    (16'd0),
        .auto_active         (),
        .auto_cfg_err        (),
        .tx_pending          (),
        .rx_pause_tgl        (rx_tgl),
        .rx_pause_quanta     (QUANTA),
        .tx_wire_busy        (1'b0),
        .tx_wire_data_busy   (1'b0),
        .tx_paused           (tx_paused),
        .pause_tdata         (),
        .pause_tvalid        (),
        .pause_tready        (1'b1),
        .pause_tlast         (),
        .stat_clr            (1'b0),
        .pause_rx_cnt        (rx_cnt),
        .pause_tx_cnt        ()
    );

    // One valid PAUSE frame, as eth_pause_rx reports it
    task send_pause;
        begin
            @(negedge clk);
            rx_tgl = ~rx_tgl;
        end
    endtask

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

    // Hold-off in clk cycles for one speed code
    task measure;
        input  [1:0]   spd;
        output integer cycles;
        integer guard;
        begin
            cfg_speed = spd;
            send_pause;
            guard = 0;
            while (!tx_paused && guard < 100) begin
                @(posedge clk);
                guard = guard + 1;
            end
            cycles = 0;
            while (tx_paused && cycles < 100_000) begin
                @(posedge clk);
                cycles = cycles + 1;
            end
            repeat (20) @(posedge clk);
        end
    endtask

    integer n00, n01, n10, n11;
    initial begin
        repeat (5) @(posedge clk);
        rst_n = 1'b1;
        repeat (5) @(posedge clk);

        measure(2'b00, n00);
        measure(2'b01, n01);
        measure(2'b10, n10);
        measure(2'b11, n11);
        $display("  hold-off cycles: 00=%0d 01=%0d 10=%0d 11=%0d (quanta %0d)",
                 n00, n01, n10, n11, QUANTA);

        check("four PAUSE frames counted", rx_cnt == 4);
        check("speed 00: QUANTA x TICK_DIV_1G",
              n00 > (QUANTA - 1) * DIV_1G && n00 <= QUANTA * DIV_1G + 1);
        check("speed 01: QUANTA x TICK_DIV_100M",
              n01 > (QUANTA - 1) * DIV_100M && n01 <= QUANTA * DIV_100M + 1);
        check("speed 10: QUANTA x TICK_DIV_10M",
              n10 > (QUANTA - 1) * DIV_10M && n10 <= QUANTA * DIV_10M + 1);
        check("speed 11 (full rate): QUANTA x TICK_DIV_1G, as gmii_cdc paces it",
              n11 > (QUANTA - 1) * DIV_1G && n11 <= QUANTA * DIV_1G + 1);

        if (fail_cnt == 0) begin
            $display("PASS: %0d tests passed", pass_cnt);
            $display("ALL TESTS PASSED");
        end else begin
            $display("FAIL: %0d passed, %0d failed", pass_cnt, fail_cnt);
        end
        $finish;
    end

    initial begin
        #5_000_000;
        $display("FAIL: timeout");
        $finish;
    end

endmodule
