-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- pcs10gbr_ber_mon.vhd - 10GBASE-R BER monitor (IEEE 802.3 clause
-- 49.2.13.2.7)
--
-- While block lock holds, counts invalid sync headers in windows of
-- TIMER_CYCLES clocks (125 us; 20142 cycles at 161.13 MHz). hi_ber rises as
-- soon as 16 are seen in one window and falls at the end of a window with
-- fewer than 16. ber_cnt counts invalid headers seen since reset, saturating,
-- for the status registers.
-- VHDL port of rtl/pcs10gbr_ber_mon.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity pcs10gbr_ber_mon is
    generic (
        TIMER_CYCLES : integer := 20142
    );
    port (
        clk        : in  std_logic;
        rst_n      : in  std_logic;
        valid      : in  std_logic;
        hdr        : in  std_logic_vector(1 downto 0);
        block_lock : in  std_logic;
        hi_ber     : out std_logic;
        ber_cnt    : out std_logic_vector(15 downto 0)
    );
end entity pcs10gbr_ber_mon;

architecture rtl of pcs10gbr_ber_mon is

    signal timer   : unsigned(15 downto 0);
    signal win_cnt : unsigned(4 downto 0);
    signal cnt_q   : unsigned(15 downto 0);
    signal bad     : std_logic;
    signal cnt_now : unsigned(4 downto 0);

begin

    -- timer is 16 bits: a longer window would never end and hi_ber would
    -- never clear. (Verilog instantiates a module that does not exist, named
    -- after the error; VHDL asserts.)
    assert not ((TIMER_CYCLES < 1) or (TIMER_CYCLES > 65536))
        report "EMACZERO_CONFIG_ERROR_pcs10gbr_ber_mon_timer_cycles_must_be_1_to_65536"
        severity failure;

    bad     <= valid and block_lock and not (hdr(0) xor hdr(1));
    -- count including this cycle, saturating at 16
    cnt_now <= win_cnt + 1 when (bad = '1' and win_cnt /= 16) else win_cnt;
    ber_cnt <= std_logic_vector(cnt_q);

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            hi_ber  <= '0';
            cnt_q   <= (others => '0');
            timer   <= (others => '0');
            win_cnt <= (others => '0');
        elsif rising_edge(clk) then
            if bad = '1' and cnt_q /= x"FFFF" then
                cnt_q <= cnt_q + 1;
            end if;
            if block_lock = '0' then
                hi_ber  <= '0';
                timer   <= (others => '0');
                win_cnt <= (others => '0');
            else
                if cnt_now = 16 then
                    hi_ber <= '1';
                end if;
                if timer = to_unsigned((TIMER_CYCLES - 1) mod 65536, 16) then
                    timer   <= (others => '0');
                    win_cnt <= (others => '0');
                    if cnt_now /= 16 then
                        hi_ber <= '0';
                    end if;
                else
                    timer   <= timer + 1;
                    win_cnt <= cnt_now;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
