-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- crc32_d64.vhd - Ethernet CRC-32 over up to eight bytes per step
--
-- Combinational. crc_out is crc_in advanced over data(8*i+7 downto 8*i) for
-- i = 0 .. nbytes-1, byte 0 first, with the same convention as the byte-wide
-- TX MAC: reflected polynomial 0xEDB88320, the register starts at all ones,
-- the FCS is not crc sent least significant byte first (zlib.crc32).
-- nbytes = 0 passes crc_in through; values above 8 count as 8.
-- VHDL port of rtl/crc32_d64.v (formally proven equivalent; see sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity crc32_d64 is
    port (
        crc_in  : in  std_logic_vector(31 downto 0);
        data    : in  std_logic_vector(63 downto 0);
        nbytes  : in  std_logic_vector(3 downto 0);
        crc_out : out std_logic_vector(31 downto 0)
    );
end entity crc32_d64;

architecture rtl of crc32_d64 is

    function crc_step_byte(crc : std_logic_vector(31 downto 0);
                           d   : std_logic_vector(7 downto 0))
        return std_logic_vector is
        variable c : std_logic_vector(31 downto 0);
    begin
        c := crc xor (x"000000" & d);
        for b in 0 to 7 loop
            if c(0) = '1' then
                c := ('0' & c(31 downto 1)) xor x"EDB88320";
            else
                c := '0' & c(31 downto 1);
            end if;
        end loop;
        return c;
    end function;

begin

    process (crc_in, data, nbytes)
        variable c : std_logic_vector(31 downto 0);
        variable o : std_logic_vector(31 downto 0);
    begin
        c := crc_in;
        o := crc_in;
        for i in 0 to 7 loop
            c := crc_step_byte(c, data(8*i+7 downto 8*i));
            if unsigned(nbytes) > i then
                o := c;
            end if;
        end loop;
        crc_out <= o;
    end process;

end architecture rtl;
