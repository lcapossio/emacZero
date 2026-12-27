// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// zcu106_stream_top.v - 2500BASE-X line-rate test on the AMD ZCU106
//
//   SFP0 <-> GTH <-> PCS/PMA <-GMII-> sfp_stream_node 1
//    ||fiber
//   SFP1 <-> GTH <-> PCS/PMA <-GMII-> sfp_stream_node 2
//
// Each node is an eth_mac_sys running on the PCS/PMA userclk2 (312.5 MHz:
// system clock and GMII clocks), behind axis_wide_cdc with a 32-bit user port
// on 125 MHz, where a generator sends frames back to back and a checker
// verifies the other node's frames. Both directions run at once.
//
// Clocks: userclk2 from the GT (SFP0 core, shared with the SFP1 core);
// 125 MHz user clock from an MMCM on the 300 MHz user clock; 50 MHz control
// clock (300 / 6) for the GT watchdog and the PCS/PMA independent clock.
// Si570 reference clock (156.25 MHz) only; no auto-negotiation at 2.5G.
// Built by build_zcu106.tcl with -tclargs stream; the port list matches
// zcu106_top's loopback build so the same constraints apply. IIC and the DIP
// switch are unused.
//
// fcapz EIO (USER3). eio-write (synchronized into the user clock):
//   [0] node 1 run  [1] node 2 run  [2] clear  [13:3] frame length
//   (60..1514, set it while both nodes are stopped)  [14] SFP1 PCS/PMA reset
// eio-read: per node (node 1 at [207:0], node 2 at [415:208]):
//   [31:0] TX frames  [63:32] RX good  [95:64] RX bad  [127:96] RX lost
//   [175:128] RX good bytes  [207:176] good bytes in the last 2^28-cycle
//   window of the 125 MHz user clock;
//   then [431:416] SFP0 status_vector, [447:432] SFP1 status_vector,
//   [463:448] SFP0 link downs, [479:464] SFP1 link downs,
//   [511:480] userclk2 cycles per 2^22 clk_50 cycles,
//   [512] SFP0 GT reset done, [513] SFP1 GT reset done, [514] MAC out of
//   reset, [515] user clock MMCM locked,
//   [523:520] layout version 2, [535:524] marker 12'h108,
//   [567:536] node 1 RX duplicate / reordered frames, [599:568] node 2's,
//   [615:600] MAC / user resets since clear (counted on clk_50, so a GT
//   reset that zeroes every other counter still shows here).
//
// LEDs: 0 SFP0 link  1 SFP1 link  2 both GTs reset done  3 node 1 running
//       4 node 2 running  5 any bad, lost or out-of-order frame since clear  6 MAC out of
//       reset  7 userclk2 heartbeat
// Verilog 2001
// =============================================================================

module zcu106_stream_top (
    input  wire       USER_SI570_SYSCLK_P,
    input  wire       USER_SI570_SYSCLK_N,
    input  wire       CPU_RESET,          // active high

    input  wire       SFP_REFCLK_P,
    input  wire       SFP_REFCLK_N,
    output wire       SFP0_TX_P,
    output wire       SFP0_TX_N,
    input  wire       SFP0_RX_P,
    input  wire       SFP0_RX_N,
    output wire       SFP0_TX_DISABLE_B,
    output wire       SFP1_TX_P,
    output wire       SFP1_TX_N,
    input  wire       SFP1_RX_P,
    input  wire       SFP1_RX_N,
    output wire       SFP1_TX_DISABLE_B,

    output wire       IIC_SCL,
    inout  wire       IIC_SDA,

    input  wire       DIP_AN_DISABLE,
    output wire [7:0] LED
);

    assign IIC_SCL = 1'bz;
    assign IIC_SDA = 1'bz;
    assign SFP0_TX_DISABLE_B = 1'b1;
    assign SFP1_TX_DISABLE_B = 1'b1;

    // =========================================================================
    // Clocks: 50 MHz control (300 / 6), 125 MHz user (MMCM x5 / 12)
    // =========================================================================
    wire clk_300_ibuf, clk_50, clk_user;
    IBUFDS u_sysclk_ibuf (
        .I  (USER_SI570_SYSCLK_P),
        .IB (USER_SI570_SYSCLK_N),
        .O  (clk_300_ibuf)
    );
    BUFGCE_DIV #(.BUFGCE_DIVIDE(6)) u_clk_50_buf (
        .I   (clk_300_ibuf),
        .CE  (1'b1),
        .CLR (1'b0),
        .O   (clk_50)
    );

    wire mmcm_fb, mmcm_clk125, user_mmcm_locked;
    MMCME4_BASE #(
        .CLKIN1_PERIOD    (3.333),
        .CLKFBOUT_MULT_F  (5.0),
        .DIVCLK_DIVIDE    (1),
        .CLKOUT0_DIVIDE_F (12.0)
    ) u_user_mmcm (
        .CLKIN1   (clk_300_ibuf),
        .CLKFBIN  (mmcm_fb),
        .CLKFBOUT (mmcm_fb),
        .CLKFBOUTB(),
        .CLKOUT0  (mmcm_clk125),
        .CLKOUT0B (), .CLKOUT1 (), .CLKOUT1B (), .CLKOUT2 (), .CLKOUT2B (),
        .CLKOUT3  (), .CLKOUT3B (), .CLKOUT4 (), .CLKOUT5 (), .CLKOUT6 (),
        .LOCKED   (user_mmcm_locked),
        .PWRDWN   (1'b0),
        .RST      (CPU_RESET)
    );
    BUFG u_clk_user_buf (.I (mmcm_clk125), .O (clk_user));

    (* ASYNC_REG = "TRUE" *) reg [2:0] rst50_sync;
    always @(posedge clk_50 or posedge CPU_RESET) begin
        if (CPU_RESET) rst50_sync <= 3'b000;
        else           rst50_sync <= {rst50_sync[1:0], 1'b1};
    end
    wire rst50_n = rst50_sync[2];

    // =========================================================================
    // EIO outputs, synchronized into clk_50 (SFP1 reset) and clk_user
    // =========================================================================
    wire [15:0] ctrl;
    (* ASYNC_REG = "TRUE" *) reg [1:0] sfp1_rst_sync;
    always @(posedge clk_50) sfp1_rst_sync <= {sfp1_rst_sync[0], ctrl[14]};

    // =========================================================================
    // GT bring-up watchdog (as zcu106_top): pulse the PCS/PMA reset for 1 ms
    // every 2 s until the GT reports reset done.
    // =========================================================================
    localparam integer WD_PERIOD   = 100_000_000;
    localparam integer RESET_PULSE = 50_000;
    wire       gt_resetdone;
    (* ASYNC_REG = "TRUE" *) reg [2:0] gt_done_sync;
    reg [26:0] wd_cnt;
    reg        pcs_reset;
    always @(posedge clk_50) gt_done_sync <= {gt_done_sync[1:0], gt_resetdone};
    always @(posedge clk_50 or negedge rst50_n) begin
        if (!rst50_n) begin
            wd_cnt    <= 27'd0;
            pcs_reset <= 1'b1;
        end else if (gt_done_sync[2]) begin
            wd_cnt    <= 27'd0;
            pcs_reset <= 1'b0;
        end else begin
            wd_cnt    <= (wd_cnt == WD_PERIOD - 1) ? 27'd0 : wd_cnt + 27'd1;
            pcs_reset <= (wd_cnt < RESET_PULSE);
        end
    end

    // =========================================================================
    // PCS/PMA: 2500BASE-X on SFP0 (shared logic) and SFP1
    // =========================================================================
    wire        userclk2, gtrefclk, userclk, rxuserclk, rxuserclk2;
    wire        gt_mmcm_locked, pma_reset_out;
    wire [15:0] pcs0_status, pcs1_status;
    wire        lb_gt_resetdone;
    wire [7:0]  g0_txd, g0_rxd, g1_txd, g1_rxd;
    wire        g0_tx_en, g0_tx_er, g0_rx_dv, g0_rx_er;
    wire        g1_tx_en, g1_tx_er, g1_rx_dv, g1_rx_er;

    pcs_pma_2500basex u_pcs0 (
        .gtrefclk_p             (SFP_REFCLK_P),
        .gtrefclk_n             (SFP_REFCLK_N),
        .gtrefclk_out           (gtrefclk),
        .txn                    (SFP0_TX_N),
        .txp                    (SFP0_TX_P),
        .rxn                    (SFP0_RX_N),
        .rxp                    (SFP0_RX_P),
        .independent_clock_bufg (clk_50),
        .userclk_out            (userclk),
        .userclk2_out           (userclk2),
        .rxuserclk_out          (rxuserclk),
        .rxuserclk2_out         (rxuserclk2),
        .gtpowergood            (),
        .resetdone              (gt_resetdone),
        .pma_reset_out          (pma_reset_out),
        .mmcm_locked_out        (gt_mmcm_locked),
        .gmii_txd               (g0_txd),
        .gmii_tx_en             (g0_tx_en),
        .gmii_tx_er             (g0_tx_er),
        .gmii_rxd               (g0_rxd),
        .gmii_rx_dv             (g0_rx_dv),
        .gmii_rx_er             (g0_rx_er),
        .gmii_isolate           (),
        .configuration_vector   (5'b00000),
        .status_vector          (pcs0_status),
        .reset                  (pcs_reset),
        .signal_detect          (1'b1)
    );

    pcs_pma_2500basex_ns u_pcs1 (
        .gtrefclk               (gtrefclk),
        .txn                    (SFP1_TX_N),
        .txp                    (SFP1_TX_P),
        .rxn                    (SFP1_RX_N),
        .rxp                    (SFP1_RX_P),
        .independent_clock_bufg (clk_50),
        .txoutclk               (),
        .gtpowergood            (),
        .rxoutclk               (),
        .resetdone              (lb_gt_resetdone),
        .cplllock               (),
        .mmcm_reset             (),
        .userclk                (userclk),
        .userclk2               (userclk2),
        .pma_reset              (pma_reset_out),
        .mmcm_locked            (gt_mmcm_locked),
        .rxuserclk              (rxuserclk),
        .rxuserclk2             (rxuserclk2),
        .gmii_txd               (g1_txd),
        .gmii_tx_en             (g1_tx_en),
        .gmii_tx_er             (g1_tx_er),
        .gmii_rxd               (g1_rxd),
        .gmii_rx_dv             (g1_rx_dv),
        .gmii_rx_er             (g1_rx_er),
        .gmii_isolate           (),
        .configuration_vector   (5'b00000),
        .status_vector          (pcs1_status),
        .reset                  (pcs_reset | sfp1_rst_sync[1]),
        .signal_detect          (1'b1)
    );

    // =========================================================================
    // Resets: released once the GT is up and both MMCMs are locked; one copy
    // per clock (userclk2 for the MACs, clk_user for the user side).
    // =========================================================================
    (* ASYNC_REG = "TRUE" *) reg [1:0] gt_locked_sync, pma_rst_sync, user_lock_sync;
    reg rst_async_n;
    always @(posedge clk_50 or negedge rst50_n) begin
        if (!rst50_n) begin
            gt_locked_sync <= 2'b00;
            pma_rst_sync   <= 2'b11;
            user_lock_sync <= 2'b00;
            rst_async_n    <= 1'b0;
        end else begin
            gt_locked_sync <= {gt_locked_sync[0], gt_mmcm_locked};
            pma_rst_sync   <= {pma_rst_sync[0],   pma_reset_out};
            user_lock_sync <= {user_lock_sync[0], user_mmcm_locked};
            rst_async_n    <= gt_done_sync[2] & gt_locked_sync[1] &
                              ~pma_rst_sync[1] & user_lock_sync[1];
        end
    end
    (* ASYNC_REG = "TRUE" *) reg [2:0] mac_rst_sync, user_rst_sync;
    always @(posedge userclk2 or negedge rst_async_n) begin
        if (!rst_async_n) mac_rst_sync <= 3'b000;
        else              mac_rst_sync <= {mac_rst_sync[1:0], 1'b1};
    end
    always @(posedge clk_user or negedge rst_async_n) begin
        if (!rst_async_n) user_rst_sync <= 3'b000;
        else              user_rst_sync <= {user_rst_sync[1:0], 1'b1};
    end
    wire mac_rst_n  = mac_rst_sync[2];
    wire user_rst_n = user_rst_sync[2];

    // EIO controls into clk_user. The frame length is multi-bit: the host
    // changes it only while both nodes are stopped, and each node latches it
    // at the start of a frame.
    (* ASYNC_REG = "TRUE" *) reg [2:0]  ctl_s1, ctl_s2;
    (* ASYNC_REG = "TRUE" *) reg [10:0] len_s1, len_s2;
    always @(posedge clk_user) begin
        ctl_s1 <= ctrl[2:0];  ctl_s2 <= ctl_s1;
        len_s1 <= ctrl[13:3]; len_s2 <= len_s1;
    end

    // =========================================================================
    // Stream nodes
    // =========================================================================
    wire [31:0] n1_tx, n1_good, n1_bad, n1_lost, n1_seqerr, n1_win;
    wire [31:0] n2_tx, n2_good, n2_bad, n2_lost, n2_seqerr, n2_win;
    wire [47:0] n1_bytes, n2_bytes;

    sfp_stream_node #(.NODE_ID(8'h01), .PEER_ID(8'h02)) u_node1 (
        .user_clk   (clk_user),
        .user_rst_n (user_rst_n),
        .mac_clk    (userclk2),
        .mac_rst_n  (mac_rst_n),
        .run        (ctl_s2[0]),
        .clear      (ctl_s2[2]),
        .len        (len_s2),
        .gmii_txd   (g0_txd),
        .gmii_tx_en (g0_tx_en),
        .gmii_tx_er (g0_tx_er),
        .gmii_rxd   (g0_rxd),
        .gmii_rx_dv (g0_rx_dv),
        .gmii_rx_er (g0_rx_er),
        .tx_frames  (n1_tx),
        .rx_good    (n1_good),
        .rx_bad     (n1_bad),
        .rx_lost    (n1_lost),
        .rx_seqerr  (n1_seqerr),
        .rx_bytes   (n1_bytes),
        .win_bytes  (n1_win)
    );

    sfp_stream_node #(.NODE_ID(8'h02), .PEER_ID(8'h01)) u_node2 (
        .user_clk   (clk_user),
        .user_rst_n (user_rst_n),
        .mac_clk    (userclk2),
        .mac_rst_n  (mac_rst_n),
        .run        (ctl_s2[1]),
        .clear      (ctl_s2[2]),
        .len        (len_s2),
        .gmii_txd   (g1_txd),
        .gmii_tx_en (g1_tx_en),
        .gmii_tx_er (g1_tx_er),
        .gmii_rxd   (g1_rxd),
        .gmii_rx_dv (g1_rx_dv),
        .gmii_rx_er (g1_rx_er),
        .tx_frames  (n2_tx),
        .rx_good    (n2_good),
        .rx_bad     (n2_bad),
        .rx_lost    (n2_lost),
        .rx_seqerr  (n2_seqerr),
        .rx_bytes   (n2_bytes),
        .win_bytes  (n2_win)
    );

    // =========================================================================
    // Link-down counters and userclk2 meter (userclk2)
    // =========================================================================
    (* ASYNC_REG = "TRUE" *) reg [1:0] clr_sync_g;
    always @(posedge userclk2) clr_sync_g <= {clr_sync_g[0], ctrl[2]};
    reg        link0_q, link1_q;
    reg [15:0] link0_downs, link1_downs;
    always @(posedge userclk2 or negedge mac_rst_n) begin
        if (!mac_rst_n) begin
            link0_q     <= 1'b0;
            link1_q     <= 1'b0;
            link0_downs <= 16'd0;
            link1_downs <= 16'd0;
        end else begin
            link0_q <= pcs0_status[0];
            link1_q <= pcs1_status[0];
            if (clr_sync_g[1]) begin
                link0_downs <= 16'd0;
                link1_downs <= 16'd0;
            end else begin
                if (link0_q && !pcs0_status[0]) link0_downs <= link0_downs + 16'd1;
                if (link1_q && !pcs1_status[0]) link1_downs <= link1_downs + 16'd1;
            end
        end
    end

    reg [21:0] fm_div = 22'd0;
    reg        fm_tog = 1'b0;
    always @(posedge clk_50) begin
        fm_div <= fm_div + 22'd1;
        if (fm_div == 22'h3FFFFF) fm_tog <= ~fm_tog;
    end
    (* ASYNC_REG = "TRUE" *) reg [2:0] fm_sync = 3'd0;
    reg [31:0] fm_cnt = 32'd0, fm_meas = 32'd0;
    always @(posedge userclk2) begin
        fm_sync <= {fm_sync[1:0], fm_tog};
        if (fm_sync[2] != fm_sync[1]) begin
            fm_meas <= fm_cnt;
            fm_cnt  <= 32'd1;
        end else if (fm_cnt != 32'hFFFFFFFF) begin
            fm_cnt  <= fm_cnt + 32'd1;
        end
    end

    // =========================================================================
    // Reset counter (clk_50): each fall of rst_async_n (a GT, lock or PMA
    // reset taking the MACs and user logic down) after the first rise. The
    // EIO clear zeroes it; nothing on userclk2 or clk_user can.
    // =========================================================================
    (* ASYNC_REG = "TRUE" *) reg [1:0] clr_sync_50;
    reg        rst_async_q;
    reg [15:0] mac_resets;
    always @(posedge clk_50 or negedge rst50_n) begin
        if (!rst50_n) begin
            clr_sync_50 <= 2'b00;
            rst_async_q <= 1'b0;
            mac_resets  <= 16'd0;
        end else begin
            clr_sync_50 <= {clr_sync_50[0], ctrl[2]};
            rst_async_q <= rst_async_n;
            if (clr_sync_50[1])
                mac_resets <= 16'd0;
            else if (rst_async_q && !rst_async_n && mac_resets != 16'hFFFF)
                mac_resets <= mac_resets + 16'd1;
        end
    end

    // =========================================================================
    // EIO
    // =========================================================================
    fcapz_eio_xilinxus #(
        .IN_W  (616),
        .OUT_W (16),
        .CHAIN (3)
    ) u_eio (
        .probe_in  ({mac_resets, n2_seqerr, n1_seqerr, 12'h108, 4'd2, 4'd0,
                     user_mmcm_locked, mac_rst_n, lb_gt_resetdone, gt_resetdone,
                     fm_meas, link1_downs, link0_downs, pcs1_status, pcs0_status,
                     n2_win, n2_bytes, n2_lost, n2_bad, n2_good, n2_tx,
                     n1_win, n1_bytes, n1_lost, n1_bad, n1_good, n1_tx}),
        .probe_out (ctrl)
    );

    // =========================================================================
    // LEDs
    // =========================================================================
    reg [26:0] heartbeat = 27'd0;
    always @(posedge userclk2) heartbeat <= heartbeat + 27'd1;
    assign LED[0] = pcs0_status[0];
    assign LED[1] = pcs1_status[0];
    assign LED[2] = gt_resetdone && lb_gt_resetdone;
    assign LED[3] = ctl_s2[0];
    assign LED[4] = ctl_s2[1];
    assign LED[5] = (n1_bad | n1_lost | n1_seqerr | n2_bad | n2_lost | n2_seqerr) != 32'd0;
    assign LED[6] = mac_rst_n;
    assign LED[7] = heartbeat[26];

endmodule
