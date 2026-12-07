-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- pcs10gbr_gearbox_tx.vhd - 66-bit block to 64-bit transceiver word gearbox
--
-- Runs on the transceiver TX user clock (line rate / 64, 161.13 MHz at
-- 10.3125 Gb/s). A 64-bit word goes out every cycle (bit 0 first on the
-- wire); a 66-bit block (bit 0 = sync header bit 0) is taken in 32 of every
-- 33 cycles. ready is high in the cycles that take a block, and the encode
-- pipeline advances only then.
--
-- The buffer holds cnt bits (an even number, 0..64). With fewer than 64 bits
-- held a block is appended; 64 bits leave every cycle.
-- VHDL port of rtl/pcs10gbr_gearbox_tx.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity pcs10gbr_gearbox_tx is
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;
        blk   : in  std_logic_vector(65 downto 0);   -- {payload, hdr}
        ready : out std_logic;                       -- blk is taken this cycle
        dout  : out std_logic_vector(63 downto 0)
    );
end entity pcs10gbr_gearbox_tx;

architecture rtl of pcs10gbr_gearbox_tx is

    signal buf_q   : unsigned(129 downto 0);
    signal cnt     : unsigned(6 downto 0);          -- bits held, 0..64
    signal ready_i : std_logic;
    signal tmp     : unsigned(129 downto 0);
    signal n       : unsigned(7 downto 0);

begin

    ready_i <= '1' when cnt < 64 else '0';
    ready   <= ready_i;

    process (buf_q, cnt, ready_i, blk)
    begin
        tmp <= buf_q;
        n   <= resize(cnt, 8);
        if ready_i = '1' then
            tmp <= buf_q or shift_left(resize(unsigned(blk), 130), to_integer(cnt));
            n   <= resize(cnt, 8) + 66;
        end if;
    end process;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            buf_q <= (others => '0');
            cnt   <= (others => '0');
            dout  <= (others => '0');
        elsif rising_edge(clk) then
            dout  <= std_logic_vector(tmp(63 downto 0));
            buf_q <= shift_right(tmp, 64);
            cnt   <= n(6 downto 0) - 64;    -- n - 64 < 128, so mod 128 is exact
        end if;
    end process;

end architecture rtl;
