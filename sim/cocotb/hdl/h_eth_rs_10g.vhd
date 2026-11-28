-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- Test harness: eth_rs_10g with its RX and TX sides on one clock (VHDL twin
-- of h_eth_rs_10g.v).
library ieee;
use ieee.std_logic_1164.all;

entity h_eth_rs_10g is
    port (
        clk      : in  std_logic;
        rst_n    : in  std_logic;
        rxd      : in  std_logic_vector(63 downto 0);
        rxc      : in  std_logic_vector(7 downto 0);
        rx_valid : in  std_logic;
        rx_fault : out std_logic_vector(1 downto 0);
        tx_ce    : in  std_logic;
        mac_txd  : in  std_logic_vector(63 downto 0);
        mac_txc  : in  std_logic_vector(7 downto 0);
        txd      : out std_logic_vector(63 downto 0);
        txc      : out std_logic_vector(7 downto 0);
        tx_fault : out std_logic
    );
end entity h_eth_rs_10g;

architecture rtl of h_eth_rs_10g is
begin
    u_rs : entity work.eth_rs_10g
        port map (
            rx_clk => clk, rx_rst_n => rst_n,
            rxd => rxd, rxc => rxc, rx_valid => rx_valid, rx_fault => rx_fault,
            tx_clk => clk, tx_rst_n => rst_n, tx_ce => tx_ce,
            mac_txd => mac_txd, mac_txc => mac_txc,
            txd => txd, txc => txc, tx_fault => tx_fault
        );
end architecture rtl;
