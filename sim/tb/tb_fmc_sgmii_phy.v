`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0

module tb_fmc_sgmii_phy;
    reg clk = 0;
    always #5 clk = !clk;
    reg rst_n = 0, power_good = 0, loop_request = 0;
    reg link_up = 0, wrong_id = 0;
    wire phy_reset_n, configured, copper_ready, fault, loop_mode;
    wire mdc, mdio_o, mdio_oe;
    wire phy_data;
    wire [15:0] phy_id1, phy_id2;

    fmc_sgmii_phy #(
        .CLK_HZ(1_000_000), .RESET_CYCLES(20), .POLL_CYCLES(40), .MDIO_TIMEOUT_CYCLES(500)
    ) dut (
        .clk(clk), .rst_n(rst_n), .power_good(power_good), .loop_request(loop_request),
        .loop_mode(loop_mode), .phy_reset_n(phy_reset_n), .configured(configured),
        .copper_ready(copper_ready), .fault(fault), .mdc(mdc),
        .mdio_i(mdio_oe ? mdio_o : phy_data), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
        .phy_id1(phy_id1), .phy_id2(phy_id2), .phy_status(), .basic_status(), .last_read(), .step()
    );

    fmc_sgmii_phy_model phy (
        .mdc(mdc), .mdio_o(mdio_o), .mdio_oe(mdio_oe), .phy_reset_n(phy_reset_n),
        .link_up(link_up), .wrong_id(wrong_id), .phy_data(phy_data)
    );

    initial begin
        repeat (5) @(negedge clk);
        rst_n = 1;
        repeat (30) @(negedge clk);
        if (phy_reset_n || configured) $fatal(1, "PHY released without both rails");
        power_good = 1;
        wait (configured);
        if (loop_mode || copper_ready || phy.basic_control != 16'h1140 || phy.cfg4 != 16'h0021 ||
            phy.sgmii_control || phy.advertisement != 1 || phy.gigabit_advertisement != 16'h0200 ||
            phy_id1 != 16'h2000 || phy_id2 != 16'ha231 || !phy.phy_control[11] ||
            !phy.cfg2[7] || phy.cfg2[9] || phy.bist_control)
            $fatal(1, "Wrong switch-mode configuration");
        @(negedge clk) link_up = 1;
        wait (copper_ready);
        @(negedge clk) link_up = 0;
        wait (!copper_ready);
        @(negedge clk) loop_request = 1;
        wait (!configured);
        wait (configured);
        if (!loop_mode || copper_ready || phy.bist_control != 4 || fault)
            $fatal(1, "Wrong loop-mode configuration");
        // Switch modes during the poll idle interval, with no MDIO frame active.
        wait (dut.u_control.state == 5);
        @(negedge clk) loop_request = 0;
        wait (!configured);
        wait (configured);
        if (loop_mode || phy.bist_control || !phy.cfg2[7] || phy.phy_control[6:5] != 3 || !phy.basic_control[12])
            $fatal(1, "Switch mode not restored");
        wait (dut.u_control.state == 5);
        @(negedge clk) power_good = 0;
        wait (!phy_reset_n);
        if (configured || copper_ready) $fatal(1, "Power loss left PHY enabled");
        repeat (10) @(negedge clk);
        wrong_id = 1;
        power_good = 1;
        wait (fault);
        if (configured || copper_ready) $fatal(1, "Missing PHY accepted");
        $display("PASS: FMC PHY setup, link poll, digital loopback, restore and missing PHY");
        $display("ALL TESTS PASSED");
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "FMC PHY test timed out");
    end
endmodule
