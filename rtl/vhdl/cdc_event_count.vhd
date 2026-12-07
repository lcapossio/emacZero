-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- cdc_event_count.vhd - count single-cycle events in one clock domain, read
-- the count in another
--
-- The source counts inc pulses (at most one per src_clk, any rate) and holds
-- the count in Gray code, so it changes by one bit at a time and crosses
-- through a two-flop synchronizer whole. The destination converts it back to
-- binary. The count wraps: a reader adds its growth since the last look to a
-- counter of its own (eth_mac_sys_10g does this every cycle, so WIDTH only
-- has to cover the events of a few dst_clk cycles). count lags the source by
-- about three dst_clk cycles. Reset both ends together (and the reader's
-- last look with them), or the count jumps.
-- VHDL port of rtl/cdc_event_count.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity cdc_event_count is
    generic (
        WIDTH : integer := 32
    );
    port (
        src_clk   : in  std_logic;
        src_rst_n : in  std_logic;
        inc       : in  std_logic;

        dst_clk   : in  std_logic;
        dst_rst_n : in  std_logic;
        count     : out std_logic_vector(WIDTH-1 downto 0)
    );
end entity cdc_event_count;

architecture rtl of cdc_event_count is

    signal bin  : unsigned(WIDTH-1 downto 0);
    signal gray : std_logic_vector(WIDTH-1 downto 0);
    signal g_s1 : std_logic_vector(WIDTH-1 downto 0);
    signal g_s2 : std_logic_vector(WIDTH-1 downto 0);

    attribute ASYNC_REG : string;
    attribute ASYNC_REG of g_s1 : signal is "TRUE";
    attribute ASYNC_REG of g_s2 : signal is "TRUE";

    function gray2bin(g : std_logic_vector(WIDTH-1 downto 0)) return std_logic_vector is
        variable b : std_logic_vector(WIDTH-1 downto 0);
    begin
        b := g;
        for i in 1 to WIDTH-1 loop
            b := b xor std_logic_vector(shift_right(unsigned(g), i));
        end loop;
        return b;
    end function;

begin

    process (src_clk, src_rst_n)
        variable n : unsigned(WIDTH-1 downto 0);
    begin
        if src_rst_n = '0' then
            bin  <= (others => '0');
            gray <= (others => '0');
        elsif rising_edge(src_clk) then
            if inc = '1' then
                n    := bin + 1;
                bin  <= n;
                gray <= std_logic_vector(n xor shift_right(n, 1));
            end if;
        end if;
    end process;

    process (dst_clk, dst_rst_n)
    begin
        if dst_rst_n = '0' then
            g_s1  <= (others => '0');
            g_s2  <= (others => '0');
            count <= (others => '0');
        elsif rising_edge(dst_clk) then
            g_s1  <= gray;
            g_s2  <= g_s1;
            count <= gray2bin(g_s2);
        end if;
    end process;

end architecture rtl;
