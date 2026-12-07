-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- pcs10gbr_enc.vhd - 10GBASE-R 64b/66b encoder (IEEE 802.3 clause 49.2.4)
--
-- Encodes one 64-bit XGMII transfer (8 lanes, lane 0 in bits 7..0 and first
-- on the wire) into a 66-bit block: a 2-bit sync header and a 64-bit payload,
-- both LSB first. hdr = "10" (bit 0 = 0, bit 1 = 1, "01" in wire order) for
-- a data block, "01" for a control block. The payload is NOT scrambled here.
--
-- Control block formats (block type in payload(7 downto 0)):
--   0x1E C0..C7      0x2D C0..C3 O4 D5..D7   0x33 C0..C3 S4 D5..D7
--   0x66 O0 D1..D3 S4 D5..D7   0x55 O0 D1..D3 O4 D5..D7
--   0x78 S0 D1..D7   0x4B O0 D1..D3 C4..C7
--   0x87 T0 C1..C7   0x99 D0 T1 C2..C7   0xAA D0 D1 T2 C3..C7
--   0xB4 D0..D2 T3 C4..C7   0xCC D0..D3 T4 C5..C7   0xD2 D0..D4 T5 C6 C7
--   0xE1 D0..D5 T6 C7       0xFF D0..D6 T7
-- The 7-bit control code of lane j is always at payload bits 8+7j upward; the
-- data octets of a terminate block start at payload bit 8; an ordered-set O
-- code is a 4-bit field at 35..32 (lane 0) or 39..36 (lane 4). Unused bits
-- are 0.
--
-- A transfer that matches none of the formats is sent as an error block
-- (0x1E, every lane /E/). The output is registered and advances when en is
-- high (the gearbox's ready).
-- VHDL port of rtl/pcs10gbr_enc.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity pcs10gbr_enc is
    port (
        clk     : in  std_logic;
        rst_n   : in  std_logic;
        en      : in  std_logic;
        xgmii_d : in  std_logic_vector(63 downto 0);
        xgmii_c : in  std_logic_vector(7 downto 0);
        hdr     : out std_logic_vector(1 downto 0);
        pay     : out std_logic_vector(63 downto 0)
    );
end entity pcs10gbr_enc;

architecture rtl of pcs10gbr_enc is

    constant SYNC_DATA : std_logic_vector(1 downto 0) := "10";
    constant SYNC_CTRL : std_logic_vector(1 downto 0) := "01";

    constant X_S : std_logic_vector(7 downto 0) := x"FB";
    constant X_T : std_logic_vector(7 downto 0) := x"FD";

    -- XGMII control character -> 7-bit 10GBASE-R control code
    function cc_ok(x : std_logic_vector(7 downto 0)) return std_logic is
    begin
        case x is
            when x"07" | x"06" | x"FE" | x"1C" | x"3C" | x"7C" | x"BC" | x"DC" | x"F7" =>
                return '1';
            when others =>
                return '0';
        end case;
    end function;

    function cc7(x : std_logic_vector(7 downto 0)) return std_logic_vector is
    begin
        case x is
            when x"07"  => return "0000000";   -- /I/ idle
            when x"06"  => return "0000110";   -- LPI
            when x"1C"  => return "0101101";   -- reserved 0
            when x"3C"  => return "0110011";   -- reserved 1
            when x"7C"  => return "1001011";   -- reserved 2
            when x"BC"  => return "1010101";   -- reserved 3
            when x"DC"  => return "1100110";   -- reserved 4
            when x"F7"  => return "1111000";   -- reserved 5
            when others => return "0011110";   -- /E/ error
        end case;
    end function;

    -- Ordered-set control character -> 4-bit O code
    function o_ok(x : std_logic_vector(7 downto 0)) return boolean is
    begin
        return (x = x"9C") or (x = x"5C");
    end function;

    function o4(x : std_logic_vector(7 downto 0)) return std_logic_vector is
    begin
        if x = x"5C" then
            return "1111";
        else
            return "0000";
        end if;
    end function;

    -- Mask of payload bits 63..8 holding control codes for lanes > kk
    function code_mask(kk : integer) return std_logic_vector is
        variable m : std_logic_vector(55 downto 0);
    begin
        m := (others => '0');
        for j in 0 to 7 loop
            if j > kk then
                m(7*j+6 downto 7*j) := (others => '1');
            end if;
        end loop;
        return m;
    end function;

    -- bits 0 .. n-1 set, n = 0 .. 56
    function low_ones(n : integer) return std_logic_vector is
        variable m : std_logic_vector(55 downto 0);
    begin
        m := (others => '0');
        for j in 0 to 55 loop
            if j < n then
                m(j) := '1';
            end if;
        end loop;
        return m;
    end function;

    -- (0xFF << s) & 0xFF
    function hi_ones8(s : integer) return std_logic_vector is
        variable m : std_logic_vector(7 downto 0);
    begin
        m := (others => '0');
        for j in 0 to 7 loop
            if j >= s then
                m(j) := '1';
            end if;
        end loop;
        return m;
    end function;

    signal l0, l1, l2, l3, l4, l5, l6, l7 : std_logic_vector(7 downto 0);
    signal ok    : std_logic_vector(7 downto 0);
    signal codes : std_logic_vector(55 downto 0);
    signal term  : std_logic_vector(7 downto 0);
    signal h_n   : std_logic_vector(1 downto 0);
    signal p_n   : std_logic_vector(63 downto 0);

begin

    l0 <= xgmii_d( 7 downto  0);
    l1 <= xgmii_d(15 downto  8);
    l2 <= xgmii_d(23 downto 16);
    l3 <= xgmii_d(31 downto 24);
    l4 <= xgmii_d(39 downto 32);
    l5 <= xgmii_d(47 downto 40);
    l6 <= xgmii_d(55 downto 48);
    l7 <= xgmii_d(63 downto 56);

    -- ok(j): lane j is a control character with a 7-bit code
    ok <= (xgmii_c(7) and cc_ok(l7)) & (xgmii_c(6) and cc_ok(l6)) &
          (xgmii_c(5) and cc_ok(l5)) & (xgmii_c(4) and cc_ok(l4)) &
          (xgmii_c(3) and cc_ok(l3)) & (xgmii_c(2) and cc_ok(l2)) &
          (xgmii_c(1) and cc_ok(l1)) & (xgmii_c(0) and cc_ok(l0));

    -- Control codes of all lanes at their block positions
    codes <= cc7(l7) & cc7(l6) & cc7(l5) & cc7(l4) &
             cc7(l3) & cc7(l2) & cc7(l1) & cc7(l0);

    -- Terminate in lane k: lanes 0..k-1 data, lane k /T/, lanes k+1..7 coded
    -- control. term(k) is set when that pattern matches.
    process (xgmii_c, xgmii_d, ok)
    begin
        for k in 0 to 7 loop
            if xgmii_c = hi_ones8(k) and xgmii_d(8*k+7 downto 8*k) = X_T and
               (ok or not hi_ones8(k + 1)) = x"FF" then
                term(k) <= '1';
            else
                term(k) <= '0';
            end if;
        end loop;
    end process;

    process (xgmii_c, xgmii_d, ok, codes, term, l0, l4)
        variable h : std_logic_vector(1 downto 0);
        variable p : std_logic_vector(63 downto 0);
        variable dterm : std_logic_vector(55 downto 0);
    begin
        h := SYNC_CTRL;
        p := "0011110" & "0011110" & "0011110" & "0011110" &
             "0011110" & "0011110" & "0011110" & "0011110" & x"1E";   -- error block
        dterm := (others => '0');
        if xgmii_c = x"00" then
            h := SYNC_DATA;
            p := xgmii_d;
        elsif ok = x"FF" then
            p := codes & x"1E";
        elsif xgmii_c = x"01" and l0 = X_S then
            p := xgmii_d(63 downto 8) & x"78";
        elsif xgmii_c = x"1F" and ok(3 downto 0) = "1111" and l4 = X_S then
            p := xgmii_d(63 downto 40) & "0000" & codes(27 downto 0) & x"33";
        elsif xgmii_c = x"1F" and ok(3 downto 0) = "1111" and o_ok(l4) then
            p := xgmii_d(63 downto 40) & o4(l4) & codes(27 downto 0) & x"2D";
        elsif xgmii_c = x"11" and o_ok(l0) and l4 = X_S then
            p := xgmii_d(63 downto 40) & "0000" & o4(l0) & xgmii_d(31 downto 8) & x"66";
        elsif xgmii_c = x"11" and o_ok(l0) and o_ok(l4) then
            p := xgmii_d(63 downto 40) & o4(l4) & o4(l0) & xgmii_d(31 downto 8) & x"55";
        elsif xgmii_c = x"F1" and o_ok(l0) and ok(7 downto 4) = "1111" then
            p := codes(55 downto 28) & o4(l0) & xgmii_d(31 downto 8) & x"4B";
        else
            for t in 0 to 7 loop
                if term(t) = '1' then
                    -- data octets 0..t-1 move up one byte, behind the type
                    dterm := xgmii_d(55 downto 0) and low_ones(8 * t);
                    p(63 downto 8) := dterm or (codes and code_mask(t));
                    case t is
                        when 0      => p(7 downto 0) := x"87";
                        when 1      => p(7 downto 0) := x"99";
                        when 2      => p(7 downto 0) := x"AA";
                        when 3      => p(7 downto 0) := x"B4";
                        when 4      => p(7 downto 0) := x"CC";
                        when 5      => p(7 downto 0) := x"D2";
                        when 6      => p(7 downto 0) := x"E1";
                        when others => p(7 downto 0) := x"FF";
                    end case;
                end if;
            end loop;
        end if;
        h_n <= h;
        p_n <= p;
    end process;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            hdr <= SYNC_CTRL;
            pay <= x"00000000000000" & x"1E";   -- idle block
        elsif rising_edge(clk) then
            if en = '1' then
                hdr <= h_n;
                pay <= p_n;
            end if;
        end if;
    end process;

end architecture rtl;
