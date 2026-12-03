`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0

module tb_fmc_sgmii_datapath;
    reg clk = 0;
    always #4 clk = !clk;
    reg rst_n = 0;
    reg corrupt = 0, return_frames = 1;
    wire [7:0] txd;
    wire tx_en, tx_er, loop_done, loop_failed;
    wire [31:0] loop_frames;
    reg [10:0] tx_index = 0;
    always @(posedge clk)
        if (!tx_en) tx_index <= 0;
        else tx_index <= tx_index + 1;
    wire [7:0] rxd = txd ^ ((corrupt && tx_index == 42) ? 8'd1 : 8'd0);

    // Exercise the real emacZero FIFO, MAC framing, FCS and AXIS checker.
    // The serial PCS/PMA and the copper PHY are replaced by a GMII loop.
    zcu106_eth_demo #(.ENABLE_LOOP_TEST(1)) demo (
        .clk(clk), .rst_n(rst_n),
        .gmii_txd(txd), .gmii_tx_en(tx_en), .gmii_tx_er(tx_er),
        .gmii_rxd(rxd), .gmii_rx_dv(tx_en && return_frames), .gmii_rx_er(tx_er),
        .rx_frame(), .tx_frame(),
        .s_axi_awaddr(8'd0), .s_axi_awvalid(1'b0), .s_axi_awready(),
        .s_axi_wdata(32'd0), .s_axi_wstrb(4'd0),
        .s_axi_wvalid(1'b0), .s_axi_wready(), .s_axi_bresp(), .s_axi_bvalid(), .s_axi_bready(1'b1),
        .s_axi_araddr(8'd0), .s_axi_arvalid(1'b0), .s_axi_arready(),
        .s_axi_rdata(), .s_axi_rresp(), .s_axi_rvalid(), .s_axi_rready(1'b1),
        .blast_frames_clear(1'b0), .blast_frames(),
        .loop_mode(1'b1), .loop_start(1'b1),
        .loop_done(loop_done), .loop_failed(loop_failed), .loop_frames(loop_frames)
    );
    defparam demo.gen_loop.u_test.FRAME_COUNT = 4;
    defparam demo.gen_loop.u_test.TIMEOUT_CYCLES = 10_000;
    defparam demo.gen_loop.u_test.QUIET_CYCLES = 20;

    reg loop_mode = 0, copper_ready = 0, pcs_clk_en = 1, pcs_isolate = 0;
    reg tx_active = 0, rx_active = 0;
    reg [15:0] pcs_status = 0;
    wire enable_tx, enable_rx, traffic_ready, ce_fault;
    fmc_sgmii_link_gate gate (
        .clk(clk), .rst_n(rst_n), .loop_mode(loop_mode), .copper_ready(copper_ready),
        .pcs_status(pcs_status), .pcs_isolate(pcs_isolate), .pcs_clk_en(pcs_clk_en),
        .tx_active(tx_active), .rx_active(rx_active), .enable_tx(enable_tx), .enable_rx(enable_rx),
        .traffic_ready(traffic_ready), .ce_fault(ce_fault)
    );

    task restart;
        begin
            @(negedge clk) rst_n = 0;
            repeat (4) @(negedge clk);
            rst_n = 1;
        end
    endtask

    initial begin
        restart;
        // Copper link with a negotiated 100 Mb/s or half-duplex peer stays closed.
        copper_ready = 1;
        pcs_status = 16'h1483;
        @(negedge clk);
        if (traffic_ready) $fatal(1, "100 Mb/s accepted");
        pcs_status = 16'h0883;
        @(negedge clk);
        if (traffic_ready) $fatal(1, "Half duplex accepted");
        pcs_status = 16'h1883;
        @(negedge clk);
        if (!traffic_ready) $fatal(1, "Gigabit full duplex rejected");
        tx_active = 1;
        rx_active = 1;
        copper_ready = 0;
        @(negedge clk);
        copper_ready = 1;
        @(negedge clk);
        if (enable_tx || enable_rx) $fatal(1, "Gates reopened mid-frame");
        tx_active = 0;
        @(negedge clk);
        if (!enable_tx || enable_rx) $fatal(1, "Gates did not reopen independently");
        rx_active = 0;
        @(negedge clk);
        if (!traffic_ready) $fatal(1, "Link failed to recover");
        tx_active = 1;
        pcs_clk_en = 0;
        @(negedge clk);
        pcs_clk_en = 1;
        tx_active = 0;
        @(negedge clk);
        if (!ce_fault || traffic_ready) $fatal(1, "Loss of CE during a frame was ignored");
        restart;
        copper_ready = 0;
        pcs_status = 16'h0002;
        loop_mode = 1;
        @(negedge clk);
        if (!traffic_ready) $fatal(1, "Forced loopback incorrectly needs copper AN");
        pcs_isolate = 1;
        @(negedge clk);
        if (traffic_ready) $fatal(1, "Isolated PCS was accepted");
        wait (loop_done);
        if (loop_failed || loop_frames != 4) $fatal(1, "Valid frames failed loopback");
        @(negedge clk) corrupt = 1;
        restart;
        wait (loop_done);
        if (!loop_failed || loop_frames != 0) $fatal(1, "Corrupt frame accepted");
        @(negedge clk) return_frames = 0;
        restart;
        wait (loop_done);
        if (!loop_failed || loop_frames != 0) $fatal(1, "Missing frame accepted");
        $display("PASS: SGMII speed/link/CE gate and MAC loopback, corruption and timeout");
        $display("ALL TESTS PASSED");
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "SGMII datapath test timed out");
    end
endmodule
