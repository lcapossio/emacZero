// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// pcs100g_scrambler.v - Wide self-synchronizing scrambler / descrambler for
// 40/100GBASE-R (IEEE 802.3 clause 82.2.5, G(x) = 1 + x^39 + x^58)
//
// NB 64-bit payloads per cycle (block 0 first on the wire, bit 0 first in a
// block); the sync headers are not scrambled. One word is processed in each
// cycle in which en is high; the result is registered.
//
//   DESCRAMBLE = 1: out[i] = in[i] ^ in[i-39] ^ in[i-58]   (feed-forward)
//   DESCRAMBLE = 0: out[i] = in[i] ^ out[i-39] ^ out[i-58] (recursive)
//
// The recursive form chains up to W/39 XORs inside one word. POW (1, 2, 4
// or 8) trades that depth for LUTs, using G(x)^POW = 1 + x^(39 POW) +
// x^(58 POW) over GF(2):
//   out * G^POW = in * G^(POW-1)
// so out[i] = in'[i] ^ out[i - 39 POW] ^ out[i - 58 POW], where in' is the
// input filtered by G^(POW-1) (log2(POW) feed-forward XOR3 layers). The loop
// depth drops to about W / (39 POW). Needs 58 POW <= W.
// Verilog 2001
// =============================================================================

module pcs100g_scrambler #(
    parameter NB         = 8,     // 64-bit payloads per word
    parameter DESCRAMBLE = 0,
    parameter POW        = 4      // TX only: 1, 2, 4 or 8
) (
    input  wire              clk,
    input  wire              rst_n,
    input  wire              en,
    input  wire [64*NB-1:0]  din,
    output reg  [64*NB-1:0]  dout
);

    localparam W  = 64 * NB;
    localparam P  = (DESCRAMBLE != 0) ? 1 : POW;
    localparam HS = 58 * P;          // output history needed (TX)
    localparam HD = 58 * (P - 1);    // input history needed (TX, P > 1)
    localparam HX = (DESCRAMBLE != 0) ? 58 : ((HD > 0) ? HD : 1);

    reg [HX-1:0] dh;                  // last input bits, dh[HX-1] newest
    reg [W-1:0]  res;

    generate if (DESCRAMBLE != 0) begin : g_desc
        integer i;
        reg [W+57:0] e;
        always @* begin
            e = {din, dh};
            for (i = 0; i < W; i = i + 1)
                res[i] = e[58 + i] ^ e[58 + i - 39] ^ e[i];
        end
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                dh   <= {58{1'b1}};
                dout <= {W{1'b0}};
            end else if (en) begin
                dh   <= din[W-1:W-58];
                dout <= res;
            end
        end
    end else begin : g_scr
        // f[k]: input filtered by G^(2^k - 1), over index range
        // [-(58 (P - 2^k)) .. W-1], stored with offset HX
        integer i, k, step;
        reg [W+HX-1:0] f;
        reg [W+HX-1:0] g;
        reg [W+HS-1:0] s;
        always @* begin
            f = {din, dh};
            step = 1;
            for (k = 1; k < P; k = k * 2) begin
                g = f;
                for (i = 0; i < W + HX; i = i + 1)
                    if (i >= 58 * step)
                        g[i] = f[i] ^ f[i - 39 * step] ^ f[i - 58 * step];
                f = g;
                step = step * 2;
            end
            // s[HS + i] = out[i]; s[0..HS-1] = previous output tail
            s = {{W{1'b0}}, dout[W-1:W-HS]};
            for (i = 0; i < W; i = i + 1) begin
                s[HS + i] = f[HX + i] ^ s[HS + i - 39 * P] ^ s[HS + i - 58 * P];
                res[i] = s[HS + i];
            end
        end
        always @(posedge clk or negedge rst_n) begin
            if (!rst_n) begin
                // all-zero history: consistent for every POW (a history
                // that breaks out*G = in would persist when POW > 1)
                dh   <= {HX{1'b0}};
                dout <= {W{1'b0}};
            end else if (en) begin
                dh   <= din[W-1:W-HX];
                dout <= res;
            end
        end
    end endgenerate

endmodule
