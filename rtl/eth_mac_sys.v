// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Leonardo Capossio - bard0 design
// =============================================================================
// eth_mac_sys.v - Ethernet MAC System Wrapper
// Integrates eth_mac + AXI4-Lite CSR + statistics + MDIO + PHY selection
// Verilog 2001
// =============================================================================
//
// PHY_INTERFACE selects the media interface:
//   "MII"   10/100 only.   mii_if.v + mii_tx_saf.v (CDC + nibble conversion).
//   "GMII"  1000 Mbps only. gmii_cdc.v + gmii_if.v (CDC + registered SDR I/O).
//   "RGMII" 10/100/1G.     gmii_cdc.v + rgmii_if.v (CDC + DDR I/O).
//
// GMII is a 1000 Mbps-only interface by definition - a tri-speed PHY exposing
// GMII falls back to 4-bit MII at 10/100, which is the "MII" mode above. The
// GMII branch therefore pins gmii_cdc's pacing to 1G and ignores cfg_speed's
// speed field. Its main use is feeding a vendor 1G PCS/PMA core (SGMII /
// 1000BASE-X), which presents a GMII bus rather than PHY pins.
//
// System clock and 1G: the datapath moves one byte per clk. At 1000 Mbps the
// PHY delivers one byte per 8 ns, so clk must be at least 125 MHz or the RX
// CDC FIFO falls behind under sustained traffic and drops frames (at 100 MHz a
// back-to-back 1518-byte stream loses ~3 us per frame). The 12-byte IFG and
// the preamble leave ~11 clk cycles of slack per frame at exactly 125 MHz,
// which absorbs a ppm offset between clk and the PHY clock. Set CLK_FREQ_HZ to
// the real clk frequency: a build that can run at 1G (GMII, or RGMII with
// RGMII_SPEEDS other than "10_100") fails elaboration below 125 MHz, and the
// PAUSE-quantum and MDC dividers are derived from it.
//
// 2.5G: GMII_LINE_RATE = 2500 marks a GMII build whose media clock runs at
// 312.5 MHz (one byte per clock, e.g. a 2500BASE-X PCS/PMA core). The datapath
// is unchanged; only the PAUSE quantum (512 bit times = 204.8 ns) differs.
// clk still moves one byte per cycle, so wire-rate 2.5G needs clk at
// 312.5 MHz too; a slower clk caps throughput at one byte per clk. To keep
// the user logic slower and wider, put axis_wide_cdc in front of the AXIS
// ports (e.g. 32 bits at 125 MHz).
// =============================================================================

module eth_mac_sys #(
    parameter PHY_INTERFACE     = "MII",  // "MII", "GMII" or "RGMII"
    parameter MCAST_HASH_FILTER = 0,      // 1 = enable 64-bit multicast hash filter
    parameter MAX_FRAME         = 1518,   // standard; up to 9018 for jumbo (RGMII/GMII)
    // RX AXIS buffer depth (address width). Defaults to hold one full
    // MAX_FRAME frame so a jumbo frame can be absorbed under sustained
    // downstream backpressure, with a 2048-byte (addr-width 11) floor for
    // standard frames. Override smaller to save BRAM when the downstream sink
    // never stalls for a full frame.
    parameter RX_AXIS_ADDR_WIDTH = ($clog2(MAX_FRAME) > 11) ? $clog2(MAX_FRAME) : 11,
    // Checksum offload (IPv4 header, TCP, UDP, ICMP, ICMPv6; IPv4 and IPv6;
    // one optional VLAN tag). 1 = synthesize the TX inserter (tx_csum_off,
    // CTRL[7] turns insertion on) / the RX checker (in eth_mac_rx, CTRL[9]
    // turns dropping on).
    parameter TX_CSUM_OFFLOAD   = 0,
    parameter RX_CSUM_OFFLOAD   = 0,
    // GMII/RGMII CDC FIFO storage: "BLOCK" (block RAM) or "DISTRIBUTED"
    // (LUTRAM). Jumbo depths need "BLOCK" to fit and close timing.
    parameter CDC_RAM_STYLE     = "BLOCK",
    // Frequency of clk in Hz. Must be >= 125 MHz for any build that can run
    // at 1G (see header); sets the PAUSE-quantum and MDC dividers.
    parameter CLK_FREQ_HZ       = 100_000_000,
    // RGMII speeds to synthesize: "ALL", "1G_ONLY" or "10_100". "10_100"
    // removes 1G, and with it the 125 MHz clk requirement.
    parameter RGMII_SPEEDS      = "ALL",
    parameter MII_DEBUG         = 0,
    // 0 (default) = CTRL resets with tx_en and rx_en clear: the core neither
    // sends nor delivers frames until software has programmed the MAC address
    // and set them. 1 = both set at reset, so TX and RX run without software
    // (the pre-0.3 behaviour, for designs with no CPU).
    parameter TXRX_EN_AT_RESET  = 0,
    // GMII line rate in Mb/s: 1000, or 2500 (GMII only). Sets the PAUSE
    // quantum; see header. Last, so positional instantiations keep working.
    parameter GMII_LINE_RATE    = 1000
)(
    input  wire        clk,           // system clock, CLK_FREQ_HZ
    input  wire        rst_n,

    // ---- AXI4-Lite CSR slave (8-bit address: 0x00-0x98 used) ----
    input  wire [7:0]  s_axi_awaddr,
    input  wire        s_axi_awvalid,
    output wire        s_axi_awready,
    input  wire [31:0] s_axi_wdata,
    input  wire [3:0]  s_axi_wstrb,
    input  wire        s_axi_wvalid,
    output wire        s_axi_wready,
    output wire [1:0]  s_axi_bresp,
    output wire        s_axi_bvalid,
    input  wire        s_axi_bready,
    input  wire [7:0]  s_axi_araddr,
    input  wire        s_axi_arvalid,
    output wire        s_axi_arready,
    output wire [31:0] s_axi_rdata,
    output wire [1:0]  s_axi_rresp,
    output wire        s_axi_rvalid,
    input  wire        s_axi_rready,

    // ---- AXI4-Stream TX slave ----
    input  wire [7:0]  s_axis_tdata,
    input  wire        s_axis_tvalid,
    output wire        s_axis_tready,
    input  wire        s_axis_tlast,

    // ---- AXI4-Stream RX master ----
    output wire [7:0]  m_axis_tdata,
    output wire        m_axis_tvalid,
    input  wire        m_axis_tready,
    output wire        m_axis_tlast,
    output wire        m_axis_terror,
    output wire        m_axis_tsof,

    // ---- MII PHY pins (active when PHY_INTERFACE="MII") ----
    output wire [3:0]  mii_txd,
    output wire        mii_tx_en,
    input  wire        mii_tx_clk,
    input  wire [3:0]  mii_rxd,
    input  wire        mii_rx_dv,
    input  wire        mii_rx_er,
    input  wire        mii_rx_clk,
    input  wire        mii_col,
    input  wire        mii_crs,

    // ---- RGMII PHY pins (active when PHY_INTERFACE="RGMII") ----
    input  wire        clk_125,
    input  wire        clk_125_90,    // 90 deg; TXC clock when 1G is built
    input  wire        clk_25,        // unused, kept for compatibility
    input  wire        clk_2_5,       // unused, kept for compatibility
    output wire [3:0]  rgmii_txd,
    output wire        rgmii_tx_ctl,
    output wire        rgmii_txc,
    input  wire [3:0]  rgmii_rxd,
    input  wire        rgmii_rx_ctl,
    input  wire        rgmii_rxc,

    // ---- GMII PHY pins (active when PHY_INTERFACE="GMII") ----
    // Prefixed phy_gmii_* to stay distinct from the internal GMII bus wires
    // below. Uses clk_125 from the RGMII clock group above; clk_125_90 is
    // RGMII-only and unused on the GMII branch.
    output wire [7:0]  phy_gmii_txd,
    output wire        phy_gmii_tx_en,
    output wire        phy_gmii_tx_er,
    output wire        phy_gmii_txc,
    input  wire        phy_gmii_rx_clk,
    input  wire [7:0]  phy_gmii_rxd,
    input  wire        phy_gmii_rx_dv,
    input  wire        phy_gmii_rx_er,

    // ---- MDIO ----
    output wire        mdc,
    input  wire        mdio_i,
    output wire        mdio_o,
    output wire        mdio_oe,

    // ---- Demo L3 config (IP_ADDR CSR @ 0x40; drives a board-level L3 stack) ----
    output wire [31:0] cfg_ip_addr,

    // ---- Interrupt ----
    output wire        irq
);

    // =========================================================================
    // CSR outputs
    // =========================================================================
    wire        cfg_tx_en;
    wire        cfg_rx_en;
    wire        cfg_promisc;
    wire [1:0]  cfg_speed;        // 00=1G, 01=100M, 10=10M
    wire        cfg_full_duplex;
    wire        cfg_jumbo_en;
    wire        cfg_tx_csum_off;
    wire        cfg_passthrough;
    wire        cfg_rx_csum_off;
    wire [47:0] cfg_mac_addr;
    wire [63:0] cfg_mcast_hash_table;

    // PAUSE
    wire        cfg_pause_rx_en;
    wire        cfg_pause_tx_send;
    wire [15:0] cfg_pause_tx_quanta;
    wire        cfg_pause_auto_en;
    wire [19:0] cfg_pause_xoff;
    wire [19:0] cfg_pause_xon;
    wire [15:0] cfg_pause_refresh;
    wire        sts_pause_auto_active;
    wire        sts_pause_auto_err;
    wire        sts_pause_tx_pending;
    wire [RX_AXIS_ADDR_WIDTH:0] rx_fifo_level;
    wire [31:0] stat_pause_rx_cnt;
    wire [31:0] stat_pause_tx_cnt;
    wire        stat_clr_pause;
    wire        tx_paused;
    wire [7:0]  pause_tdata;
    wire        pause_tvalid;
    wire        pause_tready;
    wire        pause_tlast;

    // MDIO CSR <-> mdio_master
    wire        mdio_go;
    wire        mdio_write;
    wire [4:0]  mdio_phy_addr;
    wire [4:0]  mdio_reg_addr;
    wire [15:0] mdio_wdata_csr;
    wire [15:0] mdio_rdata_csr;
    wire        mdio_c45_en;
    wire [1:0]  mdio_c45_op;
    wire        mdio_done;

    // Stats
    wire [31:0] stat_tx_frame_cnt;
    wire [31:0] stat_tx_byte_cnt;
    wire [31:0] stat_rx_frame_cnt;
    wire [31:0] stat_rx_byte_cnt;
    wire [31:0] stat_rx_err_cnt;
    wire [31:0] stat_rx_err_align_cnt;
    wire [31:0] stat_rx_err_overflow_cnt;
    wire [31:0] stat_rx_err_oversize_cnt;
    wire [31:0] stat_rx_bcast_cnt;
    wire [31:0] stat_rx_mcast_cnt;
    wire [31:0] stat_rx_size_64_cnt;
    wire [31:0] stat_rx_size_65_127_cnt;
    wire [31:0] stat_rx_size_128_255_cnt;
    wire [31:0] stat_rx_size_256_511_cnt;
    wire [31:0] stat_rx_size_512_1023_cnt;
    wire [31:0] stat_rx_size_1024_1518_cnt;
    wire [31:0] stat_rx_size_jumbo_cnt;
    wire [31:0] stat_rx_drop_cnt;
    wire [31:0] stat_rx_err_csum_cnt;

    // RX classification bus (from eth_mac_rx)
    wire        rx_stat_done;
    wire [13:0] rx_stat_len;
    wire        rx_stat_err_fcs;
    wire        rx_stat_err_align;
    wire        rx_stat_err_overflow;
    wire        rx_stat_err_oversize;
    wire        rx_stat_err_csum;
    wire        rx_stat_is_bcast;
    wire        rx_stat_is_mcast;
    wire        rx_stat_drop;

    wire        stat_clr_tx;
    wire        stat_clr_rx;

    // Status
    wire        tx_active;
    wire        tx_wire_busy;     // our frame is at the PHY interface (eth_pause)
    wire        tx_wire_data_busy; // the same, data frames only
    wire        tx_fifo_busy;
    wire [12:0] tx_fifo_level;
    wire [15:0] dbg_mii_tx_saf;   // mii_tx_saf read-side debug (0 on RGMII)

    // MDIO busy tracking
    reg         mdio_busy_r;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)       mdio_busy_r <= 1'b0;
        else if (mdio_go) mdio_busy_r <= 1'b1;
        else if (mdio_done) mdio_busy_r <= 1'b0;
    end

    // =========================================================================
    // Internal GMII bus (sys_clk domain)
    // TX-side GMII now lives inside the RGMII generate branch (the MII branch
    // frames on the media clock in mii_tx_saf), so only the RX bus is top-level.
    // tx_byte_ev / tx_frame_done_ev are the per-PHY TX events fed to eth_stats;
    // tx_byte_ev2 / tx_frame_done_ev2 are those of the GMII/RGMII control-frame
    // framer, which runs alongside the data framer (0 on MII).
    // =========================================================================
    wire       tx_byte_ev;        // 1 pulse per wire byte transmitted (sys_clk)
    wire       tx_frame_done_ev;  // 1 pulse per transmitted frame (sys_clk)
    wire       tx_byte_ev2;
    wire       tx_frame_done_ev2;
    wire [7:0] gmii_rxd;
    wire       gmii_rx_dv;
    wire       gmii_rx_er;
    // PAUSE frames recognized by the eth_pause_rx in the PHY branch, on the
    // receive stream ahead of the RX FIFO (PHY receive clock domain).
    wire        rx_pause_tgl;
    wire [15:0] rx_pause_quanta;

    // =========================================================================
    // TX/RX gating
    // =========================================================================
    // TX gating: while TX is disabled, s_axis_tready is held low and tvalid
    // is masked from the core. CTRL[0] takes effect only between frames of
    // s_axis: tx_en_eff follows cfg_tx_en when no frame is part-way accepted,
    // so a frame the source is part-way through when TX is disabled is still
    // taken whole (a pause mid-frame would underrun the cut-through framer,
    // which aborts the frame and later sends its rest as a new frame). Nor
    // does tx_en_eff fall while a first beat is offered and not yet taken
    // (tx_hold), so tvalid into the core never drops before a handshake;
    // that frame is then taken whole too.
    reg        tx_en_eff;          // CTRL[0] as applied to the current frame
    reg        tx_mid;             // an s_axis frame is part-way accepted
    wire       tx_mid_next = (s_axis_tvalid && s_axis_tready) ?
                             !s_axis_tlast : tx_mid;
    wire       tx_hold     = s_axis_tvalid && tx_en_eff && !s_axis_tready;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_mid    <= 1'b0;
            tx_en_eff <= (TXRX_EN_AT_RESET != 0);  // CTRL[0] reset value
        end else begin
            tx_mid <= tx_mid_next;
            if (!tx_mid_next && !tx_hold)
                tx_en_eff <= cfg_tx_en;
        end
    end
    wire       s_axis_tvalid_gated = s_axis_tvalid & tx_en_eff;

    // =========================================================================
    // Optional TX checksum offload.
    // TX_CSUM_OFFLOAD=0 removes the frame-buffering checksum inserter from
    // synthesis; CTRL[7] then reads/writes normally but has no datapath effect.
    // TX_CSUM_OFFLOAD=1 sends every frame through the inserter, which stores
    // each frame whole (one MAX_FRAME of buffer) and fills in its checksums
    // when CTRL[7] was set at the frame's first byte. The path never switches
    // while a frame is in flight, so CTRL[7] may change at any time.
    // =========================================================================
    wire [7:0] user_tx_tdata;
    wire       user_tx_tvalid;
    wire       user_tx_tlast;
    wire       user_tx_tready;

    generate
        if (TX_CSUM_OFFLOAD != 0) begin : gen_tx_csum
            wire csum_s_tready;

            tx_csum_off #(.MAX_FRAME(MAX_FRAME)) u_tx_csum (
                .clk           (clk),
                .rst_n         (rst_n),
                .enable        (cfg_tx_csum_off),
                .s_axis_tdata  (s_axis_tdata),
                .s_axis_tvalid (s_axis_tvalid_gated),
                .s_axis_tready (csum_s_tready),
                .s_axis_tlast  (s_axis_tlast),
                .m_axis_tdata  (user_tx_tdata),
                .m_axis_tvalid (user_tx_tvalid),
                .m_axis_tready (user_tx_tready),
                .m_axis_tlast  (user_tx_tlast)
            );

            assign s_axis_tready = csum_s_tready & tx_en_eff;
        end else begin : gen_no_tx_csum
            assign user_tx_tdata  = s_axis_tdata;
            assign user_tx_tvalid = s_axis_tvalid_gated;
            assign user_tx_tlast  = s_axis_tlast;
            assign s_axis_tready  = user_tx_tready & tx_en_eff;
        end
    endgenerate

    // RX gating: while RX is disabled, tvalid is masked and the MAC's own
    // stream is drained (tready forced high). CTRL[1] takes effect only
    // between frames of that stream: rx_en_eff follows cfg_rx_en when no
    // frame is part-way through, so a frame in flight when RX is disabled is
    // still delivered whole, and one in flight when RX is enabled is drained
    // whole; the consumer never sees a frame without its start or its tlast.
    // Nor does rx_en_eff fall while a beat is offered and not yet taken
    // (rx_hold): AXI-Stream does not let tvalid drop before the handshake.
    wire [7:0] m_axis_tdata_mac;
    wire       m_axis_tvalid_mac;
    wire       m_axis_tlast_mac;
    wire       m_axis_terror_mac;
    wire       m_axis_tsof_mac;
    reg        rx_en_eff;          // CTRL[1] as applied to the current frame
    reg        rx_mid;             // a MAC-side frame is part-way through
    wire       m_axis_tready_mac = rx_en_eff ? m_axis_tready : 1'b1;
    wire       rx_mid_next = (m_axis_tvalid_mac && m_axis_tready_mac) ?
                             !m_axis_tlast_mac : rx_mid;
    wire       rx_hold     = m_axis_tvalid_mac && rx_en_eff && !m_axis_tready;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rx_mid    <= 1'b0;
            rx_en_eff <= (TXRX_EN_AT_RESET != 0);  // CTRL[1] reset value
        end else begin
            rx_mid <= rx_mid_next;
            if (!rx_mid_next && !rx_hold)
                rx_en_eff <= cfg_rx_en;
        end
    end

    assign m_axis_tdata  = m_axis_tdata_mac;
    assign m_axis_tvalid = m_axis_tvalid_mac & rx_en_eff;
    assign m_axis_tlast  = m_axis_tlast_mac;
    assign m_axis_terror = m_axis_terror_mac;
    assign m_axis_tsof   = m_axis_tsof_mac;

    // =========================================================================
    // MAC TX framer is instantiated per-PHY below:
    //   - MII:  mii_tx_saf   (store-and-forward, single frame FIFO, media-clk
    //           framer; tolerates AXIS bubbles - no cut-through underrun)
    //   - GMII / RGMII: eth_mac_tx (cut-through framer) -> gmii_cdc
    // User frames (user_tx_*) take the data path and eth_pause's PAUSE frames
    // (pause_*) a separate control path to the media side, which sends a
    // control frame ahead of queued data frames and holds data frames that
    // have not started while tx_paused (802.3 Annex 31B). Each branch drives
    // tx_active / tx_fifo_busy / tx_byte_ev(2) / tx_frame_done_ev(2) /
    // user_tx_tready / pause_tready.
    // =========================================================================

    // =========================================================================
    // MAC RX - strips preamble/SFD, validates CRC
    // =========================================================================
    // With jumbo_en, RX accepts up to MAX_FRAME wire bytes (FCS included),
    // the size the RX FIFOs here are built for.
    eth_mac_rx #(
        .MCAST_HASH_FILTER   (MCAST_HASH_FILTER),
        .AXIS_FIFO_ADDR_WIDTH(RX_AXIS_ADDR_WIDTH),
        .MAX_FRAME_JUMBO     (MAX_FRAME),
        .RX_CSUM_OFFLOAD     (RX_CSUM_OFFLOAD)
    ) u_mac_rx (
        .clk              (clk),
        .rst_n            (rst_n),
        .gmii_rxd         (gmii_rxd),
        .gmii_rx_dv       (gmii_rx_dv),
        .gmii_rx_er       (gmii_rx_er),
        .our_mac          (cfg_mac_addr),
        .promisc          (cfg_promisc),
        .passthrough      (cfg_passthrough),
        .jumbo_en         (cfg_jumbo_en),
        .rx_csum_en       (cfg_rx_csum_off),
        .mcast_hash_table (cfg_mcast_hash_table),
        .m_axis_tdata     (m_axis_tdata_mac),
        .m_axis_tvalid    (m_axis_tvalid_mac),
        .m_axis_tready    (m_axis_tready_mac),
        .m_axis_tlast     (m_axis_tlast_mac),
        .m_axis_terror    (m_axis_terror_mac),
        .m_axis_tsof      (m_axis_tsof_mac),
        .stat_done         (rx_stat_done),
        .stat_len          (rx_stat_len),
        .stat_err_fcs      (rx_stat_err_fcs),
        .stat_err_align    (rx_stat_err_align),
        .stat_err_overflow (rx_stat_err_overflow),
        .stat_err_oversize (rx_stat_err_oversize),
        .stat_err_csum     (rx_stat_err_csum),
        .stat_is_bcast     (rx_stat_is_bcast),
        .stat_is_mcast     (rx_stat_is_mcast),
        .stat_drop         (rx_stat_drop),
        .rx_fifo_level     (rx_fifo_level)
    );

    // =========================================================================
    // 802.3x PAUSE flow control
    // =========================================================================
    // GMII is 1000 Mbps only, so the writable CSR speed field must not reach
    // speed-dependent logic on that branch. eth_pause scales its pause-quantum
    // prescaler from cfg_speed; a CSR write selecting 10M would otherwise
    // stretch received PAUSE quanta ~100x while the datapath keeps running at
    // 1G. The GMII branch ties gmii_cdc's pacing to 1G for the same reason.
    wire [1:0] cfg_speed_eff = (PHY_INTERFACE == "GMII") ? 2'b00 : cfg_speed;

    // =========================================================================
    // Clock-frequency configuration
    // =========================================================================
    // 1G needs one clk per wire byte (see header). Verilog-2001 has no
    // elaboration-time $error, so an unsatisfiable configuration instantiates
    // a module that does not exist; its name is the error message.
    localparam CAN_RUN_1G = (PHY_INTERFACE == "GMII") ||
                            ((PHY_INTERFACE == "RGMII") && (RGMII_SPEEDS != "10_100"));
    generate
        if (CAN_RUN_1G && (CLK_FREQ_HZ < 125_000_000)) begin : gen_clk_check
            EMACZERO_CONFIG_ERROR_1G_needs_CLK_FREQ_HZ_at_least_125MHz_or_RGMII_SPEEDS_10_100
                u_clk_freq_too_low ();
        end
        if (!((GMII_LINE_RATE == 1000) ||
              ((GMII_LINE_RATE == 2500) && (PHY_INTERFACE == "GMII")))) begin : gen_rate_check
            EMACZERO_CONFIG_ERROR_GMII_LINE_RATE_must_be_1000_or_2500_with_GMII
                u_bad_line_rate ();
        end
    endgenerate

    // PAUSE quantum = 512 bit times: 512 ns at 1G, 5.12 us at 100M, 51.2 us at
    // 10M, in clk cycles rounded up (52 / 512 / 5120 at 100 MHz):
    // ceil(f / 1953125), ceil(2f / 390625), ceil(4f / 78125). Split into
    // quotient and remainder so the result is exact for any frequency and no
    // product leaves 32-bit integer arithmetic.
    localparam P1G_Q   = CLK_FREQ_HZ / 1_953_125;
    localparam P1G_R   = CLK_FREQ_HZ % 1_953_125;
    localparam P100M_Q = CLK_FREQ_HZ / 390_625;
    localparam P100M_R = CLK_FREQ_HZ % 390_625;
    localparam P10M_Q  = CLK_FREQ_HZ / 78_125;
    localparam P10M_R  = CLK_FREQ_HZ % 78_125;
    localparam [15:0] PAUSE_DIV_1G   = P1G_Q + ((P1G_R != 0) ? 1 : 0);
    localparam [15:0] PAUSE_DIV_100M = 2 * P100M_Q + (2 * P100M_R + 390_624) / 390_625;
    localparam [15:0] PAUSE_DIV_10M  = 4 * P10M_Q  + (4 * P10M_R  +  78_124) /  78_125;
    // 2.5G: 204.8 ns = ceil(2f / 9765625) (64 at 312.5 MHz, 26 at 125 MHz).
    // GMII pins cfg_speed_eff to 00, so the full-rate divider carries it.
    localparam P2G5_Q  = CLK_FREQ_HZ / 9_765_625;
    localparam P2G5_R  = CLK_FREQ_HZ % 9_765_625;
    localparam [15:0] PAUSE_DIV_2G5  = 2 * P2G5_Q + (2 * P2G5_R + 9_765_624) / 9_765_625;
    localparam [15:0] PAUSE_DIV_FULL = (GMII_LINE_RATE == 2500) ? PAUSE_DIV_2G5 : PAUSE_DIV_1G;

    // Automatic PAUSE compares the RX FIFO level with 20-bit thresholds; the
    // highest usable XOFF is the FIFO's admission watermark (depth - 4).
    localparam [19:0] PAUSE_LEVEL_MAX = (1 << RX_AXIS_ADDR_WIDTH) - 4;
    generate
        if (RX_AXIS_ADDR_WIDTH > 19) begin : gen_rx_aw_check
            EMACZERO_CONFIG_ERROR_RX_AXIS_ADDR_WIDTH_above_19
                u_rx_aw_too_wide ();
        end
    endgenerate

    eth_pause #(
        .TICK_DIV_1G   (PAUSE_DIV_FULL),
        .TICK_DIV_100M (PAUSE_DIV_100M),
        .TICK_DIV_10M  (PAUSE_DIV_10M),
        .LEVEL_W       (RX_AXIS_ADDR_WIDTH + 1),
        .LEVEL_MAX     (PAUSE_LEVEL_MAX)
    ) u_pause (
        .clk                 (clk),
        .rst_n               (rst_n),
        .our_mac             (cfg_mac_addr),
        .cfg_speed           (cfg_speed_eff),
        .cfg_pause_rx_en     (cfg_pause_rx_en),
        .cfg_pause_tx_send   (cfg_pause_tx_send),
        .cfg_pause_tx_quanta (cfg_pause_tx_quanta),
        .rx_level            (rx_fifo_level),
        .cfg_auto_en         (cfg_pause_auto_en),
        .cfg_auto_xoff       (cfg_pause_xoff),
        .cfg_auto_xon        (cfg_pause_xon),
        .cfg_auto_refresh    (cfg_pause_refresh),
        .auto_active         (sts_pause_auto_active),
        .auto_cfg_err        (sts_pause_auto_err),
        .tx_pending          (sts_pause_tx_pending),
        .rx_pause_tgl        (rx_pause_tgl),
        .rx_pause_quanta     (rx_pause_quanta),
        .tx_wire_busy        (tx_wire_busy),
        .tx_wire_data_busy   (tx_wire_data_busy),
        .tx_paused           (tx_paused),
        .pause_tdata         (pause_tdata),
        .pause_tvalid        (pause_tvalid),
        .pause_tready        (pause_tready),
        .pause_tlast         (pause_tlast),
        .stat_clr            (stat_clr_pause),
        .pause_rx_cnt        (stat_pause_rx_cnt),
        .pause_tx_cnt        (stat_pause_tx_cnt)
    );

    // =========================================================================
    // PHY interface selection (MII or RGMII)
    // =========================================================================
    generate
        if (PHY_INTERFACE == "MII") begin : gen_mii
            // NOTE: the MII path is standard-MTU only. mii_if's TX FIFO and RX
            // replay buffer are 4096 bytes, which cannot hold a jumbo frame
            // while the 12.5 MB/s MII side drains the 100 MB/s write side. Use
            // MAX_FRAME=1518 for MII; jumbo requires PHY_INTERFACE="RGMII".
            // TX_ENABLE(0): mii_tx_saf (u_mii_tx) drives the MII TX pins on this
            // branch, so mii_if is RX-only here - omit its dead TX FIFO's BRAM.
            wire [3:0] mii_rxd_q;
            wire       mii_rx_dv_q;
            wire       mii_rx_er_q;

            mii_if #(.MII_DEBUG(MII_DEBUG), .TX_ENABLE(0)) u_mii_if (
                .clk            (clk),
                .rst_n          (rst_n),
                .mii_rxd        (mii_rxd),
                .mii_rx_dv      (mii_rx_dv),
                .mii_rx_er      (mii_rx_er),
                .mii_rx_clk     (mii_rx_clk),
                .mii_col        (mii_col),
                .mii_crs        (mii_crs),
                // mii_if TX path is unused on this branch: MII pins are driven
                // by u_mii_tx (mii_tx_saf) below; disable its TX FIFO by tying
                // gmii_tx_en low and leave its TX outputs unconnected.
                .mii_txd        (),
                .mii_tx_en      (),
                .mii_tx_clk     (mii_tx_clk),
                .gmii_txd       (8'd0),
                .gmii_tx_en     (1'b0),
                .gmii_tx_er     (1'b0),
                .gmii_rxd       (gmii_rxd),
                .gmii_rx_dv     (gmii_rx_dv),
                .gmii_rx_er     (gmii_rx_er),
                .mii_rxd_q      (mii_rxd_q),
                .mii_rx_dv_q    (mii_rx_dv_q),
                .mii_rx_er_q    (mii_rx_er_q),
                .mii_tx_clk_out (),
                .tx_busy               (),
                .tx_fifo_level         (),
                .dbg_tx_fifo_empty     (),
                .dbg_rx_prog_empty     (),
                .dbg_rx_rd_empty       (),
                .dbg_rx_reading        (),
                .dbg_rx_frames_pending (),
                .dbg_tx_wr_en          (),
                .dbg_tx_len_wr_en      (),
                .dbg_tx_wr_full        (),
                .dbg_tx_wr_rst_busy_out(),
                .dbg_tx_rd_en          (),
                .dbg_tx_frame_loaded   (),
                .dbg_tx_frames_queued  (),
                .dbg_tx_frames_drained (),
                .dbg_last_tx_len_wr    (),
                .dbg_mii_cap_done      (),
                .dbg_mii_cap_frame_len (),
                .dbg_mii_cap_word0     (),
                .dbg_mii_cap_word1     (),
                .dbg_mii_cap_word2     (),
                .dbg_mii_cap_word3     (),
                .dbg_mii_cap_word4     (),
                .dbg_mii_cap_word5     (),
                .dbg_mii_cap_word6     (),
                .dbg_mii_cap_word7     (),
                .dbg_mii_cap_word8     (),
                .dbg_mii_cap_word9     (),
                .dbg_mii_cap_word10    (),
                .dbg_mii_cap_word11    (),
                .dbg_mii_cap_word12    (),
                .dbg_mii_cap_word13    (),
                .dbg_mii_cap_word14    (),
                .dbg_mii_cap_word15    (),
                .dbg_mii_txd_pre_iob   (),
                .dbg_mii_tx_en_pre_iob (),
                .dbg_rx_fifo_full_frames (),
                .dbg_rx_fifo_full_writes (),
                .dbg_rx_fifo_overflow_pulses (),
                .dbg_rx_fifo_wr_level_max (),
                .dbg_rx_replay_gap_frames (),
                .dbg_rx_replay_gap_cycles (),
                .dbg_rx_replay_gap_byte_max (),
                .dbg_rx_mii_last_len (),
                .dbg_rx_mii_word0 (),
                .dbg_rx_mii_word1 (),
                .dbg_rx_mii_word2 (),
                .dbg_rx_mii_word3 (),
                .dbg_rx_mii_word4 (),
                .dbg_rx_mii_word5 (),
                .dbg_rx_mii_word6 (),
                .dbg_rx_mii_word7 (),
                .dbg_rx_mii_word8 (),
                .dbg_rx_mii_word9 (),
                .dbg_rx_mii_word10 (),
                .dbg_rx_mii_word11 (),
                .dbg_rx_mii_word12 (),
                .dbg_rx_mii_word13 (),
                .dbg_rx_mii_word14 (),
                .dbg_rx_mii_word15 (),
                .dbg_rx_replay_last_len (),
                .dbg_rx_replay_word0 (),
                .dbg_rx_replay_word1 (),
                .dbg_rx_replay_word2 (),
                .dbg_rx_replay_word3 (),
                .dbg_rx_replay_eof_count (),
                .dbg_tx_er_pulses    (),
                .dbg_tx_er_frames    ()
            );

            // PAUSE recognition on the IOB-registered MII receive nibbles,
            // ahead of the RX FIFO.
            eth_pause_rx #(.RX_NIBBLE(1)) u_pause_rx (
                .rx_clk      (mii_rx_clk),
                .rst_n       (rst_n),
                .rx_d        ({4'd0, mii_rxd_q}),
                .rx_dv       (mii_rx_dv_q),
                .rx_er       (mii_rx_er_q),
                .rx_ce       (1'b1),
                .pause_tgl   (rx_pause_tgl),
                .pause_quanta(rx_pause_quanta)
            );

            // Store-and-forward MII transmit: single frame FIFO + media-clk
            // framer. Drives the MII TX pins and the shared TX status/stats.
            // Size the frame FIFO from MAX_FRAME so it always holds one whole
            // frame (mii_tx_saf's oversize cap requires FIFO_DEPTH > MAX_FRAME,
            // else a MAX_FRAME-sized frame wedges the TX path). A standard build
            // (MAX_FRAME=1518) gets a 2048-deep FIFO; a jumbo build (9018) gets
            // 16384 - the jumbo cost is paid only when jumbo is actually built.
            mii_tx_saf #(
                .MAX_FRAME      (MAX_FRAME),
                .FIFO_ADDR_WIDTH(($clog2(MAX_FRAME + 1) > 11)
                                 ? $clog2(MAX_FRAME + 1) : 11)
            ) u_mii_tx (
                .clk           (clk),
                .rst_n         (rst_n),
                .s_axis_tdata  (user_tx_tdata),
                .s_axis_tvalid (user_tx_tvalid),
                .s_axis_tready (user_tx_tready),
                .s_axis_tlast  (user_tx_tlast),
                .ctl_axis_tdata  (pause_tdata),
                .ctl_axis_tvalid (pause_tvalid),
                .ctl_axis_tready (pause_tready),
                .ctl_axis_tlast  (pause_tlast),
                .tx_start_ok   (~tx_paused),
                .mii_tx_clk    (mii_tx_clk),
                .mii_txd       (mii_txd),
                .mii_tx_en     (mii_tx_en),
                .tx_busy       (tx_fifo_busy),
                .tx_fifo_level (tx_fifo_level),
                .tx_active     (tx_active),
                .tx_media_active (tx_wire_busy),
                .tx_media_data_active (tx_wire_data_busy),
                .tx_byte_stb   (tx_byte_ev),
                .tx_frame_done (tx_frame_done_ev),
                .dbg_saf       (dbg_mii_tx_saf)
            );
            assign tx_byte_ev2       = 1'b0;
            assign tx_frame_done_ev2 = 1'b0;

            // Tie off RGMII outputs
            assign rgmii_txd   = 4'd0;
            assign rgmii_tx_ctl = 1'b0;
            assign rgmii_txc   = 1'b0;

            // Tie off GMII outputs
            assign phy_gmii_txd      = 8'd0;
            assign phy_gmii_tx_en    = 1'b0;
            assign phy_gmii_tx_er    = 1'b0;
            assign phy_gmii_txc  = 1'b0;
        end else if (PHY_INTERFACE == "GMII") begin : gen_gmii
            // 1000 Mbps only. Structurally this is the RGMII branch with the
            // DDR stage replaced by registered SDR I/O: same cut-through
            // eth_mac_tx framer, same gmii_cdc store-and-forward CDC, so jumbo
            // frames work here exactly as they do on RGMII.
            wire [7:0] media_gmii_txd;
            wire       media_gmii_tx_en;
            wire       media_gmii_tx_er;
            wire [7:0] media_gmii_rxd;
            wire       media_gmii_rx_dv;
            wire       media_gmii_rx_er;

            wire [11:0] gmii_tx_fifo_level;

            // PAUSE recognition on the registered GMII receive bytes, ahead of
            // the RX FIFO.
            eth_pause_rx #(.RX_NIBBLE(0)) u_pause_rx (
                .rx_clk      (phy_gmii_rx_clk),
                .rst_n       (rst_n),
                .rx_d        (media_gmii_rxd),
                .rx_dv       (media_gmii_rx_dv),
                .rx_er       (media_gmii_rx_er),
                .rx_ce       (1'b1),
                .pause_tgl   (rx_pause_tgl),
                .pause_quanta(rx_pause_quanta)
            );

            wire [7:0] gmii_txd_mac;
            wire       gmii_tx_en_mac;
            wire       gmii_tx_er_mac;
            wire       mac_tx_active;
            eth_mac_tx #(.MAX_FRAME(MAX_FRAME)) u_mac_tx (
                .clk           (clk),
                .rst_n         (rst_n),
                .tx_start_ok   (~tx_fifo_busy & ~tx_paused),
                .gmii_txd      (gmii_txd_mac),
                .gmii_tx_en    (gmii_tx_en_mac),
                .gmii_tx_er    (gmii_tx_er_mac),
                .s_axis_tdata  (user_tx_tdata),
                .s_axis_tvalid (user_tx_tvalid),
                .s_axis_tready (user_tx_tready),
                .s_axis_tkeep  (1'b1),
                .s_axis_tlast  (user_tx_tlast),
                .tx_active     (mac_tx_active),
                .dbg_state     (),
                .dbg_stall_cnt ()
            );

            // Control-frame framer (PAUSE): its own path into gmii_cdc, which
            // sends it ahead of queued data frames, also while tx_paused.
            wire [7:0] gmii_ctl_txd;
            wire       gmii_ctl_tx_en;
            wire       gmii_ctl_tx_er;
            wire       ctl_tx_active;
            wire       tx_ctl_busy;
            eth_mac_tx #(.MAX_FRAME(60)) u_ctl_tx (
                .clk           (clk),
                .rst_n         (rst_n),
                .tx_start_ok   (~tx_ctl_busy),
                .gmii_txd      (gmii_ctl_txd),
                .gmii_tx_en    (gmii_ctl_tx_en),
                .gmii_tx_er    (gmii_ctl_tx_er),
                .s_axis_tdata  (pause_tdata),
                .s_axis_tvalid (pause_tvalid),
                .s_axis_tready (pause_tready),
                .s_axis_tkeep  (1'b1),
                .s_axis_tlast  (pause_tlast),
                .tx_active     (ctl_tx_active),
                .dbg_state     (),
                .dbg_stall_cnt ()
            );

            // TX stats events, from each framer: one byte per cycle while its
            // tx_en is high, plus a frame-done pulse on its falling edge.
            reg gmii_tx_en_mac_d1;
            reg gmii_ctl_tx_en_d1;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    gmii_tx_en_mac_d1 <= 1'b0;
                    gmii_ctl_tx_en_d1 <= 1'b0;
                end else begin
                    gmii_tx_en_mac_d1 <= gmii_tx_en_mac;
                    gmii_ctl_tx_en_d1 <= gmii_ctl_tx_en;
                end
            end
            assign tx_byte_ev        = gmii_tx_en_mac;
            assign tx_frame_done_ev  = gmii_tx_en_mac_d1 & ~gmii_tx_en_mac;
            assign tx_byte_ev2       = gmii_ctl_tx_en;
            assign tx_frame_done_ev2 = gmii_ctl_tx_en_d1 & ~gmii_ctl_tx_en;
            assign tx_active         = mac_tx_active | ctl_tx_active;

            // cfg_speed is pinned to 2'b00 (1G): GMII has no 10/100 mode, so
            // gmii_cdc must never engage its byte-pacing dividers here. A CSR
            // write selecting 100M/10M is ignored on this branch by design.
            gmii_cdc #(.MAX_FRAME(MAX_FRAME), .FIFO_RAM_STYLE(CDC_RAM_STYLE)) u_gmii_cdc (
                .sys_clk        (clk),
                .sys_rst_n      (rst_n),
                .media_clk      (clk_125),
                .media_rx_clk   (phy_gmii_rx_clk),
                .cfg_speed      (2'b00),
                .gmii_txd_in    (gmii_txd_mac),
                .gmii_tx_en_in  (gmii_tx_en_mac),
                .gmii_tx_er_in  (gmii_tx_er_mac),
                .gmii_ctl_txd_in   (gmii_ctl_txd),
                .gmii_ctl_tx_en_in (gmii_ctl_tx_en),
                .gmii_ctl_tx_er_in (gmii_ctl_tx_er),
                .tx_hold           (tx_paused),
                .gmii_rxd_out   (gmii_rxd),
                .gmii_rx_dv_out (gmii_rx_dv),
                .gmii_rx_er_out (gmii_rx_er),
                .gmii_txd_out   (media_gmii_txd),
                .gmii_tx_en_out (media_gmii_tx_en),
                .gmii_tx_er_out (media_gmii_tx_er),
                .gmii_rxd_in    (media_gmii_rxd),
                .gmii_rx_dv_in  (media_gmii_rx_dv),
                .gmii_rx_er_in  (media_gmii_rx_er),
                .gmii_rx_ce_in  (1'b1),
                .tx_busy        (tx_fifo_busy),
                .tx_ctl_busy    (tx_ctl_busy),
                .tx_fifo_level  (gmii_tx_fifo_level),
                .tx_media_active(tx_wire_busy),
                .tx_media_data_active(tx_wire_data_busy)
            );

            assign tx_fifo_level = {1'b0, gmii_tx_fifo_level};

            gmii_if u_gmii_if (
                .clk_125        (clk_125),
                .rst_n          (rst_n),
                .gmii_txd       (phy_gmii_txd),
                .gmii_tx_en     (phy_gmii_tx_en),
                .gmii_tx_er     (phy_gmii_tx_er),
                .gmii_txc   (phy_gmii_txc),
                .gmii_rx_clk    (phy_gmii_rx_clk),
                .gmii_rxd       (phy_gmii_rxd),
                .gmii_rx_dv     (phy_gmii_rx_dv),
                .gmii_rx_er     (phy_gmii_rx_er),
                .gmii_txd_int   (media_gmii_txd),
                .gmii_tx_en_int (media_gmii_tx_en),
                .gmii_tx_er_int (media_gmii_tx_er),
                .gmii_rxd_int   (media_gmii_rxd),
                .gmii_rx_dv_int (media_gmii_rx_dv),
                .gmii_rx_er_int (media_gmii_rx_er)
            );

            // Tie off MII outputs
            assign mii_txd   = 4'd0;
            assign mii_tx_en = 1'b0;
            assign dbg_mii_tx_saf = 16'd0;

            // Tie off RGMII outputs
            assign rgmii_txd    = 4'd0;
            assign rgmii_tx_ctl = 1'b0;
            assign rgmii_txc    = 1'b0;
        end else begin : gen_rgmii
            // GMII-level signals between CDC and RGMII interface
            wire [7:0] media_gmii_txd;
            wire       media_gmii_tx_en;
            wire       media_gmii_tx_er;
            wire [7:0] media_gmii_rxd;
            wire       media_gmii_rx_dv;
            wire       media_gmii_rx_er;
            wire       media_gmii_rx_ce;   // byte strobe: every other RXC at 10/100

            wire [11:0] rgmii_tx_fifo_level;

            // PAUSE recognition on the RGMII receive bytes, ahead of the RX FIFO.
            eth_pause_rx #(.RX_NIBBLE(0)) u_pause_rx (
                .rx_clk      (rgmii_rxc),
                .rst_n       (rst_n),
                .rx_d        (media_gmii_rxd),
                .rx_dv       (media_gmii_rx_dv),
                .rx_er       (media_gmii_rx_er),
                .rx_ce       (media_gmii_rx_ce),
                .pause_tgl   (rx_pause_tgl),
                .pause_quanta(rx_pause_quanta)
            );

            // Cut-through MAC TX framer -> GMII (sys_clk), then CDC to media.
            wire [7:0] gmii_txd;
            wire       gmii_tx_en;
            wire       gmii_tx_er;
            wire       mac_tx_active;
            eth_mac_tx #(.MAX_FRAME(MAX_FRAME)) u_mac_tx (
                .clk           (clk),
                .rst_n         (rst_n),
                // tx_start_ok blocked by tx_fifo_busy (store-and-forward FIFO
                // headroom) and tx_paused (inbound PAUSE). eth_mac_tx samples it
                // only in S_IDLE, so an in-flight frame always completes;
                // gmii_cdc holds the frames already queued while tx_paused.
                .tx_start_ok   (~tx_fifo_busy & ~tx_paused),
                .gmii_txd      (gmii_txd),
                .gmii_tx_en    (gmii_tx_en),
                .gmii_tx_er    (gmii_tx_er),
                .s_axis_tdata  (user_tx_tdata),
                .s_axis_tvalid (user_tx_tvalid),
                .s_axis_tready (user_tx_tready),
                .s_axis_tkeep  (1'b1),
                .s_axis_tlast  (user_tx_tlast),
                .tx_active     (mac_tx_active),
                .dbg_state     (),
                .dbg_stall_cnt ()
            );

            // Control-frame framer (PAUSE): its own path into gmii_cdc, which
            // sends it ahead of queued data frames, also while tx_paused.
            wire [7:0] gmii_ctl_txd;
            wire       gmii_ctl_tx_en;
            wire       gmii_ctl_tx_er;
            wire       ctl_tx_active;
            wire       tx_ctl_busy;
            eth_mac_tx #(.MAX_FRAME(60)) u_ctl_tx (
                .clk           (clk),
                .rst_n         (rst_n),
                .tx_start_ok   (~tx_ctl_busy),
                .gmii_txd      (gmii_ctl_txd),
                .gmii_tx_en    (gmii_ctl_tx_en),
                .gmii_tx_er    (gmii_ctl_tx_er),
                .s_axis_tdata  (pause_tdata),
                .s_axis_tvalid (pause_tvalid),
                .s_axis_tready (pause_tready),
                .s_axis_tkeep  (1'b1),
                .s_axis_tlast  (pause_tlast),
                .tx_active     (ctl_tx_active),
                .dbg_state     (),
                .dbg_stall_cnt ()
            );

            // TX stats events, from each framer: one byte per cycle while its
            // tx_en is high, plus a frame-done pulse on its falling edge.
            reg gmii_tx_en_d1;
            reg gmii_ctl_tx_en_d1;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    gmii_tx_en_d1     <= 1'b0;
                    gmii_ctl_tx_en_d1 <= 1'b0;
                end else begin
                    gmii_tx_en_d1     <= gmii_tx_en;
                    gmii_ctl_tx_en_d1 <= gmii_ctl_tx_en;
                end
            end
            assign tx_byte_ev        = gmii_tx_en;
            assign tx_frame_done_ev  = gmii_tx_en_d1 & ~gmii_tx_en;
            assign tx_byte_ev2       = gmii_ctl_tx_en;
            assign tx_frame_done_ev2 = gmii_ctl_tx_en_d1 & ~gmii_ctl_tx_en;
            assign tx_active         = mac_tx_active | ctl_tx_active;

            gmii_cdc #(.MAX_FRAME(MAX_FRAME), .FIFO_RAM_STYLE(CDC_RAM_STYLE)) u_gmii_cdc (
                .sys_clk        (clk),
                .sys_rst_n      (rst_n),
                .media_clk      (clk_125),
                .media_rx_clk   (rgmii_rxc),
                .cfg_speed      (cfg_speed),
                .gmii_txd_in    (gmii_txd),
                .gmii_tx_en_in  (gmii_tx_en),
                .gmii_tx_er_in  (gmii_tx_er),
                .gmii_ctl_txd_in   (gmii_ctl_txd),
                .gmii_ctl_tx_en_in (gmii_ctl_tx_en),
                .gmii_ctl_tx_er_in (gmii_ctl_tx_er),
                .tx_hold           (tx_paused),
                .gmii_rxd_out   (gmii_rxd),
                .gmii_rx_dv_out (gmii_rx_dv),
                .gmii_rx_er_out (gmii_rx_er),
                .gmii_txd_out   (media_gmii_txd),
                .gmii_tx_en_out (media_gmii_tx_en),
                .gmii_tx_er_out (media_gmii_tx_er),
                .gmii_rxd_in    (media_gmii_rxd),
                .gmii_rx_dv_in  (media_gmii_rx_dv),
                .gmii_rx_er_in  (media_gmii_rx_er),
                .gmii_rx_ce_in  (media_gmii_rx_ce),
                .tx_busy        (tx_fifo_busy),
                .tx_ctl_busy    (tx_ctl_busy),
                .tx_fifo_level  (rgmii_tx_fifo_level),
                .tx_media_active(tx_wire_busy),
                .tx_media_data_active(tx_wire_data_busy)
            );

            assign tx_fifo_level = {1'b0, rgmii_tx_fifo_level};

            rgmii_if #(.RGMII_SPEEDS(RGMII_SPEEDS)) u_rgmii_if (
                .clk_125     (clk_125),
                .clk_125_90  (clk_125_90),
                .rst_n       (rst_n),
                .cfg_speed   (cfg_speed),
                .rgmii_txd   (rgmii_txd),
                .rgmii_tx_ctl(rgmii_tx_ctl),
                .rgmii_txc   (rgmii_txc),
                .rgmii_rxd   (rgmii_rxd),
                .rgmii_rx_ctl(rgmii_rx_ctl),
                .rgmii_rxc   (rgmii_rxc),
                .gmii_txd    (media_gmii_txd),
                .gmii_tx_en  (media_gmii_tx_en),
                .gmii_tx_er  (media_gmii_tx_er),
                .gmii_rxd    (media_gmii_rxd),
                .gmii_rx_dv  (media_gmii_rx_dv),
                .gmii_rx_er  (media_gmii_rx_er),
                .gmii_rx_ce  (media_gmii_rx_ce)
            );

            // Tie off MII outputs
            assign mii_txd   = 4'd0;
            assign mii_tx_en = 1'b0;
            assign dbg_mii_tx_saf = 16'd0;

            // Tie off GMII outputs
            assign phy_gmii_txd     = 8'd0;
            assign phy_gmii_tx_en   = 1'b0;
            assign phy_gmii_tx_er   = 1'b0;
            assign phy_gmii_txc = 1'b0;
        end
    endgenerate

    // =========================================================================
    // Statistics counters
    // =========================================================================
    // TX byte / frame-done events come from the active PHY's TX framer
    // (tx_byte_ev / tx_frame_done_ev), muxed in the generate branches above.

    // RX frame done pulses: one per TLAST handshake. Without tready, a TLAST
    // word held at the FIFO head by a stalled sink would count once per cycle.
    wire rx_tlast_hs   = m_axis_tvalid_mac & m_axis_tready_mac & m_axis_tlast_mac;
    wire rx_frame_good = rx_tlast_hs & ~m_axis_terror_mac;
    wire rx_frame_bad  = rx_tlast_hs &  m_axis_terror_mac;

    eth_stats u_stats (
        .clk            (clk),
        .rst_n          (rst_n),
        .gmii_tx_en     (tx_byte_ev),
        .gmii_rx_dv     (gmii_rx_dv),
        .tx_frame_done  (tx_frame_done_ev),
        .gmii_tx_en2    (tx_byte_ev2),
        .tx_frame_done2 (tx_frame_done_ev2),
        .rx_frame_good  (rx_frame_good),
        .rx_frame_bad   (rx_frame_bad),
        .rx_stat_done         (rx_stat_done),
        .rx_stat_len          (rx_stat_len),
        .rx_stat_err_fcs      (rx_stat_err_fcs),
        .rx_stat_err_align    (rx_stat_err_align),
        .rx_stat_err_overflow (rx_stat_err_overflow),
        .rx_stat_err_oversize (rx_stat_err_oversize),
        .rx_stat_err_csum     (rx_stat_err_csum),
        .rx_stat_is_bcast     (rx_stat_is_bcast),
        .rx_stat_is_mcast     (rx_stat_is_mcast),
        .rx_stat_drop         (rx_stat_drop),
        .tx_frame_cnt   (stat_tx_frame_cnt),
        .tx_byte_cnt    (stat_tx_byte_cnt),
        .rx_frame_cnt   (stat_rx_frame_cnt),
        .rx_byte_cnt    (stat_rx_byte_cnt),
        .rx_crc_err_cnt (stat_rx_err_cnt),
        .rx_err_align_cnt      (stat_rx_err_align_cnt),
        .rx_err_overflow_cnt   (stat_rx_err_overflow_cnt),
        .rx_err_oversize_cnt   (stat_rx_err_oversize_cnt),
        .rx_err_csum_cnt       (stat_rx_err_csum_cnt),
        .rx_bcast_cnt          (stat_rx_bcast_cnt),
        .rx_mcast_cnt          (stat_rx_mcast_cnt),
        .rx_size_64_cnt        (stat_rx_size_64_cnt),
        .rx_size_65_127_cnt    (stat_rx_size_65_127_cnt),
        .rx_size_128_255_cnt   (stat_rx_size_128_255_cnt),
        .rx_size_256_511_cnt   (stat_rx_size_256_511_cnt),
        .rx_size_512_1023_cnt  (stat_rx_size_512_1023_cnt),
        .rx_size_1024_1518_cnt (stat_rx_size_1024_1518_cnt),
        .rx_size_jumbo_cnt     (stat_rx_size_jumbo_cnt),
        .rx_drop_cnt           (stat_rx_drop_cnt),
        .clr_tx         (stat_clr_tx),
        .clr_rx         (stat_clr_rx)
    );

    // =========================================================================
    // TX done event for IRQ (falling edge of tx_active)
    // =========================================================================
    reg tx_active_d1;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) tx_active_d1 <= 1'b0;
        else        tx_active_d1 <= tx_active;
    end
    wire evt_tx_done  = tx_active_d1 & ~tx_active;
    wire evt_rx_frame = m_axis_tvalid_mac & m_axis_tlast_mac;

    // =========================================================================
    // AXI4-Lite CSR
    // =========================================================================
    axilite_regs #(
        .ADDR_WIDTH        (8),
        .MCAST_HASH_FILTER (MCAST_HASH_FILTER),
        .TX_CSUM_OFFLOAD   (TX_CSUM_OFFLOAD),
        .RX_CSUM_OFFLOAD   (RX_CSUM_OFFLOAD),
        .MAX_FRAME         (MAX_FRAME),
        .RX_AXIS_ADDR_WIDTH(RX_AXIS_ADDR_WIDTH),
        .TXRX_EN_AT_RESET  (TXRX_EN_AT_RESET)
    ) u_csr (
        .s_axi_aclk     (clk),
        .s_axi_aresetn   (rst_n),
        .s_axi_awaddr   (s_axi_awaddr),
        .s_axi_awvalid  (s_axi_awvalid),
        .s_axi_awready  (s_axi_awready),
        .s_axi_wdata    (s_axi_wdata),
        .s_axi_wstrb    (s_axi_wstrb),
        .s_axi_wvalid   (s_axi_wvalid),
        .s_axi_wready   (s_axi_wready),
        .s_axi_bresp    (s_axi_bresp),
        .s_axi_bvalid   (s_axi_bvalid),
        .s_axi_bready   (s_axi_bready),
        .s_axi_araddr   (s_axi_araddr),
        .s_axi_arvalid  (s_axi_arvalid),
        .s_axi_arready  (s_axi_arready),
        .s_axi_rdata    (s_axi_rdata),
        .s_axi_rresp    (s_axi_rresp),
        .s_axi_rvalid   (s_axi_rvalid),
        .s_axi_rready   (s_axi_rready),
        .cfg_tx_en             (cfg_tx_en),
        .cfg_rx_en             (cfg_rx_en),
        .cfg_promisc           (cfg_promisc),
        .cfg_speed             (cfg_speed),
        .cfg_full_duplex       (cfg_full_duplex),
        .cfg_jumbo_en          (cfg_jumbo_en),
        .cfg_tx_csum_off       (cfg_tx_csum_off),
        .cfg_passthrough       (cfg_passthrough),
        .cfg_rx_csum_off       (cfg_rx_csum_off),
        .cfg_mac_addr          (cfg_mac_addr),
        .cfg_ip_addr           (cfg_ip_addr),
        .dbg_saf               (dbg_mii_tx_saf),
        .cfg_mcast_hash_table  (cfg_mcast_hash_table),
        .mdio_go        (mdio_go),
        .mdio_write     (mdio_write),
        .mdio_phy_addr  (mdio_phy_addr),
        .mdio_reg_addr  (mdio_reg_addr),
        .mdio_wdata     (mdio_wdata_csr),
        .mdio_c45_en    (mdio_c45_en),
        .mdio_c45_op    (mdio_c45_op),
        .mdio_rdata     (mdio_rdata_csr),
        .mdio_done      (mdio_done),
        .mdio_busy      (mdio_busy_r),
        .stat_tx_frame_cnt (stat_tx_frame_cnt),
        .stat_tx_byte_cnt  (stat_tx_byte_cnt),
        .stat_rx_frame_cnt (stat_rx_frame_cnt),
        .stat_rx_byte_cnt  (stat_rx_byte_cnt),
        .stat_rx_err_cnt   (stat_rx_err_cnt),
        .stat_rx_err_align_cnt    (stat_rx_err_align_cnt),
        .stat_rx_err_overflow_cnt (stat_rx_err_overflow_cnt),
        .stat_rx_err_oversize_cnt (stat_rx_err_oversize_cnt),
        .stat_rx_bcast_cnt        (stat_rx_bcast_cnt),
        .stat_rx_mcast_cnt        (stat_rx_mcast_cnt),
        .stat_rx_size_64_cnt        (stat_rx_size_64_cnt),
        .stat_rx_size_65_127_cnt    (stat_rx_size_65_127_cnt),
        .stat_rx_size_128_255_cnt   (stat_rx_size_128_255_cnt),
        .stat_rx_size_256_511_cnt   (stat_rx_size_256_511_cnt),
        .stat_rx_size_512_1023_cnt  (stat_rx_size_512_1023_cnt),
        .stat_rx_size_1024_1518_cnt (stat_rx_size_1024_1518_cnt),
        .stat_rx_err_csum_cnt     (stat_rx_err_csum_cnt),
        .stat_rx_size_jumbo_cnt     (stat_rx_size_jumbo_cnt),
        .stat_rx_drop_cnt           (stat_rx_drop_cnt),
        .cfg_pause_rx_en      (cfg_pause_rx_en),
        .cfg_pause_tx_send    (cfg_pause_tx_send),
        .cfg_pause_tx_quanta  (cfg_pause_tx_quanta),
        .cfg_pause_auto_en    (cfg_pause_auto_en),
        .cfg_pause_xoff       (cfg_pause_xoff),
        .cfg_pause_xon        (cfg_pause_xon),
        .cfg_pause_refresh    (cfg_pause_refresh),
        .sts_pause_auto_active(sts_pause_auto_active),
        .sts_pause_auto_err   (sts_pause_auto_err),
        .sts_pause_tx_pending (sts_pause_tx_pending),
        .stat_pause_rx_cnt    (stat_pause_rx_cnt),
        .stat_pause_tx_cnt    (stat_pause_tx_cnt),
        .stat_clr_pause       (stat_clr_pause),
        .stat_clr_tx    (stat_clr_tx),
        .stat_clr_rx    (stat_clr_rx),
        .sts_tx_active    (tx_active),
        .sts_tx_fifo_busy (tx_fifo_busy),
        .evt_tx_done    (evt_tx_done),
        .evt_rx_frame   (evt_rx_frame),
        .irq            (irq)
    );

    // =========================================================================
    // MDIO master
    // =========================================================================
    mdio_master #(.CLK_FREQ_HZ(CLK_FREQ_HZ)) u_mdio (
        .clk       (clk),
        .rst_n     (rst_n),
        .mdc       (mdc),
        .mdio_o    (mdio_o),
        .mdio_oe   (mdio_oe),
        .mdio_i    (mdio_i),
        .cmd_valid (mdio_go),
        .cmd_write (mdio_write),
        .cmd_phy   (mdio_phy_addr),
        .cmd_reg   (mdio_reg_addr),
        .cmd_wdata (mdio_wdata_csr),
        .cmd_c45_en(mdio_c45_en),
        .cmd_c45_op(mdio_c45_op),
        .cmd_rdata (mdio_rdata_csr),
        .cmd_done  (mdio_done),
        .dbg_rd_low_cnt (),
        .dbg_rd_raw     ()
    );

endmodule
