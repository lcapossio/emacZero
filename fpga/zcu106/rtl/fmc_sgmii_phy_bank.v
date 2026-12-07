// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// OP080 P0..P3 share one Clause 22 bus. All four control engines run on
// the same free-running clock. A grant lasts through the end of the frame.

module fmc_sgmii_phy_bank #(
    parameter [31:0] CLK_HZ = 50_000_000,
    parameter [31:0] RESET_CYCLES = CLK_HZ / 100,
    parameter [31:0] POLL_CYCLES = CLK_HZ / 100,
    parameter [31:0] MDIO_TIMEOUT_CYCLES = CLK_HZ / 1000
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        power_good,
    input  wire [3:0]  loop_request,
    output wire [3:0]  loop_mode,
    output wire [3:0]  phy_reset_n,
    output wire [3:0]  configured,
    output wire [3:0]  copper_ready,
    output wire [3:0]  fault,
    output wire        mdc,
    input  wire        mdio_i,
    output wire        mdio_o,
    output wire        mdio_oe,
    output wire [63:0] phy_id1,
    output wire [63:0] phy_id2,
    output wire [63:0] phy_status,
    output wire [63:0] basic_status,
    output wire [63:0] last_read,
    output wire [15:0] step
);
    // OP080 straps, indexed from the least significant field for P0.
    localparam [19:0] PHY_ADDR = {5'h0f, 5'h0c, 5'h03, 5'h01};
    wire [3:0] cmd_valid, cmd_write;
    wire [19:0] cmd_reg;
    wire [63:0] cmd_wdata;
    wire [15:0] cmd_rdata;
    wire cmd_done;

    // power_good is synchronized to clk by the board top. Common power loss
    // resets the shared master. Changing a single port's mode leaves the bus
    // frame in progress intact and its completion routed only to that port.
    wire bus_rst_n = rst_n && power_good;
    reg busy;
    reg [1:0] owner, next_port;
    reg [1:0] grant, candidate;
    reg grant_valid;
    integer offset;
    always @* begin
        grant = next_port;
        grant_valid = 0;
        for (offset = 0; offset < 4; offset = offset + 1) begin
            candidate = next_port + offset[1:0];
            if (!grant_valid && cmd_valid[candidate]) begin
                grant = candidate;
                grant_valid = 1;
            end
        end
    end
    wire issue = bus_rst_n && !busy && grant_valid;

    always @(posedge clk or negedge bus_rst_n) begin
        if (!bus_rst_n) begin
            busy <= 0;
            owner <= 0;
            next_port <= 0;
        end else if (issue) begin
            busy <= 1;
            owner <= grant;
            next_port <= grant + 2'd1;
        end else if (cmd_done) begin
            busy <= 0;
        end
    end

    mdio_master #(.CLK_FREQ_HZ(CLK_HZ)) u_mdio (
        .clk(clk), .rst_n(bus_rst_n),
        .mdc(mdc), .mdio_i(mdio_i), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
        .cmd_valid(issue), .cmd_write(cmd_write[grant]), .cmd_phy(PHY_ADDR[5*grant +: 5]),
        .cmd_reg(cmd_reg[5*grant +: 5]), .cmd_wdata(cmd_wdata[16*grant +: 16]),
        .cmd_c45_en(1'b0), .cmd_c45_op(2'b00), .cmd_rdata(cmd_rdata), .cmd_done(cmd_done),
        .dbg_rd_low_cnt(), .dbg_rd_raw()
    );

    genvar port;
    generate
        for (port = 0; port < 4; port = port + 1) begin : gen_phy
            fmc_sgmii_phy_control #(
                .RESET_CYCLES(RESET_CYCLES), .POLL_CYCLES(POLL_CYCLES),
                .MDIO_TIMEOUT_CYCLES(MDIO_TIMEOUT_CYCLES),
                // P0's 25 MHz CLK_OUT feeds P1..P3 on the OP080.
                .KEEP_PHY_CLOCK(port == 0)
            ) u_control (
                .clk(clk), .rst_n(rst_n), .power_good(power_good),
                .loop_request(loop_request[port]), .loop_mode(loop_mode[port]),
                .phy_reset_n(phy_reset_n[port]), .configured(configured[port]),
                .copper_ready(copper_ready[port]), .fault(fault[port]),
                .phy_id1(phy_id1[16*port +: 16]), .phy_id2(phy_id2[16*port +: 16]),
                .phy_status(phy_status[16*port +: 16]),
                .basic_status(basic_status[16*port +: 16]),
                .last_read(last_read[16*port +: 16]), .step(step[4*port +: 4]),
                .cmd_valid(cmd_valid[port]), .cmd_ready(issue && grant == port),
                .cmd_write(cmd_write[port]), .cmd_reg(cmd_reg[5*port +: 5]),
                .cmd_wdata(cmd_wdata[16*port +: 16]), .cmd_rdata(cmd_rdata),
                .cmd_done(cmd_done && busy && owner == port)
            );
        end
    endgenerate
endmodule
