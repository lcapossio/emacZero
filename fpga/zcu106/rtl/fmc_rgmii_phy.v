// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// Opsero OP031/OP041 port 0, Marvell 88E151x at address 0. A mode change
// resets the PHY and reruns the sequencer, including the PHY skew setup.

module fmc_rgmii_phy #(
    parameter [31:0] CLK_HZ = 50_000_000,
    parameter [31:0] RESET_CYCLES = CLK_HZ / 100 + CLK_HZ / 1000,
    parameter [31:0] SETTLE_CYCLES = CLK_HZ / 100,
    parameter [31:0] POLL_CYCLES = CLK_HZ / 100,
    parameter [31:0] MDIO_TIMEOUT_CYCLES = CLK_HZ / 1000,
    parameter [31:0] SOFT_RESET_TIMEOUT_CYCLES = CLK_HZ / 2 + CLK_HZ / 100,
    // 1: the PHY delays RXC to center it in the data. 0: RXC is edge-aligned
    // and the FPGA delays it instead.
    parameter RX_CLOCK_DELAY = 1
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        loop_request,
    output reg         loop_mode,
    output reg         phy_reset_n,
    output reg         configured,
    output reg         copper_ready,
    output reg         fault,
    output wire        mdc,
    input  wire        mdio_i,
    output wire        mdio_o,
    output wire        mdio_oe,
    output reg  [15:0] phy_id1,
    output reg  [15:0] phy_id2,
    output reg  [15:0] phy_status,
    output reg  [15:0] basic_status,
    output reg  [15:0] last_read,
    output reg  [4:0]  step
);
    localparam [3:0] RESET_HOLD = 0, SETTLE = 1, START = 2,
        ISSUE = 3, WAIT_MDIO = 4, POLL_WAIT = 5, STOPPED = 6;
    localparam [1:0] READ = 0, WRITE = 1, VERIFY = 2;
    localparam [4:0] SELECT_COPPER = 0, ID1 = 1, ID2 = 2,
        SELECT_MAC = 3, SET_MAC = 4, BEFORE_RESET = 5, SOFT_RESET = 6,
        READ_RESET = 7, SELECT_MAC_AGAIN = 8, CHECK_MAC = 9, RESTORE_COPPER = 10,
        ADVERTISE = 11, ADVERTISE_1G = 12, RUN_MODE = 13,
        CLEAR_LINK_LATCH = 14, BASIC_STATUS = 15, PHY_STATUS = 16;

    // 88E151x Rev G, sections 2.5.1 and 3.1. Enable the PHY's internal TX
    // sampling delay and, with RX_CLOCK_DELAY, its RX clock delay. Select
    // 1G on the MAC interface even when copper is down or in system loopback.
    localparam [15:0] MAC_MASK = 16'h6070;
    localparam [15:0] MAC_VALUE = RX_CLOCK_DELAY ? 16'h0070 : 16'h0050;
    // Allow the PHY to clear BMCR.RESET over multiple settle intervals.
    // Round up the number of reads so the last check is at or after the
    // timeout, before counting the MDIO transfer times.
    localparam [31:0] SOFT_RESET_RETRIES = (SOFT_RESET_TIMEOUT_CYCLES - 1) / SETTLE_CYCLES;
    localparam RETRY_BITS = SOFT_RESET_RETRIES == 0 ? 1 : $clog2(SOFT_RESET_RETRIES + 1);

    reg [3:0] state;
    reg [1:0] phase;
    reg [31:0] timer;
    reg [RETRY_BITS-1:0] reset_retries;
    reg [4:0] reg_addr;
    reg [15:0] mask, value, write_data;
    reg update_reg;

    always @* begin
        reg_addr = 0;
        mask = 0;
        value = 0;
        update_reg = 0;
        case (step)
            SELECT_COPPER, BEFORE_RESET, RESTORE_COPPER: begin
                reg_addr = 22;
                mask = 16'h00ff;
                update_reg = 1;
            end
            SELECT_MAC, SELECT_MAC_AGAIN: begin
                reg_addr = 22;
                mask = 16'h00ff;
                value = 2;
                update_reg = 1;
            end
            ID1: begin reg_addr = 2; mask = 16'hffff; value = 16'h0141; end
            ID2: begin reg_addr = 3; mask = 16'hfff0; value = 16'h0dd0; end
            SET_MAC, CHECK_MAC: begin
                reg_addr = 21;
                mask = MAC_MASK;
                value = MAC_VALUE;
                update_reg = step == SET_MAC;
            end
            READ_RESET: mask = 16'h8000;
            ADVERTISE: begin
                reg_addr = 4;
                mask = 16'h0fe0;  // No 10/100 or PAUSE advertisement
                update_reg = 1;
            end
            ADVERTISE_1G: begin
                reg_addr = 9;
                mask = 16'h0300;
                value = 16'h0200;
                update_reg = 1;
            end
            RUN_MODE: begin
                mask = 16'h7f40;
                value = loop_mode ? 16'h4140 : 16'h1340;
                update_reg = 1;
            end
            CLEAR_LINK_LATCH, BASIC_STATUS: reg_addr = 1;
            PHY_STATUS: reg_addr = 17;
            default: ;
        endcase
    end

    wire [15:0] verify_mask = (step == RUN_MODE) ? (mask & 16'hfdff) : mask;
    wire [15:0] read_data;
    wire mdio_done;
    mdio_master #(.CLK_FREQ_HZ(CLK_HZ)) u_mdio (
        .clk(clk), .rst_n(phy_reset_n),
        .mdc(mdc), .mdio_i(mdio_i), .mdio_o(mdio_o), .mdio_oe(mdio_oe),
        .cmd_valid(state == ISSUE), .cmd_write(phase == WRITE), .cmd_phy(5'd0),
        .cmd_reg(reg_addr), .cmd_wdata(write_data), .cmd_c45_en(1'b0), .cmd_c45_op(2'b00),
        .cmd_rdata(read_data), .cmd_done(mdio_done), .dbg_rd_low_cnt(), .dbg_rd_raw()
    );

    // Page 0 reg 17 reports speed [15:14], duplex [13], resolved [11]
    // and real-time link [10]. BMSR provides the AN completion and link bits.
    wire resolved_1g = read_data[15:13] == 3'b101 && read_data[11:10] == 2'b11;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= RESET_HOLD;
            phase <= READ;
            step <= SELECT_COPPER;
            timer <= 0;
            reset_retries <= 0;
            write_data <= 0;
            loop_mode <= 0;
            phy_reset_n <= 0;
            configured <= 0;
            copper_ready <= 0;
            fault <= 0;
            phy_id1 <= 0;
            phy_id2 <= 0;
            phy_status <= 0;
            basic_status <= 0;
            last_read <= 0;
        end else if (loop_request != loop_mode) begin
            state <= RESET_HOLD;
            step <= SELECT_COPPER;
            timer <= 0;
            loop_mode <= loop_request;
            phy_reset_n <= 0;
            configured <= 0;
            copper_ready <= 0;
            fault <= 0;
            phy_id1 <= 0;
            phy_id2 <= 0;
            phy_status <= 0;
            basic_status <= 0;
            last_read <= 0;
        end else begin
            case (state)
                RESET_HOLD: begin
                    timer <= timer + 1;
                    if (timer == RESET_CYCLES - 1) begin
                        phy_reset_n <= 1;
                        timer <= 0;
                        state <= SETTLE;
                    end
                end
                SETTLE: begin
                    timer <= timer + 1;
                    if (timer == SETTLE_CYCLES - 1) state <= START;
                end
                START: begin
                    phase <= (step == SOFT_RESET) ? WRITE : READ;
                    if (step == SOFT_RESET) write_data <= loop_mode ? 16'h8140 : 16'h9140;
                    state <= ISSUE;
                end
                ISSUE: begin
                    timer <= 0;
                    state <= WAIT_MDIO;
                end
                WAIT_MDIO: begin
                    timer <= timer + 1;
                    if (mdio_done) begin
                        if (phase != WRITE) last_read <= read_data;
                        if (phase == WRITE) begin
                            if (step == SOFT_RESET) begin
                                step <= READ_RESET;
                                reset_retries <= SOFT_RESET_RETRIES[RETRY_BITS-1:0];
                                timer <= 0;
                                state <= SETTLE;
                            end else begin
                                phase <= VERIFY;
                                state <= ISSUE;
                            end
                        end else if (step == READ_RESET && read_data[15] && reset_retries != 0) begin
                            reset_retries <= reset_retries - 1'b1;
                            timer <= 0;
                            state <= SETTLE;
                        end else if (read_data == 16'hffff ||
                                     ((phase == VERIFY || !update_reg) &&
                                      (read_data & verify_mask) != (value & verify_mask))) begin
                            state <= STOPPED;
                            fault <= 1;
                            configured <= 0;
                            copper_ready <= 0;
                        end else if (phase == READ && update_reg) begin
                            phase <= WRITE;
                            write_data <= (read_data & ~mask) | value;
                            state <= ISSUE;
                        end else begin
                            case (step)
                                ID1: phy_id1 <= read_data;
                                ID2: phy_id2 <= read_data;
                                RUN_MODE: configured <= 1;
                                BASIC_STATUS: basic_status <= read_data;
                                PHY_STATUS: begin
                                    phy_status <= read_data;
                                    copper_ready <= !loop_mode && resolved_1g &&
                                        basic_status[5] && basic_status[2];
                                end
                                default: ;
                            endcase
                            if (step == PHY_STATUS) begin
                                timer <= 0;
                                state <= POLL_WAIT;
                            end else begin
                                step <= step + 1;
                                state <= START;
                            end
                        end
                    end else if (timer == MDIO_TIMEOUT_CYCLES - 1) begin
                        state <= STOPPED;
                        fault <= 1;
                        configured <= 0;
                        copper_ready <= 0;
                    end
                end
                POLL_WAIT: begin
                    timer <= timer + 1;
                    if (timer == POLL_CYCLES - 1) begin
                        step <= CLEAR_LINK_LATCH;
                        state <= START;
                    end
                end
                default: state <= STOPPED;
            endcase
        end
    end
endmodule
