-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- pcs10gbr_gearbox_rx.vhd - 64-bit transceiver word to 66-bit block gearbox
--
-- Runs on the transceiver RX user clock. A 64-bit word (bit 0 first off the
-- wire) comes in every cycle; a 66-bit block comes out, with valid, in 32 of
-- every 33 cycles. A slip pulse drops one bit from the stream, moving the
-- block boundary by one bit; the block-lock machine slips until the sync
-- headers line up.
--
-- The buffer holds cnt bits (0..65) after each cycle, so at most 129 bits are
-- in it while a word is appended.
-- VHDL port of rtl/pcs10gbr_gearbox_rx.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity pcs10gbr_gearbox_rx is
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;
        din   : in  std_logic_vector(63 downto 0);
        slip  : in  std_logic;
        blk   : out std_logic_vector(65 downto 0);  -- {payload, hdr}
        valid : out std_logic
    );
end entity pcs10gbr_gearbox_rx;

architecture rtl of pcs10gbr_gearbox_rx is

    signal buf_q : unsigned(129 downto 0);
    signal cnt   : unsigned(6 downto 0);
    signal tmp   : unsigned(129 downto 0);
    signal n     : unsigned(7 downto 0);
    signal v     : std_logic;

begin

    process (buf_q, cnt, din, slip)
        variable t : unsigned(129 downto 0);
        variable m : unsigned(7 downto 0);
    begin
        t := buf_q or shift_left(resize(unsigned(din), 130), to_integer(cnt));
        m := resize(cnt, 8) + 64;
        if slip = '1' then
            t := shift_right(t, 1);
            m := m - 1;
        end if;
        tmp <= t;
        n   <= m;
        if m >= 66 then
            v <= '1';
        else
            v <= '0';
        end if;
    end process;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            buf_q <= (others => '0');
            cnt   <= (others => '0');
            blk   <= (others => '0');
            valid <= '0';
        elsif rising_edge(clk) then
            valid <= v;
            if v = '1' then
                blk   <= std_logic_vector(tmp(65 downto 0));
                buf_q <= shift_right(tmp, 66);
                cnt   <= n(6 downto 0) - 66;  -- n - 66 < 64, so mod 128 is exact
            else
                buf_q <= tmp;
                cnt   <= n(6 downto 0);
            end if;
        end if;
    end process;

end architecture rtl;
