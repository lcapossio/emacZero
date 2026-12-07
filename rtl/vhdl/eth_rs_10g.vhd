-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- eth_rs_10g.vhd - 10G reconciliation sublayer link fault signalling
-- (IEEE 802.3 clause 46.3.4) on a 64-bit XGMII: two 32-bit columns per word,
-- column 0 in bits 31..0 / 3..0, lane 0 in the low byte of each.
--
-- RX (rx_clk, one word per rx_valid): a column is a fault sequence when lane
-- 0 is the sequence control character 0x9C, lanes 1..3 are data, lanes 1 and
-- 2 are 0x00, and lane 3 is 0x01 (local fault) or 0x02 (remote fault). The
-- link fault state machine of IEEE 802.3 figure 46-11: four fault sequences
-- of one type in a row, each with fewer than 128 columns without a fault
-- sequence before it, report that fault. A sequence of the other type starts
-- the count of four again with that type; a fault already reported stays
-- reported meanwhile. 128 columns in a row with no fault sequence of either
-- type clear the report and the count. A PCS without block lock sends local
-- fault sequences, so a lost link reports a local fault here.
--
-- TX (tx_clk, one word per tx_ce): with a local fault reported, every word
-- the MAC sends that is all idles goes out as two remote fault sequences, to
-- tell the far end. With either fault reported, tx_fault asks the MAC side to
-- start no new frame (the frame part-way out is finished: idle words follow
-- it, and become remote fault sequences with a local fault). The output is
-- registered: one word of latency.
--
-- rx_fault (rx_clk) is the reported fault, coded "00" none, "01" local,
-- "11" remote: bit 0 is "any fault". The TX side takes two single bits
-- across, each through its own two-flop synchronizer: bit 0 of rx_fault, and
-- a register that is 1 with a local fault. tx_fault is either bit; remote
-- fault sequences go out only with both. Whatever order the two bits arrive
-- in, a transition shows no fault that was not reported, and no remote fault
-- sequences without a local fault. rx_fault is also a 2-bit code for other
-- clock domains (eth_mac_sys_10g STATUS): there the code passes through
-- "01" or "10" between none and remote, which a reader must filter.
-- VHDL port of rtl/eth_rs_10g.v (formally proven equivalent; see sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity eth_rs_10g is
    port (
        -- RX (rx_clk)
        rx_clk   : in  std_logic;
        rx_rst_n : in  std_logic;
        rxd      : in  std_logic_vector(63 downto 0);
        rxc      : in  std_logic_vector(7 downto 0);
        rx_valid : in  std_logic;
        rx_fault : out std_logic_vector(1 downto 0);
        -- TX (tx_clk)
        tx_clk   : in  std_logic;
        tx_rst_n : in  std_logic;
        tx_ce    : in  std_logic;
        mac_txd  : in  std_logic_vector(63 downto 0);
        mac_txc  : in  std_logic_vector(7 downto 0);
        txd      : out std_logic_vector(63 downto 0);
        txc      : out std_logic_vector(7 downto 0);
        tx_fault : out std_logic
    );
end entity eth_rs_10g;

architecture rtl of eth_rs_10g is

    constant F_NONE   : std_logic_vector(1 downto 0) := "00";
    constant F_LOCAL  : std_logic_vector(1 downto 0) := "01";
    constant F_REMOTE : std_logic_vector(1 downto 0) := "11";
    constant S_OK     : std_logic_vector(1 downto 0) := "00";
    constant S_COUNT  : std_logic_vector(1 downto 0) := "01";
    constant S_FAULT  : std_logic_vector(1 downto 0) := "10";

    constant IDLE_D : std_logic_vector(63 downto 0) := x"0707070707070707";
    constant RF_D   : std_logic_vector(63 downto 0) := x"0200009C0200009C";

    -- =========================================================================
    -- RX: link fault state machine, two columns per word
    -- =========================================================================
    -- column kind: 0 none, F_LOCAL, F_REMOTE
    function col_seq(d : std_logic_vector(31 downto 0);
                     c : std_logic_vector(3 downto 0)) return std_logic_vector is
    begin
        if c = "0001" and d(7 downto 0) = x"9C" and d(23 downto 8) = x"0000" and
           d(31 downto 24) = x"01" then
            return F_LOCAL;
        elsif c = "0001" and d(7 downto 0) = x"9C" and d(23 downto 8) = x"0000" and
              d(31 downto 24) = x"02" then
            return F_REMOTE;
        else
            return F_NONE;
        end if;
    end function;

    -- state {fault(1:0), st(1:0), typ(1:0), seqs(1:0), cols(7:0)}: 16 bits.
    -- typ: the type of the last fault sequence; seqs: how many of that type
    -- in a row (S_COUNT); cols: columns without a fault sequence since it.
    function step(s : std_logic_vector(15 downto 0);
                  k : std_logic_vector(1 downto 0)) return std_logic_vector is
        variable f, st, typ : std_logic_vector(1 downto 0);
        variable seqs       : unsigned(1 downto 0);
        variable cols       : unsigned(7 downto 0);
    begin
        f    := s(15 downto 14);
        st   := s(13 downto 12);
        typ  := s(11 downto 10);
        seqs := unsigned(s(9 downto 8));
        cols := unsigned(s(7 downto 0));
        if st = S_OK then
            if k /= F_NONE then
                st := S_COUNT; typ := k; seqs := "01"; cols := (others => '0');
            end if;
        elsif k = F_NONE then
            -- the 128th column in a row without a fault sequence
            if cols = 127 then
                st := S_OK; f := F_NONE; cols := (others => '0');
            else
                cols := cols + 1;
            end if;
        elsif k /= typ then
            -- the other type: count it from one; the fault stays
            st := S_COUNT; typ := k; seqs := "01"; cols := (others => '0');
        else
            if st = S_COUNT then
                if seqs = 3 then
                    st := S_FAULT; f := typ;
                else
                    seqs := seqs + 1;
                end if;
            end if;
            cols := (others => '0');
        end if;
        return f & st & typ & std_logic_vector(seqs) & std_logic_vector(cols);
    end function;

    signal lf_s       : std_logic_vector(15 downto 0);
    signal lf_1       : std_logic_vector(15 downto 0);
    signal lf_2       : std_logic_vector(15 downto 0);
    signal rx_fault_q : std_logic_vector(1 downto 0);
    signal rx_local   : std_logic;          -- rx_fault = F_LOCAL, for the TX side

    signal any_s      : std_logic_vector(1 downto 0);
    signal loc_s      : std_logic_vector(1 downto 0);
    signal send_rf    : std_logic;
    signal idle_word  : std_logic;

    attribute ASYNC_REG : string;
    attribute ASYNC_REG of any_s : signal is "TRUE";
    attribute ASYNC_REG of loc_s : signal is "TRUE";

begin

    lf_1     <= step(lf_s, col_seq(rxd(31 downto 0), rxc(3 downto 0)));
    lf_2     <= step(lf_1, col_seq(rxd(63 downto 32), rxc(7 downto 4)));
    rx_fault <= rx_fault_q;

    process (rx_clk, rx_rst_n)
    begin
        if rx_rst_n = '0' then
            lf_s       <= (others => '0');
            rx_fault_q <= F_NONE;
            rx_local   <= '0';
        elsif rising_edge(rx_clk) then
            if rx_valid = '1' then
                lf_s       <= lf_2;
                rx_fault_q <= lf_2(15 downto 14);
                if lf_2(15 downto 14) = F_LOCAL then
                    rx_local <= '1';
                else
                    rx_local <= '0';
                end if;
            end if;
        end if;
    end process;

    -- =========================================================================
    -- TX
    -- =========================================================================
    process (tx_clk, tx_rst_n)
    begin
        if tx_rst_n = '0' then
            any_s <= "00";
            loc_s <= "00";
        elsif rising_edge(tx_clk) then
            any_s <= any_s(0) & rx_fault_q(0);
            loc_s <= loc_s(0) & rx_local;
        end if;
    end process;

    tx_fault  <= any_s(1) or loc_s(1);
    send_rf   <= any_s(1) and loc_s(1);
    idle_word <= '1' when (mac_txc = x"FF") and (mac_txd = IDLE_D) else '0';

    process (tx_clk, tx_rst_n)
    begin
        if tx_rst_n = '0' then
            txd <= IDLE_D;
            txc <= x"FF";
        elsif rising_edge(tx_clk) then
            if tx_ce = '1' then
                if send_rf = '1' and idle_word = '1' then
                    txd <= RF_D;
                    txc <= x"11";
                else
                    txd <= mac_txd;
                    txc <= mac_txc;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
