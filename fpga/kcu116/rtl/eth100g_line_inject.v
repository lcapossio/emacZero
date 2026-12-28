// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// eth100g_line_inject.v - One bit error on the line side of eth_mac_100g_tx:
// on a rising edge of inj, flips payload bit 0 of block 0 of the next beat
// the PCS takes whose block 0 is a data block. The FCS was computed before
// the flip, so the receiving MAC must flag the frame (m_err, stat_crc_err).
// Sits between eth_mac_100g_tx (out_hdr / out_pay) and pcs100g_tx (in_*).
// Verilog 2001
// =============================================================================

module eth100g_line_inject (
    input  wire         clk,
    input  wire         rst_n,
    input  wire         inj,          // rising edge: one error
    input  wire         take,         // pcs100g_tx in_ready
    input  wire [15:0]  hdr,          // block k: [2k+1:2k], data = 2'b10
    input  wire [511:0] pay_in,
    output wire [511:0] pay_out
);

    reg inj_d, pend;
    wire hit = pend && (hdr[1:0] == 2'b10);

    assign pay_out = {pay_in[511:1], pay_in[0] ^ hit};

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            inj_d <= 1'b0;
            pend  <= 1'b0;
        end else begin
            inj_d <= inj;
            if (inj && !inj_d)  pend <= 1'b1;
            else if (take && hit) pend <= 1'b0;
        end
    end

endmodule
