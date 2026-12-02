// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// DP83867 on Opsero OP080 port 0. The free-running clock allows PHY setup
// even when the PCS user clock has stopped. The PHY is reset on each mode
// change so no loopback or negotiation state can leak into the next run.

module fmc_sgmii_phy #(
    parameter [31:0] CLK_HZ = 50_000_000,
    parameter [31:0] RESET_CYCLES = CLK_HZ / 100,
    parameter [31:0] POLL_CYCLES = CLK_HZ / 100,
    parameter [31:0] MDIO_TIMEOUT_CYCLES = CLK_HZ / 1000
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        power_good,
    input  wire        loop_request,
    output reg         loop_mode,
    output reg         phy_reset_n,
    output reg         configured,
    output reg         copper_ready,
    output wire        fault,
    output wire        mdc,
    input  wire        mdio_i,
    output wire        mdio_o,
    output wire        mdio_oe,
    output reg  [15:0] phy_id1,
    output reg  [15:0] phy_id2,
    output reg  [15:0] phy_status,
    output reg  [15:0] basic_status,
    output reg  [15:0] last_read,
    output reg  [3:0]  step
);
    localparam [3:0] HOLD_RESET = 0, SETTLE = 1, PREPARE = 2,
        ISSUE = 3, BUSY = 4, POLL_WAIT = 5, FAULT = 6;
    localparam [2:0] MMD_ADDRESS_MODE = 0, MMD_REGISTER = 1, MMD_DATA_MODE = 2,
        READ = 3, WRITE = 4, VERIFY = 5;

    localparam [3:0] ID1 = 0, ID2 = 1, PHY_CONTROL = 2, CFG2 = 3,
        CFG4 = 4, SGMII_CONTROL = 5, ADVERTISE = 6, ADVERTISE_1G = 7,
        BASIC_CONTROL = 8, LOOP_CONTROL = 9, DIGITAL_RESTART = 10, BIST_CONTROL = 11,
        CLEAR_LINK_LATCH = 12, BASIC_STATUS = 13, PHY_STATUS = 14;

    reg [3:0] state;
    reg [2:0] phase;
    reg [31:0] cycles;
    reg [15:0] address, mask, value, updated_data;

    // TI SNLS504, register map and near-end digital loopback. The upper
    // device ID bits identify the part and the low nibble is its revision.
    // Clause 22 MMD access uses device 0x1f with post-increment disabled.
    always @* begin
        address = 0;
        mask = 0;
        value = 0;
        case (step)
            ID1: address = 16'h0002;
            ID2: address = 16'h0003;
            PHY_CONTROL: begin
                address = 16'h0010;
                mask = 16'h0860;  // SGMII enable and crossover mode
                value = loop_mode ? 16'h0800 : 16'h0860;
            end
            CFG2: begin
                address = 16'h0014;
                mask = 16'h0280;  // No downshift. SGMII AN only in switch mode.
                value = loop_mode ? 16'h0000 : 16'h0080;
            end
            CFG4: begin
                address = 16'h0031;
                mask = 16'h0001;
                value = 16'h0001; // Mirror mode on all OP080 revisions
            end
            SGMII_CONTROL: begin
                address = 16'h00d3;
                mask = 16'h4000;  // Four-wire SGMII
            end
            ADVERTISE: begin
                address = 16'h0004;
                mask = 16'h0fe0;  // 10/100 abilities and pause advertisement
            end
            ADVERTISE_1G: begin
                address = 16'h0009;
                mask = 16'h0300;
                value = 16'h0200; // 1000BASE-T full only
            end
            BASIC_CONTROL: begin
                address = 16'h0000;
                mask = 16'h7f40;
                value = loop_mode ? 16'h0140 : 16'h1340;
            end
            LOOP_CONTROL: begin
                address = 16'h00fe;
                mask = 16'hffff;
                value = 16'he720; // TI recommended near-end loopback setting
            end
            DIGITAL_RESTART: begin
                address = 16'h001f;
                mask = 16'hc000;
                value = 16'h4000; // Restart after LOOPCR, retaining registers.
            end
            BIST_CONTROL: begin
                address = 16'h0016;
                mask = 16'hf0ff;  // Disable PHY generator and other loop modes.
                value = loop_mode ? 16'h0004 : 16'h0000;
            end
            CLEAR_LINK_LATCH, BASIC_STATUS: address = 16'h0001;
            PHY_STATUS: address = 16'h0011;
            default: address = 0;
        endcase
    end

    wire extended = |address[15:5];
    wire [15:0] verify_mask = (step == BASIC_CONTROL) ? (mask & 16'hfdff) : mask;
    reg [4:0] cmd_reg;
    reg [15:0] cmd_wdata;
    reg cmd_write;
    wire [15:0] cmd_rdata;
    wire cmd_done;

    always @* begin
        cmd_reg = extended ? 5'h0e : address[4:0];
        cmd_wdata = updated_data;
        cmd_write = 1;
        case (phase)
            MMD_ADDRESS_MODE: begin cmd_reg = 5'h0d; cmd_wdata = 16'h001f; end
            MMD_REGISTER: begin cmd_reg = 5'h0e; cmd_wdata = address; end
            MMD_DATA_MODE: begin cmd_reg = 5'h0d; cmd_wdata = 16'h401f; end
            READ, VERIFY: cmd_write = 0;
            default: ;
        endcase
    end

    mdio_master #(.CLK_FREQ_HZ(CLK_HZ)) u_mdio (
        .clk(clk), .rst_n(phy_reset_n),
        .mdc(mdc), .mdio_i(mdio_i), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
        .cmd_valid(state == ISSUE), .cmd_write(cmd_write), .cmd_phy(5'd1),
        .cmd_reg(cmd_reg), .cmd_wdata(cmd_wdata), .cmd_c45_en(1'b0), .cmd_c45_op(2'b00),
        .cmd_rdata(cmd_rdata), .cmd_done(cmd_done), .dbg_rd_low_cnt(), .dbg_rd_raw()
    );

    assign fault = state == FAULT;
    wire invalid_read = (cmd_rdata == 16'hffff);
    wire link_resolved = (cmd_rdata[15:13] == 3'b101) && (cmd_rdata[11:10] == 2'b11);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= HOLD_RESET;
            phase <= READ;
            step <= ID1;
            cycles <= 0;
            loop_mode <= 0;
            phy_reset_n <= 0;
            configured <= 0;
            copper_ready <= 0;
            phy_id1 <= 0;
            phy_id2 <= 0;
            phy_status <= 0;
            basic_status <= 0;
            last_read <= 0;
            updated_data <= 0;
        end else if (!power_good || loop_request != loop_mode) begin
            state <= HOLD_RESET;
            step <= ID1;
            cycles <= 0;
            loop_mode <= loop_request;
            phy_reset_n <= 0;
            configured <= 0;
            copper_ready <= 0;
            phy_id1 <= 0;
            phy_id2 <= 0;
            phy_status <= 0;
            basic_status <= 0;
            last_read <= 0;
        end else begin
            case (state)
                HOLD_RESET: begin
                    cycles <= cycles + 1;
                    if (cycles == RESET_CYCLES - 1) begin
                        phy_reset_n <= 1;
                        cycles <= 0;
                        state <= SETTLE;
                    end
                end
                SETTLE: begin
                    cycles <= cycles + 1;
                    if (cycles == RESET_CYCLES - 1) state <= PREPARE;
                end
                PREPARE: begin
                    phase <= extended ? MMD_ADDRESS_MODE : READ;
                    state <= ISSUE;
                end
                ISSUE: begin
                    cycles <= 0;
                    state <= BUSY;
                end
                BUSY: begin
                    cycles <= cycles + 1;
                    if (cmd_done) begin
                        case (phase)
                            MMD_ADDRESS_MODE, MMD_REGISTER, MMD_DATA_MODE: begin
                                phase <= phase + 1;
                                state <= ISSUE;
                            end
                            READ: begin
                                last_read <= cmd_rdata;
                                if (invalid_read ||
                                    (step == ID1 && cmd_rdata != 16'h2000) ||
                                    (step == ID2 && cmd_rdata[15:4] != 12'ha23)) begin
                                    state <= FAULT;
                                end else if (mask != 0) begin
                                    updated_data <= (cmd_rdata & ~mask) | value;
                                    phase <= WRITE;
                                    state <= ISSUE;
                                end else begin
                                    case (step)
                                        ID1: phy_id1 <= cmd_rdata;
                                        ID2: phy_id2 <= cmd_rdata;
                                        BASIC_STATUS: basic_status <= cmd_rdata;
                                        PHY_STATUS: begin
                                            phy_status <= cmd_rdata;
                                            copper_ready <= !loop_mode && link_resolved &&
                                                basic_status[5] && basic_status[2];
                                        end
                                        default: ;
                                    endcase
                                    if (step == PHY_STATUS) begin
                                        cycles <= 0;
                                        state <= POLL_WAIT;
                                    end else begin
                                        step <= step + 1;
                                        state <= PREPARE;
                                    end
                                end
                            end
                            WRITE: begin
                                if (step == DIGITAL_RESTART) begin
                                    step <= BIST_CONTROL;
                                    cycles <= 0;
                                    state <= SETTLE;
                                end else begin
                                    phase <= VERIFY;
                                    state <= ISSUE;
                                end
                            end
                            VERIFY: begin
                                last_read <= cmd_rdata;
                                if (invalid_read || (cmd_rdata & verify_mask) != (value & verify_mask)) begin
                                    state <= FAULT;
                                end else begin
                                    if (step == BIST_CONTROL) configured <= 1;
                                    step <= (step == BASIC_CONTROL && !loop_mode) ? BIST_CONTROL : step + 1;
                                    state <= PREPARE;
                                end
                            end
                            default: state <= FAULT;
                        endcase
                    end else if (cycles == MDIO_TIMEOUT_CYCLES - 1) begin
                        state <= FAULT;
                    end
                end
                POLL_WAIT: begin
                    cycles <= cycles + 1;
                    if (cycles == POLL_CYCLES - 1) begin
                        step <= CLEAR_LINK_LATCH;
                        state <= PREPARE;
                    end
                end
                default: begin
                    configured <= 0;
                    copper_ready <= 0;
                end
            endcase
        end
    end
endmodule
