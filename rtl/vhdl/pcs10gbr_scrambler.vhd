-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- pcs10gbr_scrambler.vhd - 10GBASE-R self-synchronizing scrambler and
-- descrambler
--
-- IEEE 802.3 clause 49.2.6: G(x) = 1 + x^39 + x^58, applied to the 64 payload
-- bits of each 66-bit block (the 2-bit sync header is not scrambled). Bit 0 of
-- the payload is the first bit on the wire.
--
--   DESCRAMBLE = 0 (TX): out[i] = in[i] ^ out[i-39] ^ out[i-58]
--   DESCRAMBLE = 1 (RX): out[i] = in[i] ^ in[i-39]  ^ in[i-58]
--
-- The state is the last 58 bits of the scrambled stream (out for TX, in for
-- RX), st(57) the most recent. One 64-bit block is processed per cycle in
-- which en is high; the result is registered.
-- VHDL port of rtl/pcs10gbr_scrambler.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;

entity pcs10gbr_scrambler is
    generic (
        DESCRAMBLE : integer := 0
    );
    port (
        clk   : in  std_logic;
        rst_n : in  std_logic;
        en    : in  std_logic;
        din   : in  std_logic_vector(63 downto 0);
        dout  : out std_logic_vector(63 downto 0)
    );
end entity pcs10gbr_scrambler;

architecture rtl of pcs10gbr_scrambler is

    signal st   : std_logic_vector(57 downto 0);
    signal res  : std_logic_vector(63 downto 0);
    signal st_n : std_logic_vector(57 downto 0);

begin

    -- e(j) = st(j) for j < 58, else the scrambled-stream bit j-58 of this block
    process (st, din)
        variable e : std_logic_vector(121 downto 0);
        variable r : std_logic_vector(63 downto 0);
    begin
        e := (others => '0');
        e(57 downto 0) := st;
        for i in 0 to 63 loop
            r(i) := din(i) xor e(i) xor e(i + 19);
            if DESCRAMBLE /= 0 then
                e(58 + i) := din(i);
            else
                e(58 + i) := r(i);
            end if;
        end loop;
        res  <= r;
        st_n <= e(121 downto 64);
    end process;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            st   <= (others => '1');
            dout <= (others => '0');
        elsif rising_edge(clk) then
            if en = '1' then
                st   <= st_n;
                dout <= res;
            end if;
        end if;
    end process;

end architecture rtl;
