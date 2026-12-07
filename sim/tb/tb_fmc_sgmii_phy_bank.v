`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0

module tb_fmc_sgmii_phy_bank;
    reg clk = 0;
    always #5 clk = !clk;

    reg rst_n = 0, power_good = 0;
    reg [3:0] loop_request = 0, wrong_id = 4'b1000, link_up = 4'hf;
    wire [3:0] phy_reset_n, configured, copper_ready, fault, loop_mode;
    wire [3:0] phy_data, switch_settings, loop_settings;
    wire [63:0] phy_id2;
    wire mdc, mdio_o, mdio_oe;
    wire mdio_i = mdio_oe ? mdio_o : &phy_data;
    wire p0_clock_alive = phy_reset_n[0] && !gen_peer[0].phy.basic_control[11];

    fmc_sgmii_phy_bank #(
        .CLK_HZ(1_000_000), .RESET_CYCLES(20), .POLL_CYCLES(3000),
        .MDIO_TIMEOUT_CYCLES(500)
    ) dut (
        .clk(clk), .rst_n(rst_n), .power_good(power_good), .loop_request(loop_request),
        .loop_mode(loop_mode), .phy_reset_n(phy_reset_n), .configured(configured),
        .copper_ready(copper_ready), .fault(fault), .mdc(mdc), .mdio_i(mdio_i),
        .mdio_o(mdio_o), .mdio_oe(mdio_oe), .phy_id1(), .phy_id2(phy_id2),
        .phy_status(), .basic_status(), .last_read(), .step()
    );

    genvar port;
    generate
        for (port = 0; port < 4; port = port + 1) begin : gen_peer
            localparam [4:0] PHY_ADDR = port == 0 ? 5'h01 : port == 1 ? 5'h03 :
                                        port == 2 ? 5'h0c : 5'h0f;
            fmc_sgmii_phy_model #(.PHY_ADDR(PHY_ADDR)) phy (
                .mdc(mdc), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
                .phy_reset_n(phy_reset_n[port] && (port == 0 || p0_clock_alive)),
                .link_up(link_up[port]),
                .wrong_id(wrong_id[port]), .phy_data(phy_data[port])
            );
            assign switch_settings[port] = phy.basic_control == 16'h1140 &&
                phy.cfg2[7] && phy.phy_control[6:5] == 3 && phy.cfg4 == 16'h0021 &&
                phy.sgmii_control == 0 && phy.bist_control == 0;
            assign loop_settings[port] = phy.basic_control == (port == 0 ? 16'h4140 : 16'h0140) &&
                !phy.cfg2[7] && phy.phy_control[6:5] == 0 && phy.cfg4 == 16'h0021 &&
                phy.sgmii_control == 0 && phy.bist_control == (port == 0 ? 0 : 4);
        end
    endgenerate

    integer first_grants = 0;
    always @(posedge clk)
        if (dut.issue && first_grants < 4) begin
            if (dut.grant != first_grants)
                $fatal(1, "Simultaneous PHY requests were not granted in port order");
            first_grants = first_grants + 1;
        end

    reg check_other_ports = 0;
    reg check_p0_clock = 0;
    always @(negedge p0_clock_alive)
        if (check_p0_clock) $fatal(1, "P0 mode change stopped the shared PHY clock");
    always @(negedge clk)
        if (check_other_ports && ((configured & 4'b1101) !== 4'b1101 ||
                                  (phy_reset_n & 4'b1101) !== 4'b1101 ||
                                  (fault & 4'b1101) !== 0))
            $fatal(1, "P1 reset disrupted another PHY");
    always @(negedge clk)
        if (check_p0_clock && (configured[3:1] !== 3'b111 || copper_ready[3:1] !== 3'b111 ||
                               fault !== 0 || gen_peer[0].phy.digital_restart !== 0))
            $fatal(1, "P0 mode change disrupted another PHY or restarted the clock source");

    task remove_power;
        begin
            // Finish the current serial frame before cutting both rails.
            wait (!dut.busy && !dut.grant_valid);
            @(negedge clk) power_good = 0;
            repeat (5) @(negedge clk);
            if ({configured, phy_reset_n, copper_ready, mdc, mdio_oe} !== 0)
                $fatal(1, "Power loss left PHYs or the MDIO bus enabled");
        end
    endtask

    initial begin
        repeat (5) @(negedge clk);
        rst_n = 1;
        repeat (30) @(negedge clk);
        if ({configured, phy_reset_n, mdio_oe} !== 0)
            $fatal(1, "PHYs released without power");
        power_good = 1;
        wait (copper_ready == 4'b0111 && fault == 4'b1000);
        if (first_grants != 4 || configured !== 4'b0111 || switch_settings[2:0] !== 3'b111)
            $fatal(1, "An absent P3 blocked initialization of other PHYs");

        remove_power;
        wrong_id = 0;
        power_good = 1;
        wait (copper_ready == 4'hf);
        if (configured !== 4'hf || phy_id2 !== 64'ha23f_a23c_a233_a231 || switch_settings !== 4'hf)
            $fatal(1, "PHY read data or writes reached the wrong port");

        // Change P1's mode with a poll in flight. Keep polling the other
        // ports and confirm that P2 can report a cable disconnect meanwhile.
        wait (dut.busy && dut.owner == 1);
        @(negedge clk);
        check_other_ports = 1;
        loop_request[1] = 1;
        link_up[2] = 0;
        wait (!configured[1]);
        wait (configured[1] && copper_ready == 4'b1001);
        if (loop_mode !== 4'b0010 || loop_settings[1] !== 1 || fault !== 0)
            $fatal(1, "P1 loopback reconfiguration did not recover");
        @(negedge clk);
        loop_request[1] = 0;
        link_up[2] = 1;
        wait (copper_ready == 4'hf);
        if (loop_mode !== 0 || switch_settings !== 4'hf)
            $fatal(1, "All ports did not return to switch mode");
        check_other_ports = 0;

        // Keep the three dependent PHYs active across both P0 transitions.
        wait (dut.busy && dut.owner == 0);
        @(negedge clk);
        check_p0_clock = 1;
        loop_request[0] = 1;
        wait (!configured[0]);
        wait (configured[0]);
        if (loop_settings !== 4'b0001 || copper_ready !== 4'b1110)
            $fatal(1, "P0 did not enter reset-free MII loopback");
        @(negedge clk) loop_request[0] = 0;
        wait (!configured[0]);
        wait (copper_ready == 4'hf);
        if (loop_mode !== 0 || switch_settings !== 4'hf)
            $fatal(1, "P0 did not exit MII loopback");
        @(negedge clk) check_p0_clock = 0;
        remove_power;

        $display("PASS: four addressed PHYs, fair grants, fault isolation and independent mode changes");
        $display("ALL TESTS PASSED");
        $finish;
    end

    initial begin
        #5_000_000;
        $fatal(1, "Four-port PHY test timed out (configured=%b fault=%b ready=%b)",
               configured, fault, copper_ready);
    end
endmodule
