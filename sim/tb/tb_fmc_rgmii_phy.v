`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0

module tb_fmc_rgmii_phy;
    reg clk = 0;
    always #5 clk = !clk;
    reg rst_n = 0, loop_request = 0;
    reg [15:0] link_status = 16'h0000;
    reg bad_id = 0, ignore_mac_write = 0, stuck_soft_reset = 0;
    reg phy_data = 1;
    wire mdc, mdio_o, mdio_oe;
    wire phy_reset_n, configured, copper_ready, fault, loop_mode;
    wire [4:0] step;

    fmc_rgmii_phy #(
        .CLK_HZ(1_000_000), .RESET_CYCLES(20), .SETTLE_CYCLES(20),
        .POLL_CYCLES(40), .MDIO_TIMEOUT_CYCLES(500), .SOFT_RESET_TIMEOUT_CYCLES(60)
    ) dut (
        .clk(clk), .rst_n(rst_n), .loop_request(loop_request),
        .loop_mode(loop_mode), .phy_reset_n(phy_reset_n), .configured(configured),
        .copper_ready(copper_ready), .fault(fault),
        .mdc(mdc), .mdio_i(mdio_oe ? mdio_o : phy_data), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
        .phy_id1(), .phy_id2(), .phy_status(), .basic_status(), .last_read(), .step(step)
    );

    reg [15:0] page, mac_settings, active_mac_settings, bmcr, anar, gtcr;
    integer bmsr_reads, soft_reset_reads;
    always @(posedge phy_reset_n) begin
        page = 0;
        mac_settings = 16'h1006;
        active_mac_settings = 16'h1006;
        bmcr = 16'h1140;
        anar = 16'h0de1;
        gtcr = 16'h0300;
        bmsr_reads = 0;
        soft_reset_reads = 0;
    end

    reg [11:0] command;
    reg [4:0] address;
    reg [15:0] data;
    integer bit_index;
    // A transaction on the actual Clause 22 pins, with a page address
    // visible on every page and MAC delay bits applied only by soft reset.
    always @(posedge mdc) if (phy_reset_n && mdio_oe && !mdio_o) begin
        @(posedge mdc);
        if (!mdio_o) $fatal(1, "Bad start bits");
        for (bit_index = 11; bit_index >= 0; bit_index = bit_index - 1) begin
            @(posedge mdc);
            command[bit_index] = mdio_o;
        end
        if (command[9:5] != 0) $fatal(1, "Wrong MDIO address");
        address = command[4:0];
        if (command[11:10] == 2'b01) begin
            @(posedge mdc);
            @(posedge mdc);
            for (bit_index = 15; bit_index >= 0; bit_index = bit_index - 1) begin
                @(posedge mdc);
                data[bit_index] = mdio_o;
            end
            if (address == 22) page = data;
            else if (page == 2 && address == 21) begin
                if (!ignore_mac_write) mac_settings = data;
            end else if (page == 0) begin
                case (address)
                    0: begin
                        if (bmcr[15]) $fatal(1, "Control written before software reset completed");
                        bmcr = data & 16'hfdff;
                        if (data[14] && ((active_mac_settings & 16'h6070) != 16'h0070 ||
                                         bmcr != 16'h4140))
                            $fatal(1, "Loopback entered without 1G skew and forced mode");
                    end
                    4: anar = data;
                    9: gtcr = data;
                    default: $fatal(1, "Unexpected copper register write");
                endcase
            end else $fatal(1, "Unexpected paged write");
        end else if (command[11:10] == 2'b10) begin
            if (address == 22) data = page;
            else if (page == 2 && address == 21) data = mac_settings;
            else if (page == 0) begin
                case (address)
                    0: begin
                        if (bmcr[15]) begin
                            soft_reset_reads = soft_reset_reads + 1;
                            if (!stuck_soft_reset && soft_reset_reads == 3) begin
                                bmcr[15] = 0;
                                active_mac_settings = mac_settings;
                            end
                        end
                        data = bmcr;
                    end
                    1: begin
                        // Alternate one latch-low read and one current read.
                        data = (bmsr_reads % 2 == 1 && link_status[10]) ? 16'h796d : 16'h7949;
                        bmsr_reads = bmsr_reads + 1;
                    end
                    2: data = bad_id ? 16'hffff : 16'h0141;
                    3: data = 16'h0dd1;
                    4: data = anar;
                    9: data = gtcr;
                    17: data = link_status;
                    default: $fatal(1, "Unexpected copper register read");
                endcase
            end else $fatal(1, "Unexpected paged read");
            @(negedge mdc);
            @(negedge mdc) phy_data = 0;
            for (bit_index = 15; bit_index >= 0; bit_index = bit_index - 1)
                @(negedge mdc) phy_data = data[bit_index];
            @(negedge mdc) phy_data = 1;
        end else $fatal(1, "Bad Clause 22 opcode");
    end

    initial begin
        repeat (5) @(negedge clk);
        rst_n = 1;
        wait (configured);
        if (fault || copper_ready || loop_mode || page != 0 || bmcr != 16'h1140 ||
            anar != 1 || gtcr != 16'h0200 || active_mac_settings != 16'h1076)
            $fatal(1, "Wrong normal PHY setup");
        if (soft_reset_reads != 3) $fatal(1, "Did not wait for the delayed software reset");
        @(negedge clk) link_status = 16'h6c00; // Resolved 100 Mb/s, full duplex.
        wait (dut.state == 5);
        if (copper_ready) $fatal(1, "Accepted 100 Mb/s");
        @(negedge clk) link_status = 16'hac00;
        wait (copper_ready);
        @(negedge clk) link_status = 0;
        wait (!copper_ready);
        @(negedge clk) loop_request = 1;
        wait (!configured);
        wait (configured);
        if (!loop_mode || copper_ready || fault || bmcr != 16'h4140)
            $fatal(1, "Wrong cable-free loopback setup");
        wait (dut.state == 5);
        @(negedge clk) loop_request = 0;
        wait (!configured);
        wait (configured);
        if (loop_mode || bmcr != 16'h1140 || active_mac_settings != 16'h1076)
            $fatal(1, "Normal mode not restored after loopback");
        wait (dut.state == 5);
        @(negedge clk);
        ignore_mac_write = 1;
        loop_request = 1;
        wait (fault);
        if (configured || step != 4) $fatal(1, "Failed skew readback did not block startup");
        @(negedge clk);
        bad_id = 1;
        loop_request = 0;
        wait (!fault);
        wait (fault);
        if (configured || step != 1) $fatal(1, "Missing PHY did not block startup");
        @(negedge clk);
        bad_id = 0;
        ignore_mac_write = 0;
        stuck_soft_reset = 1;
        loop_request = 1;
        wait (!fault);
        wait (fault);
        if (configured || step != 7 || soft_reset_reads != 3)
            $fatal(1, "Stuck software reset did not fault after the poll budget");
        $display("PASS: RGMII MDIO, delayed and stuck reset, link gating, loopback and recovery");
        $display("ALL TESTS PASSED");
        $finish;
    end

    initial begin
        #1_000_000;
        $fatal(1, "RGMII PHY test timed out");
    end
endmodule
