// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
//
// Read-only AXI4-Lite access from one JTAG bridge to the CSRs of four MAC
// lanes. Port N's CSRs sit at 0x100 * N. Each lane's address setup owns its
// MAC's write channel, so every write gets SLVERR and changes nothing. A
// read of a port whose MAC is in reset, or beyond the four ports, gets
// SLVERR with data 0xDEADBEEF, so the bridge never waits on a held MAC.

module fmc_csr_read_mux (
    input  wire         clk,
    input  wire         rst_n,
    input  wire [3:0]   mac_reset_n,
    // From the bridge
    input  wire         s_awvalid,
    output wire         s_awready,
    input  wire         s_wvalid,
    output wire         s_wready,
    output wire [1:0]   s_bresp,
    output wire         s_bvalid,
    input  wire         s_bready,
    input  wire [31:0]  s_araddr,
    input  wire         s_arvalid,
    output wire         s_arready,
    output wire [31:0]  s_rdata,
    output wire [1:0]   s_rresp,
    output wire         s_rvalid,
    input  wire         s_rready,
    // To the lanes, port 0 in the low bits
    output wire [7:0]   m_araddr,
    output wire [3:0]   m_arvalid,
    input  wire [3:0]   m_arready,
    input  wire [127:0] m_rdata,
    input  wire [7:0]   m_rresp,
    input  wire [3:0]   m_rvalid,
    output wire [3:0]   m_rready
);
    reg aw_seen, w_seen;
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            aw_seen <= 0;
            w_seen <= 0;
        end else if (s_bvalid && s_bready) begin
            aw_seen <= 0;
            w_seen <= 0;
        end else begin
            if (s_awvalid) aw_seen <= 1;
            if (s_wvalid) w_seen <= 1;
        end
    assign s_awready = !aw_seen;
    assign s_wready = !w_seen;
    assign s_bvalid = aw_seen && w_seen;
    assign s_bresp = 2'b10;

    localparam [1:0] RD_IDLE = 0, RD_ADDR = 1, RD_DATA = 2, RD_ERROR = 3;
    reg [1:0] state, port;
    reg [7:0] addr;
    wire port_up = mac_reset_n[port];
    always @(posedge clk or negedge rst_n)
        if (!rst_n) begin
            state <= RD_IDLE;
            port <= 0;
            addr <= 0;
        end else case (state)
            RD_IDLE: if (s_arvalid) begin
                port <= s_araddr[9:8];
                addr <= s_araddr[7:0];
                state <= s_araddr[31:10] == 0 && mac_reset_n[s_araddr[9:8]] ? RD_ADDR : RD_ERROR;
            end
            RD_ADDR:
                if (!port_up) state <= RD_ERROR;
                else if (m_arready[port]) state <= RD_DATA;
            RD_DATA:
                if (!port_up) state <= RD_ERROR;
                else if (m_rvalid[port] && s_rready) state <= RD_IDLE;
            RD_ERROR: if (s_rready) state <= RD_IDLE;
        endcase

    assign s_arready = state == RD_IDLE;
    assign m_araddr = addr;
    genvar i;
    generate
        for (i = 0; i < 4; i = i + 1) begin : gen_select
            assign m_arvalid[i] = state == RD_ADDR && port == i;
            assign m_rready[i] = state == RD_DATA && port == i && s_rready;
        end
    endgenerate
    assign s_rvalid = state == RD_ERROR || (state == RD_DATA && port_up && m_rvalid[port]);
    assign s_rdata = state == RD_ERROR ? 32'hdead_beef : m_rdata[32*port +: 32];
    assign s_rresp = state == RD_ERROR ? 2'b10 : m_rresp[2*port +: 2];
endmodule
