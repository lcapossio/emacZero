`timescale 1ns/1ps
// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// Clause 22 register model of a Marvell 88E151x at MDIO address 0, as
// configured by fmc_rgmii_phy. A page address is visible on every page.
// The MAC-interface delay bits take effect only on a software reset.
// copper_link drives PHY-specific status: resolved 1 Gb/s full duplex.

module fmc_rgmii_phy_model #(
    parameter [15:0] MAC_SETTINGS = 16'h0070  // expected delay and speed bits
) (
    input  wire mdc,
    input  wire mdio_o,
    input  wire mdio_oe,
    input  wire phy_reset_n,
    input  wire copper_link,
    output reg  phy_data = 1,
    output wire loopback        // BMCR loopback after the delayed soft reset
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
    assign loopback = phy_reset_n && bmcr[14] && !bmcr[15];
    wire [15:0] link_status = copper_link ? 16'hac00 : 16'h0000;

    reg [11:0] command;
    reg [4:0] address;
    reg [15:0] data;
    integer bit_index;
    always @(posedge mdc) if (phy_reset_n && mdio_oe && !mdio_o) begin
        @(posedge mdc);
        if (!mdio_o) $fatal(1, "%m: bad start bits");
        for (bit_index = 11; bit_index >= 0; bit_index = bit_index - 1) begin
            @(posedge mdc);
            command[bit_index] = mdio_o;
        end
        if (command[9:5] != 0) $fatal(1, "%m: wrong MDIO address");
        address = command[4:0];
        if (command[11:10] == 2'b01) begin
            @(posedge mdc);
            @(posedge mdc);
            for (bit_index = 15; bit_index >= 0; bit_index = bit_index - 1) begin
                @(posedge mdc);
                data[bit_index] = mdio_o;
            end
            if (address == 22) page = data;
            else if (page == 2 && address == 21) mac_settings = data;
            else if (page == 0) begin
                case (address)
                    0: begin
                        if (bmcr[15]) $fatal(1, "%m: control written during software reset");
                        bmcr = data & 16'hfdff;
                        if (data[14] && ((active_mac_settings & 16'h6070) != MAC_SETTINGS ||
                                         bmcr != 16'h4140))
                            $fatal(1, "%m: loopback entered without 1G skew and forced mode");
                    end
                    4: anar = data;
                    9: gtcr = data;
                    default: $fatal(1, "%m: unexpected copper register write");
                endcase
            end else $fatal(1, "%m: unexpected paged write");
        end else if (command[11:10] == 2'b10) begin
            if (address == 22) data = page;
            else if (page == 2 && address == 21) data = mac_settings;
            else if (page == 0) begin
                case (address)
                    0: begin
                        if (bmcr[15]) begin
                            soft_reset_reads = soft_reset_reads + 1;
                            if (soft_reset_reads == 3) begin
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
                    2: data = 16'h0141;
                    3: data = 16'h0dd1;
                    4: data = anar;
                    9: data = gtcr;
                    17: data = link_status;
                    default: $fatal(1, "%m: unexpected copper register read");
                endcase
            end else $fatal(1, "%m: unexpected paged read");
            @(negedge mdc);
            @(negedge mdc) phy_data = 0;
            for (bit_index = 15; bit_index >= 0; bit_index = bit_index - 1)
                @(negedge mdc) phy_data = data[bit_index];
            @(negedge mdc) phy_data = 1;
        end else $fatal(1, "%m: bad Clause 22 opcode");
    end
endmodule
