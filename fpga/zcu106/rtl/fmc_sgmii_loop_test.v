// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// One frame in flight at a time through the MAC and the external PHY loop.
// AXIS lengths exclude FCS. A reset or mode change starts a new run.

module fmc_sgmii_loop_test #(
    parameter [47:0] MAC = 48'h02_00_00_00_00_01,
    parameter [31:0] FRAME_COUNT = 1024,
    parameter [31:0] TIMEOUT_CYCLES = 1_250_000,
    parameter [31:0] QUIET_CYCLES = 125_000
) (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        start,
    output wire [7:0]  tx_data,
    output wire        tx_valid,
    input  wire        tx_ready,
    output wire        tx_last,
    input  wire [7:0]  rx_data,
    input  wire        rx_valid,
    input  wire        rx_sof,
    input  wire        rx_last,
    input  wire        rx_error,
    output wire        done,
    output wire        failed,
    output reg  [31:0] frames_passed
);
    localparam [2:0] IDLE = 0, TRANSFER = 1, QUIET = 2, PASSED = 3, FAILED = 4;
    reg [2:0] state;
    reg [31:0] cycles;
    reg [10:0] tx_index, rx_index;
    reg [15:0] tx_prbs, rx_prbs;
    reg tx_done;

    // Ethernet frames of 64 and 1518 bytes on the wire (including FCS).
    wire [10:0] last_index = frames_passed[0] ? 11'd1513 : 11'd59;
    wire [31:0] next_frame = frames_passed + 32'd1;
    wire [15:0] next_seed = {next_frame[14:0], 1'b1};

    function [15:0] prbs_step;
        input [15:0] value;
        begin
            prbs_step = {value[14:0], value[15] ^ value[13] ^ value[12] ^ value[10]};
        end
    endfunction

    function [7:0] frame_byte;
        input [10:0] index;
        input [31:0] frame_number;
        input [7:0] pattern;
        begin
            case (index)
                0, 6:  frame_byte = MAC[47:40];
                1, 7:  frame_byte = MAC[39:32];
                2, 8:  frame_byte = MAC[31:24];
                3, 9:  frame_byte = MAC[23:16];
                4, 10: frame_byte = MAC[15:8];
                5, 11: frame_byte = MAC[7:0];
                12:    frame_byte = 8'h88;
                13:    frame_byte = 8'hb5;
                14:    frame_byte = frame_number[31:24];
                15:    frame_byte = frame_number[23:16];
                16:    frame_byte = frame_number[15:8];
                17:    frame_byte = frame_number[7:0];
                default: frame_byte = pattern;
            endcase
        end
    endfunction

    assign tx_data = frame_byte(tx_index, frames_passed, tx_prbs[7:0]);
    assign tx_valid = (state == TRANSFER) && !tx_done;
    assign tx_last = (tx_index == last_index);
    wire tx_finish = tx_valid && tx_ready && tx_last;
    wire rx_bad = rx_error || (rx_sof != (rx_index == 0)) ||
        (rx_last != (rx_index == last_index)) ||
        (rx_data != frame_byte(rx_index, frames_passed, rx_prbs[7:0])) ||
        (rx_last && !tx_done && !tx_finish);
    assign done = (state == PASSED) || (state == FAILED);
    assign failed = (state == FAILED);

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state <= IDLE;
            cycles <= 0;
            frames_passed <= 0;
            tx_index <= 0;
            rx_index <= 0;
            tx_prbs <= 1;
            rx_prbs <= 1;
            tx_done <= 0;
        end else begin
            case (state)
                IDLE: if (start) state <= TRANSFER;
                TRANSFER: begin
                    cycles <= cycles + 32'd1;
                    if (tx_valid && tx_ready) begin
                        tx_index <= tx_index + 11'd1;
                        if (tx_index >= 18) tx_prbs <= prbs_step(tx_prbs);
                        if (tx_last) tx_done <= 1;
                    end
                    if (cycles == TIMEOUT_CYCLES - 1 || (rx_valid && rx_bad)) begin
                        state <= FAILED;
                    end else if (rx_valid) begin
                        rx_index <= rx_index + 11'd1;
                        if (rx_index >= 18) rx_prbs <= prbs_step(rx_prbs);
                        if (rx_last) begin
                            frames_passed <= next_frame;
                            cycles <= 0;
                            tx_index <= 0;
                            rx_index <= 0;
                            tx_prbs <= next_seed;
                            rx_prbs <= next_seed;
                            tx_done <= 0;
                            if (next_frame == FRAME_COUNT) state <= QUIET;
                        end
                    end
                end
                QUIET: begin
                    cycles <= cycles + 32'd1;
                    if (rx_valid) state <= FAILED;
                    else if (cycles == QUIET_CYCLES - 1) state <= PASSED;
                end
                PASSED: if (rx_valid) state <= FAILED;
                default: state <= FAILED;
            endcase
        end
    end
endmodule
