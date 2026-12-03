`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0

module tb_fmc_sgmii_phy;
    reg clk = 0;
    always #5 clk = !clk;
    reg rst_n = 0, power_good = 0, loop_request = 0;
    reg link_up = 0, wrong_id = 0;
    wire phy_reset_n, configured, copper_ready, fault, loop_mode;
    wire mdc, mdio_o, mdio_oe;
    reg phy_data = 1;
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

    reg [15:0] basic_control, phy_control, cfg2, cfg4, sgmii_control;
    reg [15:0] advertisement, gigabit_advertisement, loop_control, bist_control;
    reg [15:0] mmd_address;
    reg mmd_data_mode, digital_restart;
    always @(posedge phy_reset_n) begin
        basic_control = 16'h1140;
        phy_control = 16'h0060;
        cfg2 = 16'h2bc7;
        cfg4 = 16'h0020;
        sgmii_control = 16'h4000;
        advertisement = 16'h0de1;
        gigabit_advertisement = 16'h0300;
        loop_control = 16'he721;
        bist_control = 0;
        digital_restart = 0;
        mmd_data_mode = 0;
    end

    reg [11:0] command;
    reg [4:0] address;
    reg [15:0] data;
    integer bit_index;
    always @(posedge mdc) begin
        if (phy_reset_n && mdio_oe && !mdio_o) begin
            // The only zero while waiting for a command is the first ST bit.
            @(posedge mdc);
            if (!mdio_o) $fatal(1, "Invalid Clause 22 start");
            for (bit_index = 11; bit_index >= 0; bit_index = bit_index - 1) begin
                @(posedge mdc);
                command[bit_index] = mdio_o;
            end
            if (command[9:5] != 1) $fatal(1, "Wrong FMC PHY address");
            address = command[4:0];
            case (command[11:10])
                2'b01: begin
                    @(posedge mdc);
                    @(posedge mdc);
                    for (bit_index = 15; bit_index >= 0; bit_index = bit_index - 1) begin
                        @(posedge mdc);
                        data[bit_index] = mdio_o;
                    end
                    case (address)
                        0: basic_control = data & 16'hfdff;
                        4: advertisement = data;
                        9: gigabit_advertisement = data;
                        'h0d: begin
                            if (data[4:0] != 5'h1f) $fatal(1, "Wrong MMD device");
                            mmd_data_mode = data[14];
                        end
                        'h0e: if (!mmd_data_mode) mmd_address = data;
                              else case (mmd_address)
                                  'h0031: cfg4 = data;
                                  'h00d3: sgmii_control = data;
                                  'h00fe: loop_control = data;
                                  default: $fatal(1, "Unexpected MMD write");
                              endcase
                        'h10: phy_control = data;
                        'h14: cfg2 = data;
                        'h16: begin
                            if (data == 4 && (!digital_restart || basic_control != 16'h0140 ||
                                phy_control[6:5] != 0 || cfg2[7]))
                                $fatal(1, "Digital loop enabled before preconditions");
                            bist_control = data;
                        end
                        'h1f: begin
                            if (data != 16'h4000 || loop_control != 16'he720)
                                $fatal(1, "Wrong restart order or control value");
                            digital_restart = 1;
                        end
                        default: $fatal(1, "Unexpected Clause 22 write");
                    endcase
                end
                2'b10: begin
                    case (address)
                        0: data = basic_control;
                        1: data = link_up ? 16'h796d : 16'h7949;
                        2: data = wrong_id ? 16'hffff : 16'h2000;
                        3: data = 16'ha231;
                        4: data = advertisement;
                        9: data = gigabit_advertisement;
                        'h0e: case (mmd_address)
                            'h0031: data = cfg4;
                            'h00d3: data = sgmii_control;
                            'h00fe: data = loop_control;
                            default: $fatal(1, "Unexpected MMD read");
                        endcase
                        'h10: data = phy_control;
                        'h11: data = link_up ? 16'hac00 : 16'h0000;
                        'h14: data = cfg2;
                        'h16: data = bist_control;
                        'h1f: data = 0;
                        default: $fatal(1, "Unexpected Clause 22 read");
                    endcase
                    @(negedge mdc); // TA1 is undriven
                    @(negedge mdc) phy_data = 0;
                    for (bit_index = 15; bit_index >= 0; bit_index = bit_index - 1)
                        @(negedge mdc) phy_data = data[bit_index];
                    @(negedge mdc) phy_data = 1;
                end
                default: $fatal(1, "Invalid Clause 22 opcode");
            endcase
        end
    end

    initial begin
        repeat (5) @(negedge clk);
        rst_n = 1;
        repeat (30) @(negedge clk);
        if (phy_reset_n || configured) $fatal(1, "PHY released without both rails");
        power_good = 1;
        wait (configured);
        if (loop_mode || copper_ready || basic_control != 16'h1140 || cfg4 != 16'h0021 ||
            sgmii_control || advertisement != 1 || gigabit_advertisement != 16'h0200 ||
            phy_id1 != 16'h2000 || phy_id2 != 16'ha231 || !phy_control[11] ||
            !cfg2[7] || cfg2[9] || bist_control)
            $fatal(1, "Wrong switch-mode configuration");
        @(negedge clk) link_up = 1;
        wait (copper_ready);
        @(negedge clk) link_up = 0;
        wait (!copper_ready);
        @(negedge clk) loop_request = 1;
        wait (!configured);
        wait (configured);
        if (!loop_mode || copper_ready || bist_control != 4 || fault)
            $fatal(1, "Wrong loop-mode configuration");
        // Switch modes during the poll idle interval, with no MDIO frame active.
        wait (dut.state == 5);
        @(negedge clk) loop_request = 0;
        wait (!configured);
        wait (configured);
        if (loop_mode || bist_control || !cfg2[7] || phy_control[6:5] != 3 || !basic_control[12])
            $fatal(1, "Switch mode not restored");
        wait (dut.state == 5);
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
