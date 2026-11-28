-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- Test harness: eth_mac_sys_10g (app clock clk) -> XGMII -> pcs10gbr TX ->
-- serial loopback with a bit offset -> pcs10gbr RX -> XGMII -> back into the
-- same eth_mac_sys_10g. VHDL twin of h_eth_mac_sys_10g_loop.v; see there.

library ieee;
use ieee.std_logic_1164.all;

entity h_eth_mac_sys_10g_loop is
    generic (
        OFFSET             : integer := 37;
        BER_TIMER_CYCLES   : integer := 4000;
        TX_FIFO_ADDR_WIDTH : integer := 11;
        RX_FIFO_ADDR_WIDTH : integer := 11;
        TX_CSUM_OFFLOAD    : integer := 0;
        RX_CSUM_OFFLOAD    : integer := 0
    );
    port (
        clk            : in  std_logic;
        rst_n          : in  std_logic;
        gt_clk         : in  std_logic;
        gt_rst_n       : in  std_logic;
        tx_rst_n       : in  std_logic;
        rx_rst_n       : in  std_logic;
        cut            : in  std_logic;

        s_axi_awaddr   : in  std_logic_vector(7 downto 0);
        s_axi_awvalid  : in  std_logic;
        s_axi_awready  : out std_logic;
        s_axi_wdata    : in  std_logic_vector(31 downto 0);
        s_axi_wstrb    : in  std_logic_vector(3 downto 0);
        s_axi_wvalid   : in  std_logic;
        s_axi_wready   : out std_logic;
        s_axi_bresp    : out std_logic_vector(1 downto 0);
        s_axi_bvalid   : out std_logic;
        s_axi_bready   : in  std_logic;
        s_axi_araddr   : in  std_logic_vector(7 downto 0);
        s_axi_arvalid  : in  std_logic;
        s_axi_arready  : out std_logic;
        s_axi_rdata    : out std_logic_vector(31 downto 0);
        s_axi_rresp    : out std_logic_vector(1 downto 0);
        s_axi_rvalid   : out std_logic;
        s_axi_rready   : in  std_logic;

        s_axis_tdata   : in  std_logic_vector(63 downto 0);
        s_axis_tkeep   : in  std_logic_vector(7 downto 0);
        s_axis_tvalid  : in  std_logic;
        s_axis_tready  : out std_logic;
        s_axis_tlast   : in  std_logic;
        s_axis_tuser   : in  std_logic;

        m_axis_tdata   : out std_logic_vector(63 downto 0);
        m_axis_tkeep   : out std_logic_vector(7 downto 0);
        m_axis_tvalid  : out std_logic;
        m_axis_tready  : in  std_logic;
        m_axis_tlast   : out std_logic;
        m_axis_tuser   : out std_logic;

        xgmii_txd      : out std_logic_vector(63 downto 0);
        xgmii_txc      : out std_logic_vector(7 downto 0);
        xgmii_tx_ready : out std_logic;
        block_lock     : out std_logic
    );
end entity h_eth_mac_sys_10g_loop;

architecture sim of h_eth_mac_sys_10g_loop is
    signal xgmii_rxd      : std_logic_vector(63 downto 0);
    signal gt_txdata      : std_logic_vector(63 downto 0);
    signal xgmii_rxc      : std_logic_vector(7 downto 0);
    signal xgmii_rx_valid : std_logic;
    signal hi_ber         : std_logic;
    signal ber_cnt        : std_logic_vector(15 downto 0);
    signal x_tx_rst_n     : std_logic;
    signal x_rx_rst_n     : std_logic;
    signal prev           : std_logic_vector(63 downto 0);
    signal two            : std_logic_vector(127 downto 0);
    signal gt_rxdata      : std_logic_vector(63 downto 0);
    signal txd_i          : std_logic_vector(63 downto 0);
    signal txc_i          : std_logic_vector(7 downto 0);
    signal tx_ready_i     : std_logic;
    signal lock_i         : std_logic;
begin
    x_tx_rst_n <= gt_rst_n and tx_rst_n;
    x_rx_rst_n <= gt_rst_n and rx_rst_n;

    process (gt_clk)
    begin
        if rising_edge(gt_clk) then
            prev <= gt_txdata;
        end if;
    end process;
    two       <= gt_txdata & prev;
    gt_rxdata <= (others => '0') when cut = '1' else two(OFFSET+63 downto OFFSET);

    xgmii_txd      <= txd_i;
    xgmii_txc      <= txc_i;
    xgmii_tx_ready <= tx_ready_i;
    block_lock     <= lock_i;

    u_sys : entity work.eth_mac_sys_10g
        generic map (
            TX_FIFO_ADDR_WIDTH => TX_FIFO_ADDR_WIDTH,
            RX_FIFO_ADDR_WIDTH => RX_FIFO_ADDR_WIDTH,
            MCAST_HASH_FILTER  => 1,
            TX_CSUM_OFFLOAD    => TX_CSUM_OFFLOAD,
            RX_CSUM_OFFLOAD    => RX_CSUM_OFFLOAD
        )
        port map (
            clk => clk, rst_n => rst_n,
            s_axi_awaddr => s_axi_awaddr, s_axi_awvalid => s_axi_awvalid,
            s_axi_awready => s_axi_awready, s_axi_wdata => s_axi_wdata,
            s_axi_wstrb => s_axi_wstrb, s_axi_wvalid => s_axi_wvalid,
            s_axi_wready => s_axi_wready, s_axi_bresp => s_axi_bresp,
            s_axi_bvalid => s_axi_bvalid, s_axi_bready => s_axi_bready,
            s_axi_araddr => s_axi_araddr, s_axi_arvalid => s_axi_arvalid,
            s_axi_arready => s_axi_arready, s_axi_rdata => s_axi_rdata,
            s_axi_rresp => s_axi_rresp, s_axi_rvalid => s_axi_rvalid,
            s_axi_rready => s_axi_rready,
            s_axis_tdata => s_axis_tdata, s_axis_tkeep => s_axis_tkeep,
            s_axis_tvalid => s_axis_tvalid, s_axis_tready => s_axis_tready,
            s_axis_tlast => s_axis_tlast, s_axis_tuser => s_axis_tuser,
            m_axis_tdata => m_axis_tdata, m_axis_tkeep => m_axis_tkeep,
            m_axis_tvalid => m_axis_tvalid, m_axis_tready => m_axis_tready,
            m_axis_tlast => m_axis_tlast, m_axis_tuser => m_axis_tuser,
            xgmii_tx_clk => gt_clk, xgmii_tx_rst_n => x_tx_rst_n,
            xgmii_txd => txd_i, xgmii_txc => txc_i,
            xgmii_tx_ready => tx_ready_i,
            xgmii_rx_clk => gt_clk, xgmii_rx_rst_n => x_rx_rst_n,
            xgmii_rxd => xgmii_rxd, xgmii_rxc => xgmii_rxc,
            xgmii_rx_valid => xgmii_rx_valid,
            pcs_block_lock => lock_i, pcs_hi_ber => hi_ber,
            cfg_ip_addr => open
        );

    u_pcs : entity work.pcs10gbr
        generic map (BER_TIMER_CYCLES => BER_TIMER_CYCLES)
        port map (
            tx_clk => gt_clk, tx_rst_n => x_tx_rst_n, xgmii_txd => txd_i,
            xgmii_txc => txc_i, xgmii_tx_ready => tx_ready_i,
            gt_txdata => gt_txdata,
            rx_clk => gt_clk, rx_rst_n => x_rx_rst_n, gt_rxdata => gt_rxdata,
            xgmii_rxd => xgmii_rxd, xgmii_rxc => xgmii_rxc,
            xgmii_rx_valid => xgmii_rx_valid,
            rx_block_lock => lock_i, rx_hi_ber => hi_ber, rx_ber_cnt => ber_cnt
        );
end architecture sim;
