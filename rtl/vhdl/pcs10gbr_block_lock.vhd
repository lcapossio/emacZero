-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- pcs10gbr_block_lock.vhd - 10GBASE-R block lock (IEEE 802.3 clause
-- 49.2.13.2.6)
--
-- Tests the sync header of each block (valid when the two bits differ).
--   - Out of lock: the first invalid header slips the gearbox one bit; 64
--     valid headers in a row give block lock.
--   - In lock: headers are counted in windows of 64; 16 invalid headers in a
--     window drop lock and slip. A window with fewer resets the counts.
-- After a slip, SLIP_WAIT blocks are ignored while the gearbox pipeline
-- refills at the new boundary.
-- VHDL port of rtl/pcs10gbr_block_lock.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity pcs10gbr_block_lock is
    generic (
        SLIP_WAIT : integer := 4
    );
    port (
        clk        : in  std_logic;
        rst_n      : in  std_logic;
        valid      : in  std_logic;                     -- a block on hdr
        hdr        : in  std_logic_vector(1 downto 0);
        block_lock : out std_logic;
        slip       : out std_logic                      -- one-cycle pulse to the gearbox
    );
end entity pcs10gbr_block_lock;

architecture rtl of pcs10gbr_block_lock is

    signal lock_q   : std_logic;
    signal sh_cnt   : unsigned(6 downto 0);     -- headers tested in this window, 0..64
    signal inv_cnt  : unsigned(4 downto 0);     -- invalid headers in this window, 0..16
    signal wait_cnt : unsigned(3 downto 0);
    signal sh_valid : std_logic;

begin

    sh_valid   <= hdr(0) xor hdr(1);
    block_lock <= lock_q;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            lock_q   <= '0';
            slip     <= '0';
            sh_cnt   <= (others => '0');
            inv_cnt  <= (others => '0');
            wait_cnt <= (others => '0');
        elsif rising_edge(clk) then
            slip <= '0';
            if valid = '1' then
                if wait_cnt /= 0 then
                    wait_cnt <= wait_cnt - 1;
                elsif lock_q = '0' then
                    if sh_valid = '1' then
                        if sh_cnt = 63 then
                            lock_q  <= '1';
                            sh_cnt  <= (others => '0');
                            inv_cnt <= (others => '0');
                        else
                            sh_cnt <= sh_cnt + 1;
                        end if;
                    else
                        slip     <= '1';
                        sh_cnt   <= (others => '0');
                        inv_cnt  <= (others => '0');
                        wait_cnt <= to_unsigned(SLIP_WAIT mod 16, 4);
                    end if;
                else
                    if sh_valid = '0' and inv_cnt = 15 then
                        lock_q   <= '0';
                        slip     <= '1';
                        sh_cnt   <= (others => '0');
                        inv_cnt  <= (others => '0');
                        wait_cnt <= to_unsigned(SLIP_WAIT mod 16, 4);
                    elsif sh_cnt = 63 then
                        sh_cnt  <= (others => '0');
                        inv_cnt <= (others => '0');
                    else
                        sh_cnt <= sh_cnt + 1;
                        if sh_valid = '0' then
                            inv_cnt <= inv_cnt + 1;
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
