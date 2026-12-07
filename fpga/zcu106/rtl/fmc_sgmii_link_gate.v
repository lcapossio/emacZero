// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// The emacZero GMII frontend transfers one byte every 125 MHz cycle.
// Admit only gigabit full duplex, and reopen between frames after a link loss.

module fmc_sgmii_link_gate (
    input  wire        clk,
    input  wire        rst_n,
    input  wire        loop_mode,
    input  wire        copper_ready,
    input  wire [15:0] pcs_status,
    input  wire        pcs_isolate,
    input  wire        pcs_clk_en,
    input  wire        tx_active,
    input  wire        rx_active,
    output wire        enable_tx,
    output wire        enable_rx,
    output wire        traffic_ready,
    output reg         ce_fault,
    output wire        link_present
);
    // PG047 status bits: link valid, code group sync, remote copper link,
    // negotiated speed and duplex. Forced loopback requires only PCS sync.
    wire normal_link = copper_ready && pcs_status[0] && pcs_status[7] &&
        (pcs_status[12:10] == 3'b110);
    assign link_present = !pcs_isolate && pcs_status[1] && (loop_mode || normal_link);
    wire usable_link = rst_n && link_present;
    wire ready_now = usable_link && pcs_clk_en && !ce_fault;
    reg tx_armed, rx_armed;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_armed <= 0;
            rx_armed <= 0;
            ce_fault <= 0;
        end else begin
            if (!ready_now) begin
                tx_armed <= 0;
                rx_armed <= 0;
            end else begin
                if (!tx_active) tx_armed <= 1;
                if (!rx_active) rx_armed <= 1;
            end
            if (usable_link && !pcs_clk_en &&
                ((tx_armed && tx_active) || (rx_armed && rx_active)))
                ce_fault <= 1;
        end
    end
    assign enable_tx = ready_now && tx_armed;
    assign enable_rx = ready_now && rx_armed;
    assign traffic_ready = enable_tx && enable_rx;
endmodule
