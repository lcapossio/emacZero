-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- eth_pause_10g.vhd - 802.3x PAUSE flow control for eth_mac_sys_10g (IEEE
-- 802.3 clause 31 and Annex 31B), on three clocks:
--
--   rx_clk (the RX MAC's): received PAUSE frames are recognized on the RX
--       MAC's output stream, ahead of the address filter and the RX FIFO: dst
--       01:80:C2:00:00:01, EtherType 0x8808, opcode 0x0001, and a good frame
--       (no tuser: good FCS, at least 64 bytes, no control or error
--       character). rx_pause_evt pulses for each; its pause_time and a toggle
--       go to tx_clk. The automatic PAUSE congestion state is kept here too,
--       from the RX FIFO level.
--   tx_clk (the TX MAC's, with tx_ce): the pause timer and the TX side of
--       the PAUSE frame generator. A pause quantum is 512 bit times, 64
--       bytes, exactly 8 XGMII words, so the timer counts 8 tx_ce per
--       quantum. tx_paused holds data frames that have not started (the
--       system's TX arbiter closes on it between frames). The frames already
--       committed when a nonzero PAUSE arrives (started: from f_start, a
--       first beat taken by the MAC, to f_end, its terminate sent; or with a
--       first beat offered to the MAC and not yet taken, f_wait, which the
--       arbiter cannot take back) finish first, and the countdown starts
--       after the last of them ends (802.3 Figure 31B-2,
--       transmission_in_progress), so the pause is never shortened. Our own
--       PAUSE frames started later do not hold it. A quanta of 0 cancels the
--       pause at once, also while the countdown waits. With cfg_rx_en low,
--       received PAUSE frames are counted but do not pause.
--       The generator offers 64-bit PAUSE frames (p_*: 18 bytes, the MAC pads
--       them to 60) to the arbiter, which sends them ahead of data frames
--       that have not started and does not hold them while paused.
--   clk (the CSRs'): cfg_tx_send asks for one PAUSE frame with cfg_quanta
--       (latched with the request); one more request can wait (a later one
--       replaces it), and tx_pending reads 1 until the generator has started
--       the frame. The automatic PAUSE configuration is checked and latched
--       here when cfg_auto_en rises.
--
-- Automatic PAUSE (as eth_pause on the 1G core): with cfg_auto_en, reaching
-- cfg_auto_xoff bytes in the RX FIFO sends a PAUSE with cfg_quanta, repeated
-- every refresh interval while the level stays at or above cfg_auto_xon;
-- falling below cfg_auto_xon, or clearing cfg_auto_en, sends one quanta-0
-- PAUSE. cfg_quanta, the thresholds and the refresh (0: half of cfg_quanta,
-- at least 1) are latched when cfg_auto_en rises; an invalid set (quanta 0,
-- not 0 < xon <= xoff <= LEVEL_MAX, or a refresh not under the quanta) raises
-- auto_cfg_err and leaves the feature off until cfg_auto_en is cleared and
-- set again. Automatic frames go first, but a waiting cfg_tx_send never waits
-- behind more than one of them. The refresh interval counts tx_ce quanta
-- from the moment an automatic XOFF left the generator.
--
-- Clock crossings. clk -> rx_clk / tx_clk: the latched automatic settings
-- are static while auto_run is high, and auto_run rises and falls AUTO_SETTLE
-- clk cycles away from any change of them; the station address and
-- cfg_rx_en are quasi-static (two-flop synchronizers, as the system's other
-- settings). The tx_send request is a toggle with its quanta held until the
-- tx_clk side toggles an acknowledge back. rx_clk -> tx_clk: a toggle with
-- the pause_time, which holds from that toggle until the next valid PAUSE
-- frame ends, at least 8 words later; the tx_clk side reads it two cycles
-- after the toggle arrives. Like the FIFO crossings between clk and the
-- transceiver clocks, these multi-bit crossings need their paths bounded
-- (set_max_delay -datapath_only under a destination clock period), not cut.
-- Resets: the clk side of the request handshake resets with the TX crossing
-- (c_tx_rst_n with tx_rst_n, as eth_mac_sys_10g resets each crossing
-- whole). rx_clk and tx_clk reset on their own; the tx_clk side ignores the
-- PAUSE toggle for its first cycles after a reset (a PAUSE frame received
-- then is lost), and an RX reset alone (the toggle returns to 0, the
-- pause_time to 0) at most cancels a pause.
-- VHDL port of rtl/eth_pause_10g.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity eth_pause_10g is
    generic (
        LEVEL_W   : integer := 12;          -- rx_level width (FIFO words, <= 17)
        -- largest XOFF, bytes. Verilog `parameter [19:0]`: only the low 20
        -- bits are used.
        LEVEL_MAX : integer := 16384
    );
    port (
        -- ---- clk: CSR side
        clk              : in  std_logic;
        c_rst_n          : in  std_logic;   -- configuration and status
        c_tx_rst_n       : in  std_logic;   -- the TX crossing, clk side
        cfg_tx_send      : in  std_logic;   -- 1-cycle pulse
        cfg_quanta       : in  std_logic_vector(15 downto 0);
        cfg_rx_en        : in  std_logic;
        cfg_auto_en      : in  std_logic;
        cfg_auto_xoff    : in  std_logic_vector(19 downto 0);
        cfg_auto_xon     : in  std_logic_vector(19 downto 0);
        cfg_auto_refresh : in  std_logic_vector(15 downto 0);
        our_mac          : in  std_logic_vector(47 downto 0);
        tx_pending       : out std_logic;
        auto_cfg_err     : out std_logic;
        auto_active      : out std_logic;   -- synchronized into clk
        paused_sts       : out std_logic;   -- tx_paused synchronized into clk

        -- ---- rx_clk: the RX MAC's output stream and the RX FIFO level
        rx_clk           : in  std_logic;
        rx_rst_n         : in  std_logic;
        rx_tdata         : in  std_logic_vector(63 downto 0);
        rx_tvalid        : in  std_logic;
        rx_tlast         : in  std_logic;
        rx_tuser         : in  std_logic;
        rx_level         : in  std_logic_vector(LEVEL_W-1 downto 0);  -- RX FIFO words held
        rx_pause_evt     : out std_logic;   -- a valid PAUSE frame was received

        -- ---- tx_clk: timer, generator
        tx_clk           : in  std_logic;
        tx_rst_n         : in  std_logic;
        tx_ce            : in  std_logic;
        f_start          : in  std_logic;   -- the MAC took a frame's first beat
        f_wait           : in  std_logic;   -- a first beat is offered, not taken
        f_end            : in  std_logic;   -- the MAC sent a frame's terminate
        tx_paused        : out std_logic;
        p_tdata          : out std_logic_vector(63 downto 0);
        p_tkeep          : out std_logic_vector(7 downto 0);
        p_tvalid         : out std_logic;
        p_tready         : in  std_logic;
        p_tlast          : out std_logic;
        tx_pause_evt     : out std_logic    -- a PAUSE frame left the generator
    );
end entity eth_pause_10g;

architecture rtl of eth_pause_10g is

    constant AUTO_SETTLE  : unsigned(3 downto 0)  := to_unsigned(8, 4);
    constant LEVEL_MAX_U  : unsigned(19 downto 0) := to_unsigned(LEVEL_MAX mod 1048576, 20);

    -- =========================================================================
    -- clk: automatic PAUSE configuration
    -- =========================================================================
    signal auto_en_d    : std_logic;
    signal auto_run     : std_logic;                 -- to rx_clk / tx_clk
    signal a_xoff       : std_logic_vector(19 downto 0);  -- applied settings (cross to rx / tx)
    signal a_xon        : std_logic_vector(19 downto 0);
    signal a_quanta     : std_logic_vector(15 downto 0);
    signal a_refresh    : std_logic_vector(15 downto 0);
    signal s_xoff       : std_logic_vector(19 downto 0);  -- taken at the enable edge
    signal s_xon        : std_logic_vector(19 downto 0);
    signal s_quanta     : std_logic_vector(15 downto 0);
    signal s_refresh    : std_logic_vector(15 downto 0);
    signal have         : std_logic;                 -- a valid snapshot waits to be applied
    signal settle       : unsigned(3 downto 0);      -- clk cycles since the last change
    signal run_want     : std_logic;                 -- applied, run once settled
    signal auto_cfg_ok  : std_logic;
    signal refresh_dflt : std_logic_vector(15 downto 0);
    signal settled      : std_logic;

    -- =========================================================================
    -- clk: tx_send request
    -- =========================================================================
    signal req          : std_logic;
    signal busy         : std_logic;
    signal wait_v       : std_logic;
    signal req_q        : std_logic_vector(15 downto 0);
    signal wait_q       : std_logic_vector(15 downto 0);
    signal ack          : std_logic;                 -- tx_clk: the request was received
    signal t_pend       : std_logic;                 -- tx_clk: a received request waits
    signal ack_s1       : std_logic;
    signal ack_s2       : std_logic;
    signal pend_s1      : std_logic;
    signal pend_s2      : std_logic;
    signal acked        : std_logic;

    -- =========================================================================
    -- rx_clk
    -- =========================================================================
    signal r_beat       : unsigned(1 downto 0);      -- beat of the frame (3 = past the third)
    signal r_match      : std_logic;
    signal r_q          : std_logic_vector(15 downto 0);  -- pause_time of the frame being received
    signal r_hold       : std_logic_vector(15 downto 0);  -- pause_time of the last valid PAUSE
    signal r_tgl        : std_logic;
    signal r_q_now      : std_logic_vector(15 downto 0);

    signal ra_s1        : std_logic_vector(40 downto 0);
    signal ra_s2        : std_logic_vector(40 downto 0);
    signal r_active     : std_logic;
    signal r_run        : std_logic;
    signal r_xoff       : unsigned(19 downto 0);
    signal r_xon        : unsigned(19 downto 0);
    signal level_b      : unsigned(19 downto 0);     -- bytes

    -- =========================================================================
    -- tx_clk
    -- =========================================================================
    signal tc_s1        : std_logic_vector(81 downto 0);
    signal tc_s2        : std_logic_vector(81 downto 0);
    signal ts1          : std_logic_vector(2 downto 0);   -- {req, r_tgl, r_active}
    signal ts2          : std_logic_vector(2 downto 0);
    signal ts3          : std_logic_vector(1 downto 0);   -- {req, r_tgl} one cycle on
    signal warm         : unsigned(1 downto 0);           -- toggles ignored until 3
    signal t_rx_en      : std_logic;
    signal t_run        : std_logic;
    signal t_quanta     : std_logic_vector(15 downto 0);
    signal t_refresh    : std_logic_vector(15 downto 0);
    signal t_mac        : std_logic_vector(47 downto 0);
    signal t_active     : std_logic;
    signal warmed       : std_logic;
    signal rx_evt       : std_logic;
    signal req_evt      : std_logic;

    signal load_d       : std_logic_vector(1 downto 0);
    signal pause_load   : std_logic;
    signal load_q       : std_logic_vector(15 downto 0);

    signal inflight     : unsigned(2 downto 0);      -- frames started and not yet ended
    signal hold_n       : unsigned(2 downto 0);      -- of those, the ones the countdown waits for
    signal remaining    : unsigned(15 downto 0);
    signal qcnt         : unsigned(2 downto 0);      -- tx_ce within the current quantum
    signal inflight_now : unsigned(2 downto 0);
    signal counting     : std_logic;
    signal tx_paused_q  : std_logic;

    constant G_IDLE : std_logic_vector(1 downto 0) := "00";
    constant G_RUN  : std_logic_vector(1 downto 0) := "01";
    constant G_DONE : std_logic_vector(1 downto 0) := "10";
    signal g_st           : std_logic_vector(1 downto 0);
    signal g_idx          : unsigned(1 downto 0);         -- beat 0..2
    signal g_q            : std_logic_vector(15 downto 0); -- quanta of the frame being generated
    signal g_mac          : std_logic_vector(47 downto 0);
    signal g_auto         : std_logic;                    -- the frame being generated is automatic
    signal last_auto      : std_logic;
    signal man_pend       : std_logic;                    -- a tx_send request is waiting here
    signal man_q          : std_logic_vector(15 downto 0);
    signal ack_r          : std_logic;

    signal run_d          : std_logic;
    signal partner_paused : std_logic;                    -- the last automatic PAUSE sent was an XOFF
    signal rq_cnt         : unsigned(2 downto 0);         -- tx_ce within the refresh quantum
    signal refresh_cnt    : unsigned(15 downto 0);        -- quanta since the last automatic XOFF
    signal auto_done      : std_logic;
    signal refresh_due    : std_logic;
    signal xoff_need      : std_logic;
    signal xon_need       : std_logic;
    signal auto_need      : std_logic;
    signal serve_man      : std_logic;

    signal st_s1          : std_logic_vector(1 downto 0);
    signal st_s2          : std_logic_vector(1 downto 0);

    attribute ASYNC_REG : string;
    attribute ASYNC_REG of ack_s1  : signal is "TRUE";
    attribute ASYNC_REG of ack_s2  : signal is "TRUE";
    attribute ASYNC_REG of pend_s1 : signal is "TRUE";
    attribute ASYNC_REG of pend_s2 : signal is "TRUE";
    attribute ASYNC_REG of ra_s1   : signal is "TRUE";
    attribute ASYNC_REG of ra_s2   : signal is "TRUE";
    attribute ASYNC_REG of tc_s1   : signal is "TRUE";
    attribute ASYNC_REG of tc_s2   : signal is "TRUE";
    attribute ASYNC_REG of ts1     : signal is "TRUE";
    attribute ASYNC_REG of ts2     : signal is "TRUE";
    attribute ASYNC_REG of st_s1   : signal is "TRUE";
    attribute ASYNC_REG of st_s2   : signal is "TRUE";

begin

    -- =========================================================================
    -- clk: automatic PAUSE configuration, latched when cfg_auto_en rises
    -- =========================================================================
    auto_cfg_ok <= '1' when unsigned(cfg_quanta) /= 0 and
                            unsigned(cfg_auto_xon) /= 0 and
                            unsigned(cfg_auto_xon) <= unsigned(cfg_auto_xoff) and
                            unsigned(cfg_auto_xoff) <= LEVEL_MAX_U and
                            (unsigned(cfg_auto_refresh) = 0 or
                             unsigned(cfg_auto_refresh) < unsigned(cfg_quanta))
                   else '0';
    refresh_dflt <= '0' & cfg_quanta(15 downto 1) when unsigned(cfg_quanta(15 downto 1)) /= 0
                    else x"0001";
    settled <= '1' when settle = AUTO_SETTLE else '0';

    process (clk, c_rst_n)
    begin
        if c_rst_n = '0' then
            auto_en_d    <= '0';
            auto_run     <= '0';
            run_want     <= '0';
            have         <= '0';
            auto_cfg_err <= '0';
            a_xoff       <= (others => '0');
            a_xon        <= (others => '0');
            a_quanta     <= (others => '0');
            a_refresh    <= (others => '0');
            s_xoff       <= (others => '0');
            s_xon        <= (others => '0');
            s_quanta     <= (others => '0');
            s_refresh    <= (others => '0');
            settle       <= AUTO_SETTLE;
        elsif rising_edge(clk) then
            if settled = '0' then
                settle <= settle + 1;
            end if;
            if cfg_auto_en = '0' then
                auto_en_d    <= '0';
                auto_cfg_err <= '0';
                run_want     <= '0';
                have         <= '0';
                if auto_run = '1' then
                    auto_run <= '0';
                    settle   <= (others => '0');
                end if;
            elsif auto_en_d = '0' then
                -- the rising edge: the settings are taken and checked now;
                -- later writes wait for the next enable
                auto_en_d <= '1';
                if auto_cfg_ok = '1' then
                    s_xoff   <= cfg_auto_xoff;
                    s_xon    <= cfg_auto_xon;
                    s_quanta <= cfg_quanta;
                    if unsigned(cfg_auto_refresh) /= 0 then
                        s_refresh <= cfg_auto_refresh;
                    else
                        s_refresh <= refresh_dflt;
                    end if;
                    have <= '1';
                else
                    auto_cfg_err <= '1';
                end if;
            elsif have = '1' and settled = '1' then
                -- applied once auto_run has been low for AUTO_SETTLE, so the
                -- applied settings never change within AUTO_SETTLE of it
                a_xoff    <= s_xoff;
                a_xon     <= s_xon;
                a_quanta  <= s_quanta;
                a_refresh <= s_refresh;
                have      <= '0';
                run_want  <= '1';
                settle    <= (others => '0');
            elsif run_want = '1' and settled = '1' then
                auto_run <= '1';
                run_want <= '0';
            end if;
        end if;
    end process;

    -- =========================================================================
    -- clk: tx_send request to tx_clk (toggle, quanta held until acknowledged)
    -- =========================================================================
    acked <= busy and not (ack_s2 xor req);

    process (clk, c_tx_rst_n)
    begin
        if c_tx_rst_n = '0' then
            ack_s1  <= '0';
            ack_s2  <= '0';
            pend_s1 <= '0';
            pend_s2 <= '0';
            req     <= '0';
            busy    <= '0';
            wait_v  <= '0';
            req_q   <= (others => '0');
            wait_q  <= (others => '0');
        elsif rising_edge(clk) then
            ack_s1  <= ack;
            ack_s2  <= ack_s1;
            pend_s1 <= t_pend;
            pend_s2 <= pend_s1;
            if busy = '0' or acked = '1' then
                -- free: send the request at hand, the new one first
                if cfg_tx_send = '1' or wait_v = '1' then
                    req <= not req;
                    if cfg_tx_send = '1' then
                        req_q <= cfg_quanta;
                    else
                        req_q <= wait_q;
                    end if;
                    busy   <= '1';
                    wait_v <= '0';
                else
                    busy <= '0';
                end if;
            elsif cfg_tx_send = '1' then
                wait_v <= '1';
                wait_q <= cfg_quanta;
            end if;
        end if;
    end process;
    -- the acknowledge and the tx_clk side's pending flag change in the same
    -- tx_clk cycle and cross through equal synchronizers, so tx_pending has
    -- no gap between the two
    tx_pending <= busy or wait_v or pend_s2;

    -- =========================================================================
    -- rx_clk: PAUSE frame recognition
    -- =========================================================================
    -- beats 0 and 1: destination, source, EtherType, opcode; beat 2: the
    -- pause_time in bytes 16 and 17
    r_q_now <= rx_tdata(7 downto 0) & rx_tdata(15 downto 8) when r_beat = 2 else r_q;

    process (rx_clk, rx_rst_n)
    begin
        if rx_rst_n = '0' then
            r_beat       <= (others => '0');
            r_match      <= '0';
            r_q          <= (others => '0');
            r_hold       <= (others => '0');
            r_tgl        <= '0';
            rx_pause_evt <= '0';
        elsif rising_edge(rx_clk) then
            rx_pause_evt <= '0';
            if rx_tvalid = '1' then
                if r_beat = 0 then
                    if rx_tdata(47 downto 0) = x"010000C28001" then
                        r_match <= '1';
                    else
                        r_match <= '0';
                    end if;
                elsif r_beat = 1 then
                    if r_match = '1' and rx_tdata(63 downto 32) = x"01000888" then
                        r_match <= '1';
                    else
                        r_match <= '0';
                    end if;
                end if;
                if r_beat = 2 then
                    r_q <= r_q_now;
                end if;
                if r_beat /= 3 then
                    r_beat <= r_beat + 1;
                end if;
                if rx_tlast = '1' then
                    r_beat  <= (others => '0');
                    r_match <= '0';
                    if r_match = '1' and r_beat(1) = '1' and rx_tuser = '0' then
                        r_hold       <= r_q_now;
                        r_tgl        <= not r_tgl;
                        rx_pause_evt <= '1';
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- =========================================================================
    -- rx_clk: automatic PAUSE congestion state, from the RX FIFO level
    -- =========================================================================
    r_run   <= ra_s2(40);
    r_xoff  <= unsigned(ra_s2(39 downto 20));
    r_xon   <= unsigned(ra_s2(19 downto 0));
    level_b <= resize(unsigned(rx_level) & "000", 20);

    process (rx_clk, rx_rst_n)
    begin
        if rx_rst_n = '0' then
            ra_s1    <= (others => '0');
            ra_s2    <= (others => '0');
            r_active <= '0';
        elsif rising_edge(rx_clk) then
            ra_s1 <= auto_run & a_xoff & a_xon;
            ra_s2 <= ra_s1;
            if r_run = '0' then
                r_active <= '0';
            elsif level_b >= r_xoff then
                r_active <= '1';
            elsif level_b < r_xon then
                r_active <= '0';
            end if;
        end if;
    end process;

    -- =========================================================================
    -- tx_clk: settings, the PAUSE toggle and the tx_send request
    -- =========================================================================
    process (tx_clk, tx_rst_n)
    begin
        if tx_rst_n = '0' then
            tc_s1 <= (others => '0');
            tc_s2 <= (others => '0');
            ts1   <= (others => '0');
            ts2   <= (others => '0');
            ts3   <= (others => '0');
            warm  <= (others => '0');
        elsif rising_edge(tx_clk) then
            tc_s1 <= cfg_rx_en & auto_run & a_quanta & a_refresh & our_mac;
            tc_s2 <= tc_s1;
            ts1   <= req & r_tgl & r_active;
            ts2   <= ts1;
            ts3   <= ts2(2 downto 1);
            if warm /= 3 then
                warm <= warm + 1;
            end if;
        end if;
    end process;

    t_rx_en   <= tc_s2(81);
    t_run     <= tc_s2(80);
    t_quanta  <= tc_s2(79 downto 64);
    t_refresh <= tc_s2(63 downto 48);
    t_mac     <= tc_s2(47 downto 0);
    t_active  <= ts2(0) and t_run;
    warmed    <= '1' when warm = 3 else '0';
    rx_evt    <= warmed and (ts2(1) xor ts3(0));
    -- the request's two ends always reset together (the TX crossing), so a
    -- toggle made before the tx_clk side left reset is still a request
    req_evt   <= ts2(2) xor ts3(1);

    -- the pause_time is read two cycles after its toggle arrived
    process (tx_clk, tx_rst_n)
    begin
        if tx_rst_n = '0' then
            load_d <= "00";
        elsif rising_edge(tx_clk) then
            load_d <= load_d(0) & rx_evt;
        end if;
    end process;
    pause_load <= load_d(1) and t_rx_en;
    load_q     <= r_hold;

    -- =========================================================================
    -- tx_clk: pause timer
    -- =========================================================================
    inflight_now <= inflight + ("00" & f_start) - ("00" & f_end);
    counting     <= '1' when remaining /= 0 and hold_n = 0 else '0';
    tx_paused    <= tx_paused_q;

    process (tx_clk, tx_rst_n)
    begin
        if tx_rst_n = '0' then
            inflight    <= (others => '0');
            hold_n      <= (others => '0');
            remaining   <= (others => '0');
            qcnt        <= (others => '0');
            tx_paused_q <= '0';
        elsif rising_edge(tx_clk) then
            inflight <= inflight_now;
            if pause_load = '1' then
                remaining <= unsigned(load_q);
                if unsigned(load_q) /= 0 then
                    tx_paused_q <= '1';
                    hold_n      <= inflight_now + ("00" & f_wait);
                else
                    tx_paused_q <= '0';
                    hold_n      <= (others => '0');
                end if;
                qcnt <= (others => '0');
            else
                if f_end = '1' and hold_n /= 0 then
                    hold_n <= hold_n - 1;
                end if;
                if counting = '1' and tx_ce = '1' then
                    qcnt <= qcnt + 1;
                    if qcnt = 7 then
                        remaining <= remaining - 1;
                        if remaining = 1 then
                            tx_paused_q <= '0';
                        end if;
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- =========================================================================
    -- tx_clk: automatic PAUSE policy and the PAUSE frame generator
    -- =========================================================================
    ack    <= ack_r;
    t_pend <= man_pend;

    auto_done   <= '1' when g_st = G_DONE and g_auto = '1' else '0';
    refresh_due <= '1' when refresh_cnt >= unsigned(t_refresh) else '0';
    xoff_need   <= t_active and ((not partner_paused) or refresh_due);
    xon_need    <= partner_paused and not t_active;
    auto_need   <= xoff_need or xon_need;
    serve_man   <= man_pend and ((not auto_need) or last_auto);

    process (tx_clk, tx_rst_n)
    begin
        if tx_rst_n = '0' then
            run_d          <= '0';
            partner_paused <= '0';
            rq_cnt         <= (others => '0');
            refresh_cnt    <= (others => '0');
        elsif rising_edge(tx_clk) then
            run_d <= t_run;
            if t_run = '1' and run_d = '0' then
                -- a new configuration: an XOFF already sent carries the old
                -- quanta; refresh at once (it only goes out while active)
                refresh_cnt <= x"FFFF";
            elsif auto_done = '1' and unsigned(g_q) /= 0 then
                rq_cnt <= (others => '0');
                if g_q = t_quanta then
                    refresh_cnt <= (others => '0');
                else
                    refresh_cnt <= x"FFFF";
                end if;
            elsif tx_ce = '1' then
                rq_cnt <= rq_cnt + 1;
                if rq_cnt = 7 and refresh_cnt /= x"FFFF" then
                    refresh_cnt <= refresh_cnt + 1;
                end if;
            end if;
            if auto_done = '1' then
                if unsigned(g_q) /= 0 then
                    partner_paused <= '1';
                else
                    partner_paused <= '0';
                end if;
            end if;
        end if;
    end process;

    p_tvalid <= '1' when g_st = G_RUN else '0';
    p_tlast  <= '1' when g_st = G_RUN and g_idx = 2 else '0';
    p_tkeep  <= x"03" when g_idx = 2 else x"FF";

    process (g_idx, g_mac, g_q)
    begin
        case to_integer(g_idx) is
            when 0 =>
                p_tdata <= g_mac(39 downto 32) & g_mac(47 downto 40) & x"010000C28001";
            when 1 =>
                p_tdata <= x"01000888" & g_mac(7 downto 0) & g_mac(15 downto 8) &
                           g_mac(23 downto 16) & g_mac(31 downto 24);
            when others =>
                p_tdata <= x"000000000000" & g_q(7 downto 0) & g_q(15 downto 8);
        end case;
    end process;

    process (tx_clk, tx_rst_n)
    begin
        if tx_rst_n = '0' then
            g_st         <= G_IDLE;
            g_idx        <= (others => '0');
            g_q          <= (others => '0');
            g_mac        <= (others => '0');
            g_auto       <= '0';
            last_auto    <= '0';
            man_pend     <= '0';
            man_q        <= (others => '0');
            ack_r        <= '0';
            tx_pause_evt <= '0';
        elsif rising_edge(tx_clk) then
            tx_pause_evt <= '0';
            if req_evt = '1' then
                -- the clk side holds req_q from its toggle until this
                -- acknowledge; it has been stable for the synchronizer's
                -- two cycles. A request still waiting here is replaced.
                man_pend <= '1';
                man_q    <= req_q;
                ack_r    <= not ack_r;
            end if;
            if g_st = G_IDLE then
                g_idx <= (others => '0');
                g_mac <= t_mac;
                if serve_man = '1' then
                    g_q       <= man_q;
                    g_auto    <= '0';
                    last_auto <= '0';
                    man_pend  <= req_evt;   -- a request arriving now stays
                    g_st      <= G_RUN;
                elsif auto_need = '1' then
                    if xoff_need = '1' then
                        g_q <= t_quanta;
                    else
                        g_q <= (others => '0');
                    end if;
                    g_auto    <= '1';
                    last_auto <= '1';
                    g_st      <= G_RUN;
                end if;
            elsif g_st = G_RUN then
                if p_tready = '1' then
                    if g_idx = 2 then
                        g_st <= G_DONE;
                    else
                        g_idx <= g_idx + 1;
                    end if;
                end if;
            else
                tx_pause_evt <= '1';
                g_st         <= G_IDLE;
            end if;
        end if;
    end process;

    -- =========================================================================
    -- Status into clk
    -- =========================================================================
    process (clk, c_rst_n)
    begin
        if c_rst_n = '0' then
            st_s1 <= "00";
            st_s2 <= "00";
        elsif rising_edge(clk) then
            st_s1 <= tx_paused_q & r_active;
            st_s2 <= st_s1;
        end if;
    end process;
    paused_sts  <= st_s2(1);
    auto_active <= st_s2(0);

end architecture rtl;
