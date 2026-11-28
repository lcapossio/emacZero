-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- pcs10gbr.vhd - 10GBASE-R PCS (IEEE 802.3 clause 49), XGMII to 64-bit GT
-- words
--
-- TX (tx_clk = transceiver TX user clock, line rate / 64):
--   XGMII -> 64b/66b encoder -> scrambler -> 66:64 gearbox -> gt_txdata
--   The encode pipeline advances only when xgmii_tx_ready is high (32 of
--   every 33 cycles); the XGMII source must hold its transfer until then.
-- RX (rx_clk = transceiver RX user clock):
--   gt_rxdata -> 64:66 gearbox -> block lock / BER monitor -> descrambler
--   -> 64b/66b decoder -> XGMII, one transfer per xgmii_rx_valid
--
-- gt_txdata / gt_rxdata bit 0 is the first bit on the wire. The transceiver
-- runs in raw mode with a 64-bit user interface; the gearboxes and block
-- alignment are all here.
-- VHDL port of rtl/pcs10gbr.v (formally proven equivalent; see sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;

entity pcs10gbr is
    generic (
        BER_TIMER_CYCLES : integer := 20142     -- 125 us at the RX user clock
    );
    port (
        -- TX
        tx_clk         : in  std_logic;
        tx_rst_n       : in  std_logic;
        xgmii_txd      : in  std_logic_vector(63 downto 0);
        xgmii_txc      : in  std_logic_vector(7 downto 0);
        xgmii_tx_ready : out std_logic;
        gt_txdata      : out std_logic_vector(63 downto 0);

        -- RX
        rx_clk         : in  std_logic;
        rx_rst_n       : in  std_logic;
        gt_rxdata      : in  std_logic_vector(63 downto 0);
        xgmii_rxd      : out std_logic_vector(63 downto 0);
        xgmii_rxc      : out std_logic_vector(7 downto 0);
        xgmii_rx_valid : out std_logic;

        -- RX status (rx_clk domain)
        rx_block_lock  : out std_logic;
        rx_hi_ber      : out std_logic;
        rx_ber_cnt     : out std_logic_vector(15 downto 0)
    );
end entity pcs10gbr;

architecture rtl of pcs10gbr is

    -- TX
    signal enc_hdr  : std_logic_vector(1 downto 0);
    signal enc_pay  : std_logic_vector(63 downto 0);
    signal scr_pay  : std_logic_vector(63 downto 0);
    signal scr_hdr  : std_logic_vector(1 downto 0);
    signal tx_ready : std_logic;
    signal gb_blk   : std_logic_vector(65 downto 0);

    -- RX
    signal rx_blk   : std_logic_vector(65 downto 0);
    signal rx_blk_v : std_logic;
    signal slip     : std_logic;
    signal lock     : std_logic;
    signal hi_ber   : std_logic;
    signal dsc_pay  : std_logic_vector(63 downto 0);
    signal dsc_hdr  : std_logic_vector(1 downto 0);
    signal dsc_v    : std_logic;

begin

    -- ------------------------------------------------------------------ TX
    xgmii_tx_ready <= tx_ready;

    u_enc : entity work.pcs10gbr_enc
        port map (
            clk     => tx_clk,
            rst_n   => tx_rst_n,
            en      => tx_ready,
            xgmii_d => xgmii_txd,
            xgmii_c => xgmii_txc,
            hdr     => enc_hdr,
            pay     => enc_pay
        );

    u_scr : entity work.pcs10gbr_scrambler
        generic map (DESCRAMBLE => 0)
        port map (
            clk   => tx_clk,
            rst_n => tx_rst_n,
            en    => tx_ready,
            din   => enc_pay,
            dout  => scr_pay
        );

    process (tx_clk, tx_rst_n)
    begin
        if tx_rst_n = '0' then
            scr_hdr <= "01";
        elsif rising_edge(tx_clk) then
            if tx_ready = '1' then
                scr_hdr <= enc_hdr;
            end if;
        end if;
    end process;

    gb_blk <= scr_pay & scr_hdr;

    u_gb_tx : entity work.pcs10gbr_gearbox_tx
        port map (
            clk   => tx_clk,
            rst_n => tx_rst_n,
            blk   => gb_blk,
            ready => tx_ready,
            dout  => gt_txdata
        );

    -- ------------------------------------------------------------------ RX
    u_gb_rx : entity work.pcs10gbr_gearbox_rx
        port map (
            clk   => rx_clk,
            rst_n => rx_rst_n,
            din   => gt_rxdata,
            slip  => slip,
            blk   => rx_blk,
            valid => rx_blk_v
        );

    u_lock : entity work.pcs10gbr_block_lock
        port map (
            clk        => rx_clk,
            rst_n      => rx_rst_n,
            valid      => rx_blk_v,
            hdr        => rx_blk(1 downto 0),
            block_lock => lock,
            slip       => slip
        );

    u_ber : entity work.pcs10gbr_ber_mon
        generic map (TIMER_CYCLES => BER_TIMER_CYCLES)
        port map (
            clk        => rx_clk,
            rst_n      => rx_rst_n,
            valid      => rx_blk_v,
            hdr        => rx_blk(1 downto 0),
            block_lock => lock,
            hi_ber     => hi_ber,
            ber_cnt    => rx_ber_cnt
        );

    u_dsc : entity work.pcs10gbr_scrambler
        generic map (DESCRAMBLE => 1)
        port map (
            clk   => rx_clk,
            rst_n => rx_rst_n,
            en    => rx_blk_v,
            din   => rx_blk(65 downto 2),
            dout  => dsc_pay
        );

    process (rx_clk, rx_rst_n)
    begin
        if rx_rst_n = '0' then
            dsc_hdr <= "00";
            dsc_v   <= '0';
        elsif rising_edge(rx_clk) then
            dsc_v <= rx_blk_v;
            if rx_blk_v = '1' then
                dsc_hdr <= rx_blk(1 downto 0);
            end if;
        end if;
    end process;

    u_dec : entity work.pcs10gbr_dec
        port map (
            clk        => rx_clk,
            rst_n      => rx_rst_n,
            en         => dsc_v,
            block_lock => lock,
            hi_ber     => hi_ber,
            hdr        => dsc_hdr,
            pay        => dsc_pay,
            xgmii_d    => xgmii_rxd,
            xgmii_c    => xgmii_rxc,
            valid      => xgmii_rx_valid
        );

    rx_block_lock <= lock;
    rx_hi_ber     <= hi_ber;

end architecture rtl;
