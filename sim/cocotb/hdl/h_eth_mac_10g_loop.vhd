-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- Test harness: AXIS -> eth_mac_10g_tx -> pcs10gbr TX -> serial loopback
-- with a bit offset -> pcs10gbr RX -> eth_mac_10g_rx -> AXIS, all on one
-- clock. VHDL twin of h_eth_mac_10g_loop.v.

library ieee;
use ieee.std_logic_1164.all;

entity h_eth_mac_10g_loop is
    generic (
        OFFSET           : integer := 41;   -- line bit offset, 0..63
        BER_TIMER_CYCLES : integer := 4000
    );
    port (
        clk           : in  std_logic;
        rst_n         : in  std_logic;
        s_axis_tdata  : in  std_logic_vector(63 downto 0);
        s_axis_tkeep  : in  std_logic_vector(7 downto 0);
        s_axis_tvalid : in  std_logic;
        s_axis_tlast  : in  std_logic;
        s_axis_tuser  : in  std_logic;
        s_axis_tready : out std_logic;
        stat_tx_frame : out std_logic;
        stat_underrun : out std_logic;
        jumbo_en      : in  std_logic;
        m_axis_tdata  : out std_logic_vector(63 downto 0);
        m_axis_tkeep  : out std_logic_vector(7 downto 0);
        m_axis_tvalid : out std_logic;
        m_axis_tlast  : out std_logic;
        m_axis_tuser  : out std_logic;
        stat_done     : out std_logic;
        stat_len      : out std_logic_vector(13 downto 0);
        stat_err_fcs  : out std_logic;
        block_lock    : out std_logic;
        hi_ber        : out std_logic
    );
end entity h_eth_mac_10g_loop;

architecture sim of h_eth_mac_10g_loop is
    signal xgmii_txd      : std_logic_vector(63 downto 0);
    signal xgmii_rxd      : std_logic_vector(63 downto 0);
    signal gt_txdata      : std_logic_vector(63 downto 0);
    signal xgmii_txc      : std_logic_vector(7 downto 0);
    signal xgmii_rxc      : std_logic_vector(7 downto 0);
    signal xgmii_tx_ready : std_logic;
    signal xgmii_rx_valid : std_logic;
    signal ber_cnt        : std_logic_vector(15 downto 0);
    signal prev           : std_logic_vector(63 downto 0);
    signal two            : std_logic_vector(127 downto 0);
    signal gt_rxdata      : std_logic_vector(63 downto 0);
begin
    process (clk)
    begin
        if rising_edge(clk) then
            prev <= gt_txdata;
        end if;
    end process;
    two       <= gt_txdata & prev;
    gt_rxdata <= two(OFFSET+63 downto OFFSET);

    u_tx : entity work.eth_mac_10g_tx
        port map (
            clk => clk, rst_n => rst_n, ce => xgmii_tx_ready,
            s_axis_tdata => s_axis_tdata, s_axis_tkeep => s_axis_tkeep,
            s_axis_tvalid => s_axis_tvalid, s_axis_tlast => s_axis_tlast,
            s_axis_tuser => s_axis_tuser, s_axis_tready => s_axis_tready,
            xgmii_txd => xgmii_txd, xgmii_txc => xgmii_txc,
            stat_tx_frame => stat_tx_frame, stat_underrun => stat_underrun
        );

    u_pcs : entity work.pcs10gbr
        generic map (BER_TIMER_CYCLES => BER_TIMER_CYCLES)
        port map (
            tx_clk => clk, tx_rst_n => rst_n, xgmii_txd => xgmii_txd,
            xgmii_txc => xgmii_txc, xgmii_tx_ready => xgmii_tx_ready,
            gt_txdata => gt_txdata,
            rx_clk => clk, rx_rst_n => rst_n, gt_rxdata => gt_rxdata,
            xgmii_rxd => xgmii_rxd, xgmii_rxc => xgmii_rxc,
            xgmii_rx_valid => xgmii_rx_valid,
            rx_block_lock => block_lock, rx_hi_ber => hi_ber, rx_ber_cnt => ber_cnt
        );

    u_rx : entity work.eth_mac_10g_rx
        port map (
            clk => clk, rst_n => rst_n,
            xgmii_rxd => xgmii_rxd, xgmii_rxc => xgmii_rxc,
            xgmii_rx_valid => xgmii_rx_valid, jumbo_en => jumbo_en,
            m_axis_tdata => m_axis_tdata, m_axis_tkeep => m_axis_tkeep,
            m_axis_tvalid => m_axis_tvalid, m_axis_tlast => m_axis_tlast,
            m_axis_tuser => m_axis_tuser,
            stat_done => stat_done, stat_len => stat_len,
            stat_err_fcs => stat_err_fcs, stat_err_ctl => open,
            stat_err_oversize => open, stat_err_undersize => open,
            stat_is_bcast => open, stat_is_mcast => open
        );
end architecture sim;
