-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- eth_mac_10g_rx.vhd - 10 Gb/s Ethernet receive MAC, 64-bit XGMII to 64-bit
-- AXIS (IEEE 802.3 clauses 4 and 46), for the 10GBASE-R PCS (pcs10gbr).
--
-- Input: one XGMII word per xgmii_rx_valid (the PCS's decoder output).
-- A frame starts with the start character in lane 0 or lane 4 and ends at
-- the terminate character. Frames that start in lane 4 are realigned so the
-- destination address lands in lane 0 of the first output beat.
--
-- Output (AXIS, no backpressure: put a FIFO behind it):
--   the frame from the destination address to the end of the payload, the
--   preamble, SFD and FCS removed; bytes in lanes 0..7, lane 0 first; tkeep
--   all ones except on the tlast beat (contiguous from lane 0). A frame with
--   any error is delivered whole with tuser set on its tlast beat, and the
--   consumer must drop it:
--     bad FCS; fewer than 64 bytes (FCS included); more than the size limit;
--     an error character inside the frame (the PCS sends them for a bad
--     block); a frame cut short by any other control character (idle,
--     ordered set, start) instead of a terminate; a start not preceded by
--     four idles or a sequence ordered set; an SFD that is not D5.
--   A frame with no payload byte (4 bytes or fewer after the SFD) produces
--   no output, only stat_done. A frame that runs past 16376 bytes without a
--   terminate is cut there, with tuser, and the rest is ignored.
--
-- Size limit (bytes after the SFD, FCS included, as eth_mac_rx): 1518, or
-- 1522 with an 802.1Q / 802.1ad tag; jumbo_en raises it to MAX_FRAME_JUMBO.
--
-- Two stages: the normalizer turns XGMII words into frame words (start,
-- data, end with byte count), shifting lane-4 frames by four bytes; the frame
-- stage runs the CRC, holds one word back to strip the FCS and sends the
-- last beat and the stats one cycle after the end word.
-- VHDL port of rtl/eth_mac_10g_rx.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity eth_mac_10g_rx is
    generic (
        MAX_FRAME_STD   : integer := 1518;
        MAX_FRAME_JUMBO : integer := 9018
    );
    port (
        clk                : in  std_logic;
        rst_n              : in  std_logic;

        xgmii_rxd          : in  std_logic_vector(63 downto 0);
        xgmii_rxc          : in  std_logic_vector(7 downto 0);
        xgmii_rx_valid     : in  std_logic;

        jumbo_en           : in  std_logic;

        m_axis_tdata       : out std_logic_vector(63 downto 0);
        m_axis_tkeep       : out std_logic_vector(7 downto 0);
        m_axis_tvalid      : out std_logic;
        m_axis_tlast       : out std_logic;
        m_axis_tuser       : out std_logic;

        -- Per-frame pulses, one cycle, one cycle after the frame's last beat
        stat_done          : out std_logic;
        stat_len           : out std_logic_vector(13 downto 0);  -- bytes after the SFD, FCS included
        stat_err_fcs       : out std_logic;
        stat_err_ctl       : out std_logic;     -- control character or bad SFD
        stat_err_oversize  : out std_logic;
        stat_err_undersize : out std_logic;
        stat_is_bcast      : out std_logic;
        stat_is_mcast      : out std_logic
    );
end entity eth_mac_10g_rx;

architecture rtl of eth_mac_10g_rx is

    constant C_START   : std_logic_vector(7 downto 0) := x"FB";
    constant C_TERM    : std_logic_vector(7 downto 0) := x"FD";
    constant C_ERR     : std_logic_vector(7 downto 0) := x"FE";
    constant C_IDLE    : std_logic_vector(7 downto 0) := x"07";
    constant C_SEQ     : std_logic_vector(7 downto 0) := x"9C";
    constant SFD       : std_logic_vector(7 downto 0) := x"D5";
    constant RESIDUE   : std_logic_vector(31 downto 0) := x"DEBB20E3";  -- CRC register over frame + FCS
    constant CAP_WORDS : unsigned(10 downto 0) := to_unsigned(2047, 11); -- 16376 bytes
    constant ALL_ONES48 : std_logic_vector(47 downto 0) := x"FFFFFFFFFFFF";

    constant K_START : std_logic_vector(1 downto 0) := "00";
    constant K_DATA  : std_logic_vector(1 downto 0) := "01";
    constant K_END   : std_logic_vector(1 downto 0) := "10";

    constant N_IDLE    : std_logic_vector(1 downto 0) := "00";
    constant N_PRE4    : std_logic_vector(1 downto 0) := "01";
    constant N_FRAME   : std_logic_vector(1 downto 0) := "10";
    constant N_DISCARD : std_logic_vector(1 downto 0) := "11";

    constant STD_LIM   : unsigned(13 downto 0) := to_unsigned(MAX_FRAME_STD mod 16384, 14);
    constant JUMBO_LIM : unsigned(13 downto 0) := to_unsigned(MAX_FRAME_JUMBO mod 16384, 14);

    -- A start must follow a column of four idles or a sequence ordered set
    -- (clause 46.3.3.2): lanes 4..7 of the previous word for a lane-0 start,
    -- lanes 0..3 of the same word for a lane-4 start. A frame whose start
    -- does not is delivered with tuser.
    function col_idle(d : std_logic_vector(31 downto 0);
                      c : std_logic_vector(3 downto 0)) return std_logic is
    begin
        if (c = "1111" and d = (C_IDLE & C_IDLE & C_IDLE & C_IDLE)) or
           (c = "0001" and d(7 downto 0) = C_SEQ) then
            return '1';
        else
            return '0';
        end if;
    end function;

    function keep_n(n : unsigned(3 downto 0)) return std_logic_vector is
        variable k : std_logic_vector(7 downto 0);
    begin
        for j in 0 to 7 loop
            if j < n then
                k(j) := '1';
            else
                k(j) := '0';
            end if;
        end loop;
        return k;
    end function;

    function or_red(v : std_logic_vector) return std_logic is
        variable r : std_logic;
    begin
        r := '0';
        for i in v'range loop
            r := r or v(i);
        end loop;
        return r;
    end function;

    -- Normalizer
    signal n_st     : std_logic_vector(1 downto 0);
    signal off4     : std_logic;
    signal hold     : std_logic_vector(31 downto 0);
    signal holdc    : std_logic_vector(3 downto 0);
    signal wcnt     : unsigned(10 downto 0);
    signal def_v    : std_logic;    -- an end word is owed (lane-4 frame whose
    signal def_d    : std_logic_vector(31 downto 0);  -- terminate was in lanes 4..7)
    signal def_n    : unsigned(2 downto 0);
    signal def_err  : std_logic;
    signal def_skip : std_logic;    -- the next valid word follows that end word

    signal it_v     : std_logic;
    signal it_k     : std_logic_vector(1 downto 0);
    signal it_d     : std_logic_vector(63 downto 0);
    signal it_n     : unsigned(3 downto 0);
    signal it_err   : std_logic;

    signal t_any    : std_logic;
    signal t_bad    : std_logic;
    signal t_lane   : unsigned(2 downto 0);
    signal below    : std_logic_vector(7 downto 0);   -- mask of the lanes below the end

    signal prev_hi_idle : std_logic;    -- lanes 4..7 of the previous word
    signal lo_idle  : std_logic;
    signal pre4_err : std_logic;
    signal start0   : std_logic;
    signal start4   : std_logic;
    signal w4       : std_logic_vector(63 downto 0);  -- lane-4 frame, shifted
    signal w4c      : std_logic_vector(7 downto 0);
    signal ctl_below : std_logic_vector(7 downto 0);

    -- Frame stage
    signal f_in     : std_logic;
    signal crc      : std_logic_vector(31 downto 0);
    signal cnt      : unsigned(13 downto 0);   -- bytes of the frame's data words so far
    signal held_v   : std_logic;
    signal held     : std_logic_vector(63 downto 0);
    signal err_acc  : std_logic;
    signal vlan, bcast, mcast : std_logic;

    signal fin_v    : std_logic;        -- a frame ended last cycle
    signal fin_out  : std_logic;        -- ... and its last beat is owed
    signal fin_d    : std_logic_vector(63 downto 0);
    signal fin_keep : std_logic_vector(7 downto 0);
    signal fin_bad  : std_logic;
    signal fin_len  : unsigned(13 downto 0);
    signal fin_fcs, fin_ctl, fin_over, fin_under, fin_bc, fin_mc : std_logic;

    signal crc_nb   : std_logic_vector(3 downto 0);
    signal crc_next : std_logic_vector(31 downto 0);

    signal e_len    : unsigned(14 downto 0);
    signal e_len_s  : unsigned(13 downto 0);
    signal e_std    : unsigned(13 downto 0);
    signal e_fcs    : std_logic;
    signal e_ctl    : std_logic;
    signal e_under  : std_logic;
    signal e_over   : std_logic;
    signal e_dst    : std_logic_vector(47 downto 0);
    signal tpid     : std_logic;

begin

    -- =========================================================================
    -- Normalizer
    -- =========================================================================
    -- End of a frame: the lowest lane holding a control character other
    -- than an error character. A terminate ends the frame normally; anything
    -- else (idle, ordered set, start) ends it abnormally (t_bad), and the
    -- frame is delivered with tuser. Error characters below it (the control
    -- lanes under the mask) only mark the frame bad.
    process (xgmii_rxc, xgmii_rxd)
        variable a : std_logic;
        variable b : std_logic;
        variable l : unsigned(2 downto 0);
    begin
        a := '0';
        b := '0';
        l := (others => '0');
        for k in 7 downto 0 loop
            if xgmii_rxc(k) = '1' and xgmii_rxd(8*k+7 downto 8*k) /= C_ERR then
                a := '1';
                if xgmii_rxd(8*k+7 downto 8*k) /= C_TERM then
                    b := '1';
                else
                    b := '0';
                end if;
                l := to_unsigned(k, 3);
            end if;
        end loop;
        t_any  <= a;
        t_bad  <= b;
        t_lane <= l;
        for k in 0 to 7 loop
            if a = '0' or k < l then
                below(k) <= '1';
            else
                below(k) <= '0';
            end if;
        end loop;
    end process;

    lo_idle <= col_idle(xgmii_rxd(31 downto 0), xgmii_rxc(3 downto 0));

    start0 <= '1' when xgmii_rxc(0) = '1' and xgmii_rxd(7 downto 0) = C_START else '0';
    start4 <= '1' when xgmii_rxc(4) = '1' and xgmii_rxd(39 downto 32) = C_START else '0';

    w4        <= xgmii_rxd(31 downto 0) & hold;
    w4c       <= xgmii_rxc(3 downto 0) & holdc;
    ctl_below <= xgmii_rxc and below;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            n_st     <= N_IDLE;
            off4     <= '0';
            hold     <= (others => '0');
            holdc    <= (others => '0');
            wcnt     <= (others => '0');
            def_v    <= '0';
            def_d    <= (others => '0');
            def_n    <= (others => '0');
            def_err  <= '0';
            def_skip <= '0';
            it_v     <= '0';
            it_k     <= K_DATA;
            it_d     <= (others => '0');
            it_n     <= (others => '0');
            it_err   <= '0';
            prev_hi_idle <= '0';
            pre4_err     <= '0';
        elsif rising_edge(clk) then
            it_v <= '0';
            if xgmii_rx_valid = '1' then
                prev_hi_idle <= col_idle(xgmii_rxd(63 downto 32), xgmii_rxc(7 downto 4));
            end if;
            if def_v = '1' then
                it_v   <= '1';
                it_k   <= K_END;
                it_d   <= x"00000000" & def_d;
                it_n   <= resize(def_n, 4);
                it_err <= def_err;
                def_v  <= '0';
            end if;
            if xgmii_rx_valid = '1' then
                def_skip <= '0';
                if n_st = N_IDLE or n_st = N_DISCARD then
                    -- a lane-0 start in the word right after an owed end
                    -- word would be a gap of 4 bytes or less: not a
                    -- frame, always ignored (def_skip, not def_v, so a
                    -- PCS empty cycle in between changes nothing).
                    -- N_DISCARD (after a runaway frame was cut) also
                    -- waits here, for a terminate, idles or a start.
                    if start0 = '1' and def_skip = '0' then
                        it_v   <= '1';
                        it_k   <= K_START;
                        it_d   <= xgmii_rxd;
                        it_n   <= to_unsigned(8, 4);
                        it_err <= or_red(xgmii_rxc(7 downto 1)) or not prev_hi_idle;
                        off4   <= '0';
                        wcnt   <= (others => '0');
                        n_st   <= N_FRAME;
                    elsif start4 = '1' then
                        hold     <= xgmii_rxd(63 downto 32);
                        holdc    <= xgmii_rxc(7 downto 4);
                        pre4_err <= not lo_idle;
                        n_st     <= N_PRE4;
                    elsif t_any = '1' or xgmii_rxc = x"FF" then
                        n_st <= N_IDLE;
                    end if;

                elsif n_st = N_PRE4 then
                    it_v   <= '1';
                    it_k   <= K_START;
                    it_d   <= w4;
                    it_n   <= to_unsigned(8, 4);
                    it_err <= or_red(w4c(7 downto 1)) or pre4_err;
                    hold   <= xgmii_rxd(63 downto 32);
                    holdc  <= xgmii_rxc(7 downto 4);
                    off4   <= '1';
                    wcnt   <= (others => '0');
                    n_st   <= N_FRAME;
                    if t_any = '1' then
                        -- a frame of 0 to 3 bytes ends in this word (or
                        -- the preamble itself is cut short: an error)
                        def_v    <= '1';
                        def_skip <= '1';
                        def_d    <= xgmii_rxd(63 downto 32);
                        if t_lane(2) = '1' then
                            def_n <= '0' & t_lane(1 downto 0);
                        else
                            def_n <= (others => '0');
                        end if;
                        def_err  <= (not t_lane(2)) or t_bad or or_red(ctl_below(7 downto 4));
                        n_st     <= N_IDLE;
                    end if;

                elsif n_st = N_FRAME then
                    it_v  <= '1';
                    hold  <= xgmii_rxd(63 downto 32);
                    holdc <= xgmii_rxc(7 downto 4);
                    if t_any = '0' and wcnt = CAP_WORDS then
                        it_k   <= K_END;          -- runaway: cut it here
                        it_d   <= (others => '0');
                        it_n   <= (others => '0');
                        it_err <= '1';
                        n_st   <= N_DISCARD;
                    elsif off4 = '0' then
                        it_d   <= xgmii_rxd;
                        it_err <= or_red(ctl_below) or t_bad;
                        if t_any = '1' then
                            it_k <= K_END;
                            it_n <= resize(t_lane, 4);
                            n_st <= N_IDLE;
                        else
                            it_k <= K_DATA;
                            it_n <= to_unsigned(8, 4);
                            wcnt <= wcnt + 1;
                        end if;
                    else
                        it_d <= w4;
                        if t_any = '1' and t_lane(2) = '0' then
                            it_k   <= K_END;
                            it_n   <= unsigned("01" & std_logic_vector(t_lane(1 downto 0)));
                            it_err <= or_red(holdc) or or_red(ctl_below(3 downto 0)) or t_bad;
                            n_st   <= N_IDLE;
                        else
                            it_k   <= K_DATA;
                            it_n   <= to_unsigned(8, 4);
                            it_err <= or_red(holdc) or or_red(xgmii_rxc(3 downto 0));
                            wcnt   <= wcnt + 1;
                            if t_any = '1' then       -- terminate in lanes 4..7
                                def_v    <= '1';
                                def_skip <= '1';
                                def_d    <= xgmii_rxd(63 downto 32);
                                def_n    <= '0' & t_lane(1 downto 0);
                                def_err  <= or_red(ctl_below(7 downto 4)) or t_bad;
                                n_st     <= N_IDLE;
                            end if;
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- =========================================================================
    -- Frame stage
    -- =========================================================================
    crc_nb <= std_logic_vector(it_n) when it_k = K_END else "1000";

    u_crc : entity work.crc32_d64
        port map (
            crc_in  => crc,
            data    => it_d,
            nbytes  => crc_nb,
            crc_out => crc_next
        );

    -- end-word checks
    e_len   <= resize(cnt, 15) + resize(it_n, 15);
    e_len_s <= to_unsigned(16383, 14) when e_len(14) = '1' else e_len(13 downto 0);
    -- as eth_mac_rx: oversize means over the standard limit (+4 tagged) and,
    -- with jumbo_en, also over MAX_FRAME_JUMBO - jumbo_en only ever raises it
    e_std   <= STD_LIM + 4 when vlan = '1' else STD_LIM;
    e_fcs   <= '1' when crc_next /= RESIDUE else '0';
    e_ctl   <= err_acc or it_err;
    e_under <= '1' when e_len_s < 64 else '0';
    e_over  <= '1' when (e_len_s > e_std) and
                        (jumbo_en = '0' or e_len_s > JUMBO_LIM) else '0';

    -- the length saturates at 16383, so a limit of 16383 or more could never
    -- be exceeded. (Verilog instantiates a module that does not exist, named
    -- after the error; VHDL asserts.)
    assert not ((MAX_FRAME_JUMBO > 16382) or (MAX_FRAME_STD + 4 > 16382))
        report "EMACZERO_CONFIG_ERROR_eth_mac_10g_rx_frame_limit_must_be_at_most_16382"
        severity failure;

    -- destination address for a frame with no data word before its end word
    e_dst <= it_d(47 downto 0) when cnt = 0 else (others => '0');

    tpid <= '1' when (it_d(39 downto 32) = x"81" and it_d(47 downto 40) = x"00") or
                     (it_d(39 downto 32) = x"88" and it_d(47 downto 40) = x"A8") else '0';

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            f_in      <= '0';
            crc       <= x"FFFFFFFF";
            cnt       <= (others => '0');
            held_v    <= '0';
            held      <= (others => '0');
            err_acc   <= '0';
            vlan      <= '0';
            bcast     <= '0';
            mcast     <= '0';
            fin_v     <= '0';
            fin_out   <= '0';
            fin_d     <= (others => '0');
            fin_keep  <= (others => '0');
            fin_bad   <= '0';
            fin_len   <= (others => '0');
            fin_fcs   <= '0';
            fin_ctl   <= '0';
            fin_over  <= '0';
            fin_under <= '0';
            fin_bc    <= '0';
            fin_mc    <= '0';
            m_axis_tdata  <= (others => '0');
            m_axis_tkeep  <= (others => '0');
            m_axis_tvalid <= '0';
            m_axis_tlast  <= '0';
            m_axis_tuser  <= '0';
            stat_done          <= '0';
            stat_len           <= (others => '0');
            stat_err_fcs       <= '0';
            stat_err_ctl       <= '0';
            stat_err_oversize  <= '0';
            stat_err_undersize <= '0';
            stat_is_bcast      <= '0';
            stat_is_mcast      <= '0';
        elsif rising_edge(clk) then
            m_axis_tvalid <= '0';
            m_axis_tlast  <= '0';
            m_axis_tuser  <= '0';
            stat_done     <= '0';
            fin_v         <= '0';
            fin_out       <= '0';

            -- the previous end word's last beat and stats
            if fin_v = '1' then
                if fin_out = '1' then
                    m_axis_tdata  <= fin_d;
                    m_axis_tkeep  <= fin_keep;
                    m_axis_tvalid <= '1';
                    m_axis_tlast  <= '1';
                    m_axis_tuser  <= fin_bad;
                end if;
                stat_done          <= '1';
                stat_len           <= std_logic_vector(fin_len);
                stat_err_fcs       <= fin_fcs;
                stat_err_ctl       <= fin_ctl;
                stat_err_oversize  <= fin_over;
                stat_err_undersize <= fin_under;
                stat_is_bcast      <= fin_bc;
                stat_is_mcast      <= fin_mc;
            end if;

            if it_v = '1' then
                if it_k = K_START then
                    f_in    <= '1';
                    crc     <= x"FFFFFFFF";
                    cnt     <= (others => '0');
                    held_v  <= '0';
                    if it_err = '1' or it_d(63 downto 56) /= SFD then
                        err_acc <= '1';
                    else
                        err_acc <= '0';
                    end if;
                    vlan    <= '0';
                    bcast   <= '0';
                    mcast   <= '0';

                elsif it_k = K_DATA then
                    if f_in = '1' then
                        crc <= crc_next;
                        if cnt > 16#3FF7# then
                            cnt <= to_unsigned(16383, 14);
                        else
                            cnt <= cnt + 8;
                        end if;
                        err_acc <= err_acc or it_err;
                        held    <= it_d;
                        held_v  <= '1';
                        if held_v = '1' then
                            m_axis_tdata  <= held;
                            m_axis_tkeep  <= x"FF";
                            m_axis_tvalid <= '1';
                        end if;
                        if cnt = 0 then
                            if it_d(47 downto 0) = ALL_ONES48 then
                                bcast <= '1';
                            else
                                bcast <= '0';
                            end if;
                            if it_d(0) = '1' and it_d(47 downto 0) /= ALL_ONES48 then
                                mcast <= '1';
                            else
                                mcast <= '0';
                            end if;
                        end if;
                        if cnt = 8 then
                            vlan <= tpid;
                        end if;
                    end if;

                else    -- K_END
                    if f_in = '1' then
                        f_in      <= '0';
                        held_v    <= '0';
                        fin_v     <= '1';
                        fin_bad   <= e_fcs or e_ctl or e_under or e_over;
                        fin_len   <= e_len_s;
                        fin_fcs   <= e_fcs;
                        fin_ctl   <= e_ctl;
                        fin_over  <= e_over;
                        fin_under <= e_under;
                        if cnt = 0 then
                            if e_dst = ALL_ONES48 and it_n >= 6 then
                                fin_bc <= '1';
                            else
                                fin_bc <= '0';
                            end if;
                            if e_dst(0) = '1' and e_dst /= ALL_ONES48 and it_n >= 6 then
                                fin_mc <= '1';
                            else
                                fin_mc <= '0';
                            end if;
                        else
                            fin_bc <= bcast;
                            fin_mc <= mcast;
                        end if;
                        if it_n >= 5 then
                            -- the held word goes now, the end word's payload
                            -- bytes are the last beat
                            if held_v = '1' then
                                m_axis_tdata  <= held;
                                m_axis_tkeep  <= x"FF";
                                m_axis_tvalid <= '1';
                            end if;
                            fin_out  <= '1';
                            fin_d    <= it_d;
                            fin_keep <= keep_n(it_n - 4);
                        else
                            -- the FCS starts in the held word (or the frame
                            -- has no payload at all)
                            fin_out  <= held_v;
                            fin_d    <= held;
                            fin_keep <= keep_n(it_n + 4);
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
