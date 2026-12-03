`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0

module tb_fmc_rgmii_datapath;
    reg clk = 0;
    always #4 clk = !clk;
    reg rst_n = 0;
    reg corrupt = 0, return_clock = 1;
    wire [3:0] txd;
    wire tx_ctl, txc, done, failed;
    wire [31:0] frames;
    reg [10:0] index;
    always @(posedge clk or negedge rst_n)
        if (!rst_n || !tx_ctl) index <= 0;
        else index <= index + 1;

    // Logical PHY loopback through the real emacZero DDR I/O and RX FIFO.
    // The FPGA forwards edge-aligned TXC. Model the PHY returning a
    // center-aligned bus after its internal sampling and RXC delays.
    wire [3:0] rxd;
    wire rx_ctl, rxc;
    assign #1 rxd = txd ^ ((corrupt && index == 42) ? 4'b0001 : 4'b0000);
    assign #1 rx_ctl = tx_ctl;
    assign #3 rxc = txc && return_clock;

    zcu106_eth_demo #(.ENABLE_LOOP_TEST(1), .PHY_INTERFACE("RGMII")) demo (
        .clk(clk), .rst_n(rst_n),
        .gmii_txd(), .gmii_tx_en(), .gmii_tx_er(),
        .gmii_rxd(8'd0), .gmii_rx_dv(1'b0), .gmii_rx_er(1'b0),
        .clk_125_90(clk), .rgmii_rxd(rxd), .rgmii_rx_ctl(rx_ctl), .rgmii_rxc(rxc),
        .rgmii_txd(txd), .rgmii_tx_ctl(tx_ctl), .rgmii_txc(txc),
        .rx_frame(), .tx_frame(),
        .s_axi_awaddr(8'd0), .s_axi_awvalid(1'b0), .s_axi_awready(),
        .s_axi_wdata(32'd0), .s_axi_wstrb(4'd0),
        .s_axi_wvalid(1'b0), .s_axi_wready(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1),
        .s_axi_araddr(8'd0), .s_axi_arvalid(1'b0), .s_axi_arready(),
        .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(), .s_axi_rready(1'b1),
        .blast_frames_clear(1'b0), .blast_frames(),
        .loop_mode(1'b1), .loop_start(1'b1),
        .loop_done(done), .loop_failed(failed), .loop_frames(frames)
    );
    defparam demo.gen_loop.u_test.FRAME_COUNT = 4;
    defparam demo.gen_loop.u_test.TIMEOUT_CYCLES = 10_000;
    defparam demo.gen_loop.u_test.QUIET_CYCLES = 20;

    task restart;
        begin
            @(negedge clk) rst_n = 0;
            repeat (5) @(negedge clk);
            rst_n = 1;
        end
    endtask

    initial begin
        restart;
        wait (done);
        if (failed || frames != 4) $fatal(1, "Valid RGMII frames failed");
        @(negedge clk) corrupt = 1;
        restart;
        wait (done);
        if (!failed || frames != 0) $fatal(1, "Corrupt RGMII frame accepted");
        @(negedge clk);
        corrupt = 0;
        return_clock = 0;
        restart;
        wait (done);
        if (!failed || frames != 0) $fatal(1, "RGMII loop passed with no RX clock");
        @(negedge clk) return_clock = 1;
        restart;
        wait (done);
        if (failed || frames != 4) $fatal(1, "RGMII RX did not recover after reset");
        $display("PASS: RGMII DDR/FCS loopback, corrupt frame and stopped RXC recovery");
        $display("ALL TESTS PASSED");
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "RGMII datapath test timed out");
    end
endmodule
