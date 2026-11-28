-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- tx_csum_off64.vhd - TX checksum offload for 64-bit streams: IPv4 header,
-- TCP, UDP, ICMP, ICMPv6
-- VHDL port of rtl/tx_csum_off64.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================
-- Inline AXI4-Stream stage ahead of the 10G MAC's TX FIFO (eth_mac_sys_10g,
-- TX_CSUM_OFFLOAD=1); the 10G counterpart of tx_csum_off. For each frame
-- with `enable` high (taken with the frame's first beat) it computes and
-- writes the IPv4 header checksum and the TCP / UDP / ICMP / ICMPv6
-- checksum, whatever software left in those fields, within csum_calc64's
-- scope (outside it the L4 field, or the whole frame, passes unchanged). A
-- UDP checksum that computes to 0 is sent as 0xFFFF. As on 1G, the IPv4
-- header checksum is written only when the whole datagram is in the frame.
--
-- The checksum fields precede the bytes they cover, so the stage stores each
-- frame before sending it: a buffer of 2**BUF_ADDR_WIDTH words (sync_fifo)
-- holds frames, and a metadata FIFO each stored frame's patch values
-- and positions, written csum_calc64's LATENCY cycles after the frame's last
-- beat. Frames are taken back to back at one beat per clock; a frame leaves
-- once its metadata is in, so the stage adds about a frame plus 8 cycles of
-- latency and no gaps.
--
-- s_axis: tkeep all ones except on the last beat. tuser on any beat is
-- carried to the same beat of m_axis. A frame of more than
-- 2**BUF_ADDR_WIDTH words cannot be stored whole: it is cut there (m_axis
-- tlast on its last stored word, the rest discarded up to its own tlast) and
-- m_drop is high with each of its words, so the frame FIFO behind drops it.
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

library work;
use work.emz_util_pkg.all;

entity tx_csum_off64 is
    generic (
        BUF_ADDR_WIDTH  : integer := 11;    -- buffer 2**n words
        -- frames stored with their metadata, 2**n: by default as many 8-beat
        -- (60-byte) frames as the buffer holds, so a long frame on its way out
        -- does not hold off the minimum frames queued behind it.
        -- -1 derives max(0, BUF_ADDR_WIDTH - 3), as in Verilog.
        META_ADDR_WIDTH : integer := -1
    );
    port (
        clk           : in  std_logic;
        rst_n         : in  std_logic;
        enable        : in  std_logic;

        s_axis_tdata  : in  std_logic_vector(63 downto 0);
        s_axis_tkeep  : in  std_logic_vector(7 downto 0);
        s_axis_tvalid : in  std_logic;
        s_axis_tready : out std_logic;
        s_axis_tlast  : in  std_logic;
        s_axis_tuser  : in  std_logic;

        m_axis_tdata  : out std_logic_vector(63 downto 0);
        m_axis_tkeep  : out std_logic_vector(7 downto 0);
        m_axis_tvalid : out std_logic;
        m_axis_tready : in  std_logic;
        m_axis_tlast  : out std_logic;
        m_axis_tuser  : out std_logic;
        m_drop        : out std_logic           -- this frame is to be dropped (cut)
    );
end entity tx_csum_off64;

architecture rtl of tx_csum_off64 is

    -- The Verilog default depends on BUF_ADDR_WIDTH, which a VHDL-93
    -- generic default cannot reference.
    function meta_aw_f return integer is
    begin
        if META_ADDR_WIDTH = -1 then
            return max_int(0, BUF_ADDR_WIDTH - 3);
        end if;
        return META_ADDR_WIDTH;
    end function;

    constant META_AW    : integer := meta_aw_f;
    constant MAX_BEATS  : integer := 2 ** BUF_ADDR_WIDTH;
    constant META_DEPTH : integer := 2 ** META_AW;
    constant CW         : integer := BUF_ADDR_WIDTH + 1;
    constant MW         : integer := META_AW + 1;
    constant META_INDEX_W : integer := max_int(1, META_AW);

    -- {drop, ip_patch, ip_csum, ip_pos, l4_patch, l4_csum, l4_pos}
    constant META_W     : integer := 1 + 1 + 16 + 14 + 1 + 16 + 14;

    function imax(a, b : integer) return integer is
    begin
        if a > b then
            return a;
        end if;
        return b;
    end function;
    constant EW         : integer := imax(CW, 11);

    -- replace the 16-bit field at even lane 2*w of d with v (MSB first)
    function patch16(d : std_logic_vector(63 downto 0); w : unsigned(1 downto 0);
                     v : std_logic_vector(15 downto 0)) return std_logic_vector is
        variable r : std_logic_vector(63 downto 0);
        variable i : integer;
    begin
        r := d;
        i := to_integer(w);
        r(16*i+15 downto 16*i) := v(7 downto 0) & v(15 downto 8);
        return r;
    end function;

    -- =========================================================================
    -- Ingest
    -- =========================================================================
    signal in_drop    : std_logic;              -- discarding a cut frame's tail
    signal in_mid     : std_logic;              -- past a frame's first beat
    signal en_f       : std_logic;              -- enable, taken with the first beat
    signal in_cnt     : unsigned(CW-1 downto 0);    -- beats of the frame taken so far
    signal inflight   : unsigned(MW-1 downto 0);    -- frames taken, metadata not yet written
    signal meta_wr    : unsigned(MW-1 downto 0);
    signal meta_rd    : unsigned(MW-1 downto 0);
    signal buf_full   : std_logic;

    signal meta_need  : unsigned(MW downto 0);
    signal meta_room  : std_logic;
    signal s_ready_i  : std_logic;
    signal in_hs      : std_logic;
    signal at_max     : std_logic;
    signal in_last    : std_logic;
    signal cut_now    : std_logic;
    signal en_now     : std_logic;
    signal c_in_tag   : std_logic_vector(1 downto 0);

    signal c_v, c_done, c_ip4, c_l4_ok, c_l4_udp : std_logic;
    signal c_tag      : std_logic_vector(1 downto 0);
    signal c_ip_pos   : std_logic_vector(13 downto 0);
    signal c_l4_pos   : std_logic_vector(13 downto 0);
    signal c_ip_sum   : std_logic_vector(15 downto 0);
    signal c_l4_sum   : std_logic_vector(15 downto 0);

    -- =========================================================================
    -- Storage
    -- =========================================================================
    signal buf_wdata  : std_logic_vector(73 downto 0);
    signal buf_q      : std_logic_vector(73 downto 0);
    signal buf_v      : std_logic;
    signal buf_pop    : std_logic;

    signal ip_csum    : std_logic_vector(15 downto 0);
    signal l4_csum_c  : std_logic_vector(15 downto 0);
    signal l4_csum    : std_logic_vector(15 downto 0);
    signal patch_ok   : std_logic;
    signal meta_in    : std_logic_vector(META_W-1 downto 0);

    type meta_mem_t is array (0 to META_DEPTH-1) of std_logic_vector(META_W-1 downto 0);
    signal meta_mem   : meta_mem_t;
    signal meta_waddr : unsigned(META_INDEX_W-1 downto 0);
    signal meta_raddr : unsigned(META_INDEX_W-1 downto 0);
    signal meta_v     : std_logic;
    signal meta_pop   : std_logic;

    -- =========================================================================
    -- Egress
    -- =========================================================================
    signal mq         : std_logic_vector(META_W-1 downto 0);
    signal q_drop     : std_logic;
    signal q_ip_patch : std_logic;
    signal q_ip_csum  : std_logic_vector(15 downto 0);
    signal q_ip_pos   : unsigned(13 downto 0);
    signal q_l4_patch : std_logic;
    signal q_l4_csum  : std_logic_vector(15 downto 0);
    signal q_l4_pos   : unsigned(13 downto 0);

    signal eg_b       : unsigned(CW-1 downto 0);    -- beat index of the head word
    signal eg_e       : unsigned(EW-1 downto 0);    -- both zero-extended to EW bits
    signal ip_be      : unsigned(EW-1 downto 0);
    signal l4_be      : unsigned(EW-1 downto 0);
    signal hit_ip     : std_logic;
    signal hit_l4     : std_logic;
    signal d_ip       : std_logic_vector(63 downto 0);
    signal m_valid_i  : std_logic;

begin

    -- =========================================================================
    -- Ingest
    -- =========================================================================
    -- a frame starts only with room for its metadata
    meta_need <= resize(meta_wr - meta_rd, MW + 1) + resize(inflight, MW + 1);
    meta_room <= '1' when meta_need < META_DEPTH else '0';

    s_ready_i     <= in_drop or ((not buf_full) and (in_mid or meta_room));
    s_axis_tready <= s_ready_i;

    in_hs   <= s_axis_tvalid and s_ready_i and not in_drop;
    at_max  <= '1' when in_cnt = MAX_BEATS - 1 else '0';
    in_last <= s_axis_tlast or at_max;
    cut_now <= at_max and not s_axis_tlast;
    en_now  <= en_f when in_mid = '1' else enable;

    -- checksum engine on the beats taken; tag = {enable, cut}
    c_in_tag <= en_now & cut_now;

    u_calc : entity work.csum_calc64
        generic map (TAG_W => 2)
        port map (
            clk          => clk,
            rst_n        => rst_n,
            zero_fields  => '1',
            in_valid     => in_hs,
            in_data      => s_axis_tdata,
            in_keep      => s_axis_tkeep,
            in_last      => in_last,
            in_tag       => c_in_tag,
            res_valid    => c_v,
            res_tag      => c_tag,
            res_done     => c_done,
            res_ip4      => c_ip4,
            res_ip_sum   => c_ip_sum,
            res_ip_pos   => c_ip_pos,
            res_l4_ok    => c_l4_ok,
            res_l4_udp   => c_l4_udp,
            res_l4_sum   => c_l4_sum,
            res_l4_pos   => c_l4_pos,
            res_l4_field => open
        );

    process (clk, rst_n)
        variable add : unsigned(MW-1 downto 0);
        variable sub : unsigned(MW-1 downto 0);
    begin
        if rst_n = '0' then
            in_drop  <= '0';
            in_mid   <= '0';
            en_f     <= '0';
            in_cnt   <= (others => '0');
            inflight <= (others => '0');
        elsif rising_edge(clk) then
            if in_hs = '1' then
                if in_mid = '0' then
                    en_f <= enable;
                end if;
                in_mid <= not in_last;
                if in_last = '1' then
                    in_cnt <= (others => '0');
                else
                    in_cnt <= in_cnt + 1;
                end if;
                if cut_now = '1' then
                    in_drop <= '1';
                end if;
            elsif in_drop = '1' and s_axis_tvalid = '1' and s_axis_tlast = '1' then
                in_drop <= '0';
            end if;
            add := (others => '0');
            add(0) := in_hs and in_last;
            sub := (others => '0');
            sub(0) := c_v;
            inflight <= inflight + add - sub;
        end if;
    end process;

    -- =========================================================================
    -- Storage: words {tuser, tlast, tkeep, tdata}; per-frame metadata
    -- =========================================================================
    buf_wdata <= s_axis_tuser & in_last & s_axis_tkeep & s_axis_tdata;

    u_buf : entity work.sync_fifo
        generic map (
            DATA_WIDTH => 74,
            ADDR_WIDTH => BUF_ADDR_WIDTH
        )
        port map (
            clk         => clk,
            rst_n       => rst_n,
            wr_data     => buf_wdata,
            wr_en       => in_hs,
            wr_full     => buf_full,
            rd_data     => buf_q,
            rd_valid    => buf_v,
            rd_en       => buf_pop,
            rd_empty    => open,
            count       => open,
            wr_overflow => open
        );

    ip_csum   <= not c_ip_sum;
    l4_csum_c <= not c_l4_sum;
    l4_csum   <= x"FFFF" when (c_l4_udp = '1' and l4_csum_c = x"0000") else l4_csum_c;
    patch_ok  <= c_tag(1) and (not c_tag(0)) and c_done;

    meta_in <= c_tag(0) &
               (patch_ok and c_ip4)   & ip_csum & c_ip_pos &
               (patch_ok and c_l4_ok) & l4_csum & c_l4_pos;

    meta_v <= '1' when meta_wr /= meta_rd else '0';
    -- At depth one, the pointers still toggle to distinguish full from empty.
    meta_waddr <= (others => '0') when META_AW = 0 else meta_wr(META_INDEX_W-1 downto 0);
    meta_raddr <= (others => '0') when META_AW = 0 else meta_rd(META_INDEX_W-1 downto 0);

    process (clk)
    begin
        if rising_edge(clk) then
            if c_v = '1' then
                meta_mem(to_integer(meta_waddr)) <= meta_in;
            end if;
        end if;
    end process;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            meta_wr <= (others => '0');
            meta_rd <= (others => '0');
        elsif rising_edge(clk) then
            if c_v = '1' then
                meta_wr <= meta_wr + 1;
            end if;
            if meta_pop = '1' then
                meta_rd <= meta_rd + 1;
            end if;
        end if;
    end process;

    -- =========================================================================
    -- Egress: the head frame's words once its metadata is in, patched
    -- =========================================================================
    mq         <= meta_mem(to_integer(meta_raddr));
    q_drop     <= mq(62);
    q_ip_patch <= mq(61);
    q_ip_csum  <= mq(60 downto 45);
    q_ip_pos   <= unsigned(mq(44 downto 31));
    q_l4_patch <= mq(30);
    q_l4_csum  <= mq(29 downto 14);
    q_l4_pos   <= unsigned(mq(13 downto 0));

    eg_e   <= resize(eg_b, EW);
    ip_be  <= resize(q_ip_pos(13 downto 3), EW);
    l4_be  <= resize(q_l4_pos(13 downto 3), EW);
    hit_ip <= '1' when q_ip_patch = '1' and eg_e = ip_be else '0';
    hit_l4 <= '1' when q_l4_patch = '1' and eg_e = l4_be else '0';
    d_ip   <= patch16(buf_q(63 downto 0), q_ip_pos(2 downto 1), q_ip_csum) when hit_ip = '1'
              else buf_q(63 downto 0);

    m_valid_i     <= buf_v and meta_v;
    m_axis_tvalid <= m_valid_i;
    m_axis_tdata  <= patch16(d_ip, q_l4_pos(2 downto 1), q_l4_csum) when hit_l4 = '1' else d_ip;
    m_axis_tkeep  <= buf_q(71 downto 64);
    m_axis_tlast  <= buf_q(72);
    m_axis_tuser  <= buf_q(73);
    m_drop        <= q_drop;
    buf_pop       <= m_valid_i and m_axis_tready;
    meta_pop      <= buf_pop and buf_q(72);

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            eg_b <= (others => '0');
        elsif rising_edge(clk) then
            if buf_pop = '1' then
                if buf_q(72) = '1' then
                    eg_b <= (others => '0');
                else
                    eg_b <= eg_b + 1;
                end if;
            end if;
        end if;
    end process;

end architecture rtl;
