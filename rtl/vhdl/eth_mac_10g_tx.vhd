-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- eth_mac_10g_tx.vhd - 10 Gb/s Ethernet transmit MAC, 64-bit AXIS to 64-bit
-- XGMII (IEEE 802.3 clauses 4 and 46), for the 10GBASE-R PCS (pcs10gbr).
--
-- Everything advances on ce (the PCS's xgmii_tx_ready): a word is produced on
-- every ce, and the cycles without ce are not idle time on the line.
--
-- Input (AXIS, clk domain):
--   one frame from the destination address to the end of the payload, no
--   FCS; bytes in lanes 0..7, lane 0 first; tkeep is all ones except on the
--   tlast beat, where it is contiguous from lane 0 (1 to 8 lanes).
--   tuser on any beat sends the frame with a wrong FCS (the CRC not
--   complemented), so the receiver drops it. Error characters are not used
--   for this: a terminate word with error characters before the terminate
--   cannot be encoded by the PCS, which would then lose the terminate.
--   The PCS takes a word on every ce, so once a frame has started its beats
--   must keep coming: feed it from a store-and-forward buffer. If a beat is
--   missing (underrun) the MAC sends a word of error characters in its place
--   and the frame continues, corrupted; stat_underrun pulses.
--
-- Output:
--   start character in lane 0 or lane 4, six preamble bytes and the SFD, the
--   frame padded with zeros to 60 bytes, the FCS, the terminate character,
--   then idles. The inter-frame gap follows the deficit idle count rule of
--   clause 46.3.1.4: a frame starts at the first 4-byte column boundary
--   where the gap (terminate and idle bytes) is at least 9 + the deficit,
--   and the deficit becomes max(0, deficit + 12 - gap). Back-to-back frames
--   get gaps of 9 to 15 bytes averaging 12, which is line rate for every
--   length.
--
-- Pipeline: AXIS -> B (one beat, padding, CRC including the beat) -> C (the
-- chunk for the line: preamble, data, data with FCS, FCS tail) -> scheduler
-- (lane 0 / lane 4 placement, terminate, gap) -> registered XGMII.
-- VHDL port of rtl/eth_mac_10g_tx.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity eth_mac_10g_tx is
    port (
        clk           : in  std_logic;
        rst_n         : in  std_logic;
        ce            : in  std_logic;

        s_axis_tdata  : in  std_logic_vector(63 downto 0);
        s_axis_tkeep  : in  std_logic_vector(7 downto 0);
        s_axis_tvalid : in  std_logic;
        s_axis_tlast  : in  std_logic;
        s_axis_tuser  : in  std_logic;
        s_axis_tready : out std_logic;

        xgmii_txd     : out std_logic_vector(63 downto 0);
        xgmii_txc     : out std_logic_vector(7 downto 0);

        stat_tx_frame : out std_logic;     -- a frame ended (terminate sent)
        stat_underrun : out std_logic      -- a beat was missing mid-frame
    );
end entity eth_mac_10g_tx;

architecture rtl of eth_mac_10g_tx is

    constant C_IDLE  : std_logic_vector(7 downto 0) := x"07";
    constant C_START : std_logic_vector(7 downto 0) := x"FB";
    constant C_TERM  : std_logic_vector(7 downto 0) := x"FD";
    constant C_ERR   : std_logic_vector(7 downto 0) := x"FE";
    constant IDLE_D  : std_logic_vector(63 downto 0) := x"0707070707070707";
    constant ERR_D   : std_logic_vector(63 downto 0) := x"FEFEFEFEFEFEFEFE";
    constant PRE_D   : std_logic_vector(63 downto 0) := x"D5555555555555FB";  -- S, 6 x 55, SFD
    constant MIN_PAY : unsigned(15 downto 0) := to_unsigned(60, 16);        -- bytes before the FCS

    constant S_IDLE : unsigned(1 downto 0) := "00";
    constant S_DATA : unsigned(1 downto 0) := "01";
    constant S_TAIL : unsigned(1 downto 0) := "10";

    -- data(k) / ctl(k) below lane t, terminate at lane t, idles above
    function term_word(d : std_logic_vector(63 downto 0);     -- returns {ctl, data}
                       c : std_logic_vector(7 downto 0);
                       t : unsigned(3 downto 0)) return std_logic_vector is
        variable od : std_logic_vector(63 downto 0);
        variable oc : std_logic_vector(7 downto 0);
    begin
        for j in 0 to 7 loop
            if j < t then
                od(8*j+7 downto 8*j) := d(8*j+7 downto 8*j); oc(j) := c(j);
            elsif j = t then
                od(8*j+7 downto 8*j) := C_TERM; oc(j) := '1';
            else
                od(8*j+7 downto 8*j) := C_IDLE; oc(j) := '1';
            end if;
        end loop;
        return oc & od;
    end function;

    -- max(0, dic + 12 - g), g >= 9 + dic
    function dic_next(d : unsigned(1 downto 0); g : unsigned(6 downto 0)) return unsigned is
        variable v : unsigned(7 downto 0);
    begin
        v := to_unsigned(12, 8) + resize(d, 8);
        if v > resize(g, 8) then
            return v(1 downto 0) - g(1 downto 0);
        else
            return to_unsigned(0, 2);
        end if;
    end function;

    -- Stage B
    signal b_valid, b_last, b_first : std_logic;
    signal b_err      : std_logic;      -- tuser seen on this frame up to this beat
    signal b_data     : std_logic_vector(63 downto 0);
    signal b_n        : unsigned(3 downto 0);
    signal b_crc      : std_logic_vector(31 downto 0);
    signal pay_cnt    : unsigned(15 downto 0);  -- bytes of the current frame loaded into B so far
    signal pad_mode   : std_logic;      -- generating zero beats up to 60 bytes

    signal b_take     : std_logic;      -- C takes B this ce (defined in stage C)
    signal b_free     : std_logic;

    signal in_n       : unsigned(3 downto 0);
    signal in_mask    : std_logic_vector(63 downto 0);

    signal nb_load, nb_last, nb_err, nb_pad : std_logic;
    signal nb_data    : std_logic_vector(63 downto 0);
    signal nb_n       : unsigned(3 downto 0);
    signal room       : unsigned(15 downto 0);  -- pad bytes still owed (if > 0)
    signal nb_first   : std_logic;
    signal crc_prev   : std_logic_vector(31 downto 0);
    signal nb_crc     : std_logic_vector(31 downto 0);

    -- Stage C
    signal c_valid, c_last, c_pre : std_logic;
    signal c_data     : std_logic_vector(63 downto 0);
    signal c_ctl      : std_logic_vector(7 downto 0);
    signal c_n        : unsigned(3 downto 0);
    signal ft_valid   : std_logic;      -- FCS tail chunk pending
    signal ft_data    : std_logic_vector(31 downto 0);
    signal ft_n       : unsigned(3 downto 0);
    signal b_pre_done : std_logic;      -- preamble already sent for the beat in B

    signal c_take     : std_logic;      -- the scheduler takes C this ce
    signal c_free     : std_logic;
    signal fcs        : std_logic_vector(31 downto 0);
    signal with_fcs   : std_logic_vector(95 downto 0);

    -- Scheduler
    signal st         : unsigned(1 downto 0);
    signal off4       : std_logic;      -- current frame started in lane 4
    signal hold       : std_logic_vector(31 downto 0);  -- upper half of the previous chunk (off4)
    signal hold_c     : std_logic_vector(3 downto 0);
    signal tail_n     : unsigned(2 downto 0);   -- bytes of hold left before the terminate
    signal gap        : unsigned(5 downto 0);   -- gap bytes so far (saturating)
    signal dic        : unsigned(1 downto 0);   -- deficit idle count, 0..3

    signal avail      : std_logic;
    signal need       : unsigned(6 downto 0);
    signal g0         : unsigned(6 downto 0);
    signal g4         : unsigned(6 downto 0);
    signal start0     : std_logic;
    signal start4     : std_logic;
    signal st_data    : std_logic;

    signal tw_off0    : std_logic_vector(71 downto 0);
    signal tw_off4    : std_logic_vector(71 downto 0);
    signal tw_tail    : std_logic_vector(71 downto 0);

begin

    -- =========================================================================
    -- Stage B: one input beat, normalized (zero-filled, padded to 60 bytes),
    -- with crc_b = CRC up to and including it
    -- =========================================================================
    b_free        <= (not b_valid) or b_take;
    s_axis_tready <= ce and b_free and not pad_mode;

    -- incoming beat: byte count and zero-filled data
    process (s_axis_tlast, s_axis_tkeep)
        variable n : unsigned(3 downto 0);
    begin
        n := to_unsigned(8, 4);
        if s_axis_tlast = '1' then
            n := to_unsigned(0, 4);
            for k in 0 to 7 loop
                if s_axis_tkeep(k) = '1' then
                    n := to_unsigned(k + 1, 4);
                end if;
            end loop;
        end if;
        in_n <= n;
        for k in 0 to 7 loop
            if k < n then
                in_mask(8*k+7 downto 8*k) <= x"FF";
            else
                in_mask(8*k+7 downto 8*k) <= x"00";
            end if;
        end loop;
    end process;

    -- what B loads when it is free
    room <= MIN_PAY - pay_cnt;

    process (pad_mode, pay_cnt, room, s_axis_tvalid, s_axis_tuser, s_axis_tdata,
             in_mask, in_n, s_axis_tlast)
    begin
        nb_load <= '0'; nb_last <= '0'; nb_err <= '0'; nb_pad <= pad_mode;
        nb_data <= (others => '0'); nb_n <= to_unsigned(8, 4);
        if pad_mode = '1' then
            nb_load <= '1';
            if pay_cnt + 8 >= MIN_PAY then
                nb_n    <= room(3 downto 0);
                nb_last <= '1';
                nb_pad  <= '0';
            end if;
        elsif s_axis_tvalid = '1' then
            nb_load <= '1';
            nb_err  <= s_axis_tuser;
            nb_data <= s_axis_tdata and in_mask;
            nb_n    <= in_n;
            if s_axis_tlast = '1' then
                if pay_cnt + resize(in_n, 16) >= MIN_PAY then
                    nb_last <= '1';
                elsif pay_cnt + 8 >= MIN_PAY then
                    nb_n    <= room(3 downto 0);     -- this beat reaches 60 bytes
                    nb_last <= '1';
                else
                    nb_n    <= to_unsigned(8, 4);    -- pad the rest of the beat
                    nb_pad  <= '1';
                end if;
            end if;
        end if;
    end process;

    nb_first <= '1' when pay_cnt = 0 else '0';
    crc_prev <= x"FFFFFFFF" when nb_first = '1' else b_crc;

    u_crc : entity work.crc32_d64
        port map (
            crc_in  => crc_prev,
            data    => nb_data,
            nbytes  => std_logic_vector(nb_n),
            crc_out => nb_crc
        );

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            b_valid  <= '0';
            b_last   <= '0';
            b_first  <= '0';
            b_err    <= '0';
            b_data   <= (others => '0');
            b_n      <= (others => '0');
            b_crc    <= x"FFFFFFFF";
            pay_cnt  <= (others => '0');
            pad_mode <= '0';
        elsif rising_edge(clk) then
            if ce = '1' and b_free = '1' then
                b_valid <= nb_load;
                if nb_load = '1' then
                    b_last   <= nb_last;
                    b_first  <= nb_first;
                    b_err    <= nb_err or (b_err and not nb_first);
                    b_data   <= nb_data;
                    b_n      <= nb_n;
                    b_crc    <= nb_crc;
                    pad_mode <= nb_pad;
                    if nb_last = '1' then
                        pay_cnt <= (others => '0');
                    elsif pay_cnt = x"FFFF" then
                        pay_cnt <= pay_cnt;
                    else
                        pay_cnt <= pay_cnt + resize(nb_n, 16);
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- =========================================================================
    -- Stage C: the chunk the scheduler sends next
    -- =========================================================================
    c_free <= (not c_valid) or c_take;

    -- B with the FCS appended after its last byte: {fcs, data} >> 0, fcs at
    -- byte b_n; bytes 8..11 spill into the FCS tail
    -- a frame with tuser on any beat gets the uncomplemented CRC: a wrong FCS
    fcs      <= b_crc when b_err = '1' else not b_crc;
    with_fcs <= std_logic_vector(unsigned(x"00000000" & b_data) or
                                 shift_left(resize(unsigned(fcs), 96), to_integer(b_n) * 8));

    b_take <= ce and c_free and (not ft_valid) and b_valid and not (b_first and not b_pre_done);

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            c_valid    <= '0';
            c_last     <= '0';
            c_pre      <= '0';
            c_data     <= IDLE_D;
            c_ctl      <= x"00";
            c_n        <= (others => '0');
            ft_valid   <= '0';
            ft_data    <= (others => '0');
            ft_n       <= (others => '0');
            b_pre_done <= '0';
        elsif rising_edge(clk) then
            if ce = '1' and c_free = '1' then
                c_pre <= '0';
                if ft_valid = '1' then
                    c_valid  <= '1';
                    c_data   <= x"00000000" & ft_data;
                    c_ctl    <= x"00";
                    c_n      <= ft_n;
                    c_last   <= '1';
                    ft_valid <= '0';
                elsif b_valid = '1' and b_first = '1' and b_pre_done = '0' then
                    c_valid    <= '1';
                    c_data     <= PRE_D;
                    c_ctl      <= x"01";
                    c_n        <= to_unsigned(8, 4);
                    c_last     <= '0';
                    c_pre      <= '1';
                    b_pre_done <= '1';
                elsif b_valid = '1' then
                    b_pre_done <= '0';
                    c_valid    <= '1';
                    c_ctl      <= x"00";
                    if b_last = '0' then
                        c_data <= b_data;
                        c_n    <= to_unsigned(8, 4);
                        c_last <= '0';
                    elsif b_n <= 4 then
                        c_data <= with_fcs(63 downto 0);
                        c_n    <= b_n + 4;
                        c_last <= '1';
                    else
                        c_data   <= with_fcs(63 downto 0);
                        c_n      <= to_unsigned(8, 4);
                        c_last   <= '0';
                        ft_valid <= '1';
                        ft_data  <= with_fcs(95 downto 64);
                        ft_n     <= b_n - 4;
                    end if;
                else
                    c_valid <= '0';
                end if;
            end if;
        end if;
    end process;

    -- =========================================================================
    -- Scheduler: lane placement, terminate, gap with deficit idle count
    -- =========================================================================
    -- a frame ready to start: the preamble chunk is in C
    avail  <= c_valid and c_pre;
    need   <= to_unsigned(9, 7) + resize(dic, 7);
    g0     <= resize(gap, 7);
    g4     <= resize(gap, 7) + 4;
    start0 <= '1' when st = S_IDLE and avail = '1' and g0 >= need else '0';
    start4 <= '1' when st = S_IDLE and avail = '1' and start0 = '0' and g4 >= need else '0';

    st_data <= '1' when st = S_DATA else '0';
    c_take  <= ce and (start0 or start4 or (st_data and c_valid));

    tw_off0 <= term_word(c_data, c_ctl, c_n);
    tw_off4 <= term_word(c_data(31 downto 0) & hold, c_ctl(3 downto 0) & hold_c, c_n + 4);
    tw_tail <= term_word(x"00000000" & hold, "0000" & hold_c, resize(tail_n, 4));

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            st            <= S_IDLE;
            off4          <= '0';
            hold          <= (others => '0');
            hold_c        <= (others => '0');
            tail_n        <= (others => '0');
            gap           <= to_unsigned(63, 6);
            dic           <= (others => '0');
            xgmii_txd     <= IDLE_D;
            xgmii_txc     <= x"FF";
            stat_tx_frame <= '0';
            stat_underrun <= '0';
        elsif rising_edge(clk) then
            stat_tx_frame <= '0';
            stat_underrun <= '0';
            if ce = '1' then
                if st = S_IDLE then
                    if start0 = '1' then
                        xgmii_txd <= c_data;
                        xgmii_txc <= c_ctl;
                        off4      <= '0';
                        dic       <= dic_next(dic, g0);
                        st        <= S_DATA;
                    elsif start4 = '1' then
                        xgmii_txd <= c_data(31 downto 0) & IDLE_D(31 downto 0);
                        xgmii_txc <= c_ctl(3 downto 0) & "1111";
                        hold      <= c_data(63 downto 32);
                        hold_c    <= c_ctl(7 downto 4);
                        off4      <= '1';
                        dic       <= dic_next(dic, g4);
                        st        <= S_DATA;
                    else
                        xgmii_txd <= IDLE_D;
                        xgmii_txc <= x"FF";
                        if gap > 55 then
                            gap <= to_unsigned(63, 6);
                        else
                            gap <= gap + 8;
                        end if;
                    end if;

                elsif st = S_DATA then
                    if c_valid = '0' then
                        -- underrun: error characters, the frame goes on
                        xgmii_txd     <= ERR_D;
                        xgmii_txc     <= x"FF";
                        stat_underrun <= '1';
                    elsif off4 = '0' then
                        if c_last = '0' then
                            xgmii_txd <= c_data;
                            xgmii_txc <= c_ctl;
                        elsif c_n = 8 then
                            xgmii_txd <= c_data;
                            xgmii_txc <= c_ctl;
                            tail_n    <= (others => '0');
                            st        <= S_TAIL;
                        else
                            xgmii_txd     <= tw_off0(63 downto 0);
                            xgmii_txc     <= tw_off0(71 downto 64);
                            gap           <= to_unsigned(8, 6) - resize(c_n, 6);
                            stat_tx_frame <= '1';
                            st            <= S_IDLE;
                        end if;
                    else
                        if c_last = '0' or c_n >= 4 then
                            xgmii_txd <= c_data(31 downto 0) & hold;
                            xgmii_txc <= c_ctl(3 downto 0) & hold_c;
                            hold      <= c_data(63 downto 32);
                            hold_c    <= c_ctl(7 downto 4);
                            if c_last = '1' then
                                tail_n <= c_n(2 downto 0) - 4;   -- 0..4 (n = 8 -> 4)
                                st     <= S_TAIL;
                            end if;
                        else
                            xgmii_txd     <= tw_off4(63 downto 0);
                            xgmii_txc     <= tw_off4(71 downto 64);
                            gap           <= to_unsigned(4, 6) - resize(c_n, 6);
                            stat_tx_frame <= '1';
                            st            <= S_IDLE;
                        end if;
                    end if;

                else    -- S_TAIL
                    xgmii_txd     <= tw_tail(63 downto 0);
                    xgmii_txc     <= tw_tail(71 downto 64);
                    gap           <= to_unsigned(8, 6) - resize(tail_n, 6);
                    stat_tx_frame <= '1';
                    st            <= S_IDLE;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
