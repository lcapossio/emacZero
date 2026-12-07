-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- pcs10gbr_dec.vhd - 10GBASE-R 64b/66b decoder and receive state machine
--
-- IEEE 802.3 clause 49.2.11 / 49.2.13. Takes descrambled 66-bit blocks
-- (hdr, payload; formats as in pcs10gbr_enc) and produces 64-bit XGMII
-- transfers (lane 0 in bits 7..0).
--
-- Each block is classified as C (control or ordered set: 0x1E, 0x2D, 0x4B,
-- 0x55), S (start: 0x33, 0x66, 0x78), T (terminate: 0x87..0xFF), D (data) or
-- E (anything else, including an invalid sync header, an unknown block type
-- or an invalid control code). The receive state machine then checks the
-- sequence:
--   INIT, C, T: C -> C, S -> D, else E
--   D:          D -> D, T followed by S or C -> T, else E
--   E:          C -> C, D -> D, T followed by S or C -> T, else E
-- A block that breaks the sequence is replaced by an error block (every
-- lane /E/). Without block lock, or with hi_ber, the output is a local fault
-- ordered set in both halves and the machine returns to INIT.
--
-- The T check needs the following block, so the decoder holds one block:
-- a block is decoded and output when the next one arrives (en high).
-- VHDL port of rtl/pcs10gbr_dec.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity pcs10gbr_dec is
    port (
        clk        : in  std_logic;
        rst_n      : in  std_logic;
        en         : in  std_logic;                     -- a new block on hdr / pay
        block_lock : in  std_logic;
        hi_ber     : in  std_logic;
        hdr        : in  std_logic_vector(1 downto 0);
        pay        : in  std_logic_vector(63 downto 0);
        xgmii_d    : out std_logic_vector(63 downto 0);
        xgmii_c    : out std_logic_vector(7 downto 0);
        valid      : out std_logic                      -- one cycle per output transfer
    );
end entity pcs10gbr_dec;

architecture rtl of pcs10gbr_dec is

    constant SYNC_DATA : std_logic_vector(1 downto 0) := "10";
    constant SYNC_CTRL : std_logic_vector(1 downto 0) := "01";

    constant R_C : unsigned(2 downto 0) := "000";
    constant R_S : unsigned(2 downto 0) := "001";
    constant R_T : unsigned(2 downto 0) := "010";
    constant R_D : unsigned(2 downto 0) := "011";
    constant R_E : unsigned(2 downto 0) := "100";

    constant S_INIT : unsigned(2 downto 0) := "000";
    constant S_C    : unsigned(2 downto 0) := "001";
    constant S_D    : unsigned(2 downto 0) := "010";
    constant S_T    : unsigned(2 downto 0) := "011";
    constant S_E    : unsigned(2 downto 0) := "100";

    constant E_D  : std_logic_vector(63 downto 0) := x"FEFEFEFEFEFEFEFE";
    constant LF_D : std_logic_vector(63 downto 0) := x"0100009C0100009C";  -- local fault, both halves
    constant LF_C : std_logic_vector(7 downto 0)  := x"11";

    -- 7-bit control code -> XGMII control character
    function code_ok(x : std_logic_vector(6 downto 0)) return std_logic is
    begin
        case x is
            when "0000000" | "0000110" | "0011110" | "0101101" | "0110011" |
                 "1001011" | "1010101" | "1100110" | "1111000" =>
                return '1';
            when others =>
                return '0';
        end case;
    end function;

    function xc(x : std_logic_vector(6 downto 0)) return std_logic_vector is
    begin
        case x is
            when "0000000" => return x"07";
            when "0000110" => return x"06";
            when "0101101" => return x"1C";
            when "0110011" => return x"3C";
            when "1001011" => return x"7C";
            when "1010101" => return x"BC";
            when "1100110" => return x"DC";
            when "1111000" => return x"F7";
            when others    => return x"FE";
        end case;
    end function;

    function o_valid(o : std_logic_vector(3 downto 0)) return boolean is
    begin
        return (o = "0000") or (o = "1111");
    end function;

    function ox(o : std_logic_vector(3 downto 0)) return std_logic_vector is
    begin
        if o = "1111" then
            return x"5C";
        else
            return x"9C";
        end if;
    end function;

    -- lanes kk and up have valid codes
    function hi_ok(v : std_logic_vector(7 downto 0); kk : integer) return boolean is
        variable m : std_logic_vector(7 downto 0);
    begin
        for j in 0 to 7 loop
            if j >= kk then
                m(j) := '0';
            else
                m(j) := '1';
            end if;
        end loop;
        return (v or m) = x"FF";
    end function;

    signal d_n    : std_logic_vector(63 downto 0);
    signal c_n    : std_logic_vector(7 downto 0);
    signal r_n    : unsigned(2 downto 0);

    signal cur_d  : std_logic_vector(63 downto 0);
    signal cur_c  : std_logic_vector(7 downto 0);
    signal cur_r  : unsigned(2 downto 0);
    signal cur_v  : std_logic;
    signal st     : unsigned(2 downto 0);
    signal nxt_sc : boolean;

begin

    -- ---- Combinational decode of the incoming block ----
    process (hdr, pay)
        variable vok : std_logic_vector(7 downto 0);    -- control code of lane j valid
        variable xcs : std_logic_vector(63 downto 0);   -- XGMII characters for all 8 code positions
        variable d   : std_logic_vector(63 downto 0);
        variable c   : std_logic_vector(7 downto 0);
        variable r   : unsigned(2 downto 0);
        variable bt  : std_logic_vector(7 downto 0);
    begin
        bt := pay(7 downto 0);
        for j in 0 to 7 loop
            vok(j) := code_ok(pay(8 + 7*j + 6 downto 8 + 7*j));
            xcs(8*j+7 downto 8*j) := xc(pay(8 + 7*j + 6 downto 8 + 7*j));
        end loop;
        d := E_D;
        c := x"FF";
        r := R_E;
        if hdr = SYNC_DATA then
            d := pay;
            c := x"00";
            r := R_D;
        elsif hdr = SYNC_CTRL then
            case bt is
                when x"1E" =>
                    if vok = x"FF" then
                        d := xcs; c := x"FF"; r := R_C;
                    end if;
                when x"2D" =>
                    if vok(3 downto 0) = "1111" and o_valid(pay(39 downto 36)) then
                        d := pay(63 downto 40) & ox(pay(39 downto 36)) & xcs(31 downto 0);
                        c := x"1F"; r := R_C;
                    end if;
                when x"33" =>
                    if vok(3 downto 0) = "1111" then
                        d := pay(63 downto 40) & x"FB" & xcs(31 downto 0);
                        c := x"1F"; r := R_S;
                    end if;
                when x"66" =>
                    if o_valid(pay(35 downto 32)) then
                        d := pay(63 downto 40) & x"FB" & pay(31 downto 8) & ox(pay(35 downto 32));
                        c := x"11"; r := R_S;
                    end if;
                when x"55" =>
                    if o_valid(pay(35 downto 32)) and o_valid(pay(39 downto 36)) then
                        d := pay(63 downto 40) & ox(pay(39 downto 36)) & pay(31 downto 8) &
                             ox(pay(35 downto 32));
                        c := x"11"; r := R_C;
                    end if;
                when x"78" =>
                    d := pay(63 downto 8) & x"FB";
                    c := x"01"; r := R_S;
                when x"4B" =>
                    if o_valid(pay(35 downto 32)) and vok(7 downto 4) = "1111" then
                        d := xcs(63 downto 32) & pay(31 downto 8) & ox(pay(35 downto 32));
                        c := x"F1"; r := R_C;
                    end if;
                when x"87" =>
                    if hi_ok(vok, 1) then
                        d := xcs(63 downto 8) & x"FD";
                        c := x"FF"; r := R_T;
                    end if;
                when x"99" =>
                    if hi_ok(vok, 2) then
                        d := xcs(63 downto 16) & x"FD" & pay(15 downto 8);
                        c := x"FE"; r := R_T;
                    end if;
                when x"AA" =>
                    if hi_ok(vok, 3) then
                        d := xcs(63 downto 24) & x"FD" & pay(23 downto 8);
                        c := x"FC"; r := R_T;
                    end if;
                when x"B4" =>
                    if hi_ok(vok, 4) then
                        d := xcs(63 downto 32) & x"FD" & pay(31 downto 8);
                        c := x"F8"; r := R_T;
                    end if;
                when x"CC" =>
                    if hi_ok(vok, 5) then
                        d := xcs(63 downto 40) & x"FD" & pay(39 downto 8);
                        c := x"F0"; r := R_T;
                    end if;
                when x"D2" =>
                    if hi_ok(vok, 6) then
                        d := xcs(63 downto 48) & x"FD" & pay(47 downto 8);
                        c := x"E0"; r := R_T;
                    end if;
                when x"E1" =>
                    if hi_ok(vok, 7) then
                        d := xcs(63 downto 56) & x"FD" & pay(55 downto 8);
                        c := x"C0"; r := R_T;
                    end if;
                when x"FF" =>
                    d := x"FD" & pay(63 downto 8);
                    c := x"80"; r := R_T;
                when others =>
                    null;
            end case;
            if r = R_E then
                d := E_D;
                c := x"FF";
            end if;
        end if;
        d_n <= d;
        c_n <= c;
        r_n <= r;
    end process;

    -- ---- Held block and receive state machine ----
    nxt_sc <= (r_n = R_S) or (r_n = R_C);

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            cur_d   <= LF_D;
            cur_c   <= LF_C;
            cur_r   <= R_E;
            cur_v   <= '0';
            st      <= S_INIT;
            xgmii_d <= LF_D;
            xgmii_c <= LF_C;
            valid   <= '0';
        elsif rising_edge(clk) then
            valid <= '0';
            if block_lock = '0' or hi_ber = '1' then
                st    <= S_INIT;
                cur_v <= '0';
                if en = '1' then
                    xgmii_d <= LF_D;
                    xgmii_c <= LF_C;
                    valid   <= '1';
                end if;
            elsif en = '1' then
                cur_d <= d_n;
                cur_c <= c_n;
                cur_r <= r_n;
                cur_v <= '1';
                valid <= '1';
                if cur_v = '0' then
                    -- first block after lock: nothing held yet
                    xgmii_d <= LF_D;
                    xgmii_c <= LF_C;
                else
                    xgmii_d <= E_D;
                    xgmii_c <= x"FF";
                    if st = S_D then
                        if cur_r = R_D then
                            xgmii_d <= cur_d; xgmii_c <= cur_c; st <= S_D;
                        elsif cur_r = R_T and nxt_sc then
                            xgmii_d <= cur_d; xgmii_c <= cur_c; st <= S_T;
                        else
                            st <= S_E;
                        end if;
                    elsif st = S_E then
                        if cur_r = R_C then
                            xgmii_d <= cur_d; xgmii_c <= cur_c; st <= S_C;
                        elsif cur_r = R_D then
                            xgmii_d <= cur_d; xgmii_c <= cur_c; st <= S_D;
                        elsif cur_r = R_T and nxt_sc then
                            xgmii_d <= cur_d; xgmii_c <= cur_c; st <= S_T;
                        else
                            st <= S_E;
                        end if;
                    else    -- INIT, C, T
                        if cur_r = R_C then
                            xgmii_d <= cur_d; xgmii_c <= cur_c; st <= S_C;
                        elsif cur_r = R_S then
                            xgmii_d <= cur_d; xgmii_c <= cur_c; st <= S_D;
                        else
                            st <= S_E;
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
