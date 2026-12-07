-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- csum_calc64.vhd - IPv4 / IPv6 / TCP / UDP / ICMP checksum engine, 8 bytes
-- per clock (64-bit frame stream, tdata(7 downto 0) = the first byte)
-- VHDL port of rtl/csum_calc64.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================
-- Watches Ethernet frames as 64-bit beats (beat 0 = frame bytes 0..7, no
-- preamble, tkeep all ones except on the last beat) and computes the Internet
-- checksums they carry. The 10G counterpart of csum_calc, shared by the TX
-- inserter (tx_csum_off64) and the RX checker in eth_mac_sys_10g:
--
--   zero_fields = 1 (TX): the IPv4 header and L4 checksum fields are summed
--     as zero, so not res_ip_sum / not res_l4_sum are the values to insert.
--   zero_fields = 0 (RX): the fields are summed as received, so a correct
--     header / datagram folds to 0xFFFF.
--
-- Scope, as csum_calc:
--   - Ethernet II, optionally with one 802.1Q (0x8100) or 802.1ad (0x88A8)
--     tag; IPv4 with any IHL (header checksum); the IPv6 fixed header.
--   - L4 checksum for TCP (6), UDP (17) and ICMP (1) over IPv4, and TCP, UDP
--     and ICMPv6 (58) over IPv6, with the pseudo-header for all but ICMPv4.
--   - Sums cover the IP datagram only, [l3, l3_end) from the IPv4 total
--     length or the IPv6 payload length; UDP covers only its Length field's
--     bytes (RFC 768), which also go in its pseudo-header.
--   - No L4 checksum (res_l4_ok = 0) for IPv4 fragments, UDP whose Length is
--     below 8 or beyond the IP payload, IPv6 with extension headers, other
--     protocols, and IPv4 whose options hold a byte 0x83 or 0x89 anywhere.
--     The last differs from csum_calc, which walks the options for a loose
--     or strict source route (types 0x83 / 0x89) or a malformed length: eight
--     bytes a clock leave no time for the walk, so any such byte, option type
--     or not, leaves the L4 checksum to software. That covers every source
--     route, whatever the list around it; a list that cannot be walked but
--     holds neither byte is summed with the header's own destination.
-- Every header start (14 or 18, plus IHL*4 or 40) is even, so a byte's weight
-- in the 16-bit sum follows the parity of its frame offset, and every 16-bit
-- field of interest lies within one beat.
--
-- Results: one per frame, res_valid for one cycle LATENCY (6) cycles after
-- the cycle in which the frame's last beat was presented, whatever the frame
-- holds, in frame order, with in_tag as it was on that last beat. A new frame
-- may start the cycle after a last beat.
--   res_done   an IP datagram in scope, whole within the frame
--   res_ip4    IPv4 header checksum applies and the header is within the frame
--   res_l4_ok  L4 checksum applies (implies res_done)
-- Frames up to 2048 beats (16384 bytes); a longer frame gets no result flags.
--
-- Pipeline: the header fields are parsed from each beat as it arrives (P);
-- the beat is masked one cycle later (S1), against the fields parsed up to
-- and including it, summed into the frame's accumulators (S2), and the
-- accumulators are folded (F1..F4).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity csum_calc64 is
    generic (
        TAG_W : integer := 2
    );
    port (
        clk          : in  std_logic;
        rst_n        : in  std_logic;
        zero_fields  : in  std_logic;                       -- static: 1 = TX, 0 = RX

        in_valid     : in  std_logic;
        in_data      : in  std_logic_vector(63 downto 0);
        in_keep      : in  std_logic_vector(7 downto 0);
        in_last      : in  std_logic;
        in_tag       : in  std_logic_vector(TAG_W-1 downto 0);  -- taken with the last beat

        res_valid    : out std_logic;
        res_tag      : out std_logic_vector(TAG_W-1 downto 0);
        res_done     : out std_logic;
        res_ip4      : out std_logic;
        res_ip_sum   : out std_logic_vector(15 downto 0);   -- folded IPv4 header sum
        res_ip_pos   : out std_logic_vector(13 downto 0);   -- frame offset of the IPv4 csum MSB
        res_l4_ok    : out std_logic;
        res_l4_udp   : out std_logic;
        res_l4_sum   : out std_logic_vector(15 downto 0);   -- folded L4 sum incl. pseudo-header
        res_l4_pos   : out std_logic_vector(13 downto 0);   -- frame offset of the L4 csum MSB
        res_l4_field : out std_logic_vector(15 downto 0)    -- L4 checksum field as received
    );
end entity csum_calc64;

architecture rtl of csum_calc64 is

    -- ---- helpers -------------------------------------------------------------
    -- lanes of beat b at or past frame offset x
    function ge8(b : unsigned(10 downto 0); x : unsigned(14 downto 0))
        return std_logic_vector is
        variable r  : std_logic_vector(7 downto 0);
        variable bb : unsigned(11 downto 0);
    begin
        bb := resize(b, 12);
        for j in 0 to 7 loop
            if (bb > x(14 downto 3)) or
               ((bb = x(14 downto 3)) and (j >= to_integer(x(2 downto 0)))) then
                r(j) := '1';
            else
                r(j) := '0';
            end if;
        end loop;
        return r;
    end function;

    function bytes_of(m : std_logic_vector(7 downto 0)) return std_logic_vector is
        variable r : std_logic_vector(63 downto 0);    -- lane mask to byte mask
    begin
        for j in 0 to 7 loop
            r(8*j+7 downto 8*j) := (others => m(j));
        end loop;
        return r;
    end function;

    function sum4(x : std_logic_vector(63 downto 0)) return unsigned is
    begin                                              -- the beat's four 16-bit words
        return resize(unsigned(x(7 downto 0)   & x(15 downto 8)),  18) +
               resize(unsigned(x(23 downto 16) & x(31 downto 24)), 18) +
               resize(unsigned(x(39 downto 32) & x(47 downto 40)), 18) +
               resize(unsigned(x(55 downto 48) & x(63 downto 56)), 18);
    end function;

    function ones8(k : std_logic_vector(7 downto 0)) return unsigned is
        variable r : unsigned(3 downto 0);
    begin
        r := (others => '0');
        for j in 0 to 7 loop
            if k(j) = '1' then
                r := r + 1;
            end if;
        end loop;
        return r;
    end function;

    function b2sl(b : boolean) return std_logic is
    begin
        if b then
            return '1';
        else
            return '0';
        end if;
    end function;

    signal B0, B1, B2, B3, B4, B5, B6, B7 : std_logic_vector(7 downto 0);

    -- =========================================================================
    -- P: header fields, parsed from the beats as they arrive
    -- =========================================================================
    signal ib       : unsigned(10 downto 0);    -- index of the next beat in its frame
    signal ib_ovf   : std_logic;                -- the frame is past 2048 beats
    signal in_first : std_logic;

    signal vlan     : std_logic;                -- one tag seen; EtherType at 16-17
    signal l3k      : std_logic;                -- l3o known
    signal l3o      : unsigned(4 downto 0);     -- 14 or 18
    signal f4, f6   : std_logic;                -- IPv4 / IPv6 (EtherType and version)
    signal hlen     : unsigned(5 downto 0);     -- IPv4 IHL*4
    signal iplen    : unsigned(15 downto 0);    -- IPv4 total length / IPv6 payload length
    signal frag     : std_logic;                -- IPv4 MF or fragment offset /= 0
    signal proto    : std_logic_vector(7 downto 0);
    signal l4p_ok   : std_logic;                -- proto has an L4 checksum here
    signal udp      : std_logic;
    signal l4off    : unsigned(4 downto 0);     -- L4 checksum offset in the L4 header
    signal lenok    : std_logic;                -- l3e within the 2048 beats
    signal l3e      : unsigned(14 downto 0);    -- one past the datagram
    signal l4s      : unsigned(13 downto 0);    -- L4 header (one past the IPv4 header)
    signal l4e      : unsigned(14 downto 0);    -- one past the L4 bytes summed
    signal l4cp     : unsigned(13 downto 0);    -- L4 checksum field
    signal udpp     : unsigned(13 downto 0);    -- UDP Length field (l4s + 4)
    signal l4len    : unsigned(15 downto 0);    -- IP payload length
    signal udplen   : unsigned(15 downto 0);

    signal et1      : std_logic_vector(15 downto 0);
    signal tag1     : std_logic;
    signal et2      : std_logic_vector(15 downto 0);
    signal v4t      : std_logic;
    signal v6t      : std_logic;
    signal l_v4     : std_logic;
    signal l_l3o    : unsigned(4 downto 0);
    signal l_hl     : unsigned(5 downto 0);
    signal l_il     : unsigned(15 downto 0);
    signal l_end    : unsigned(16 downto 0);
    signal l_cap    : std_logic;

    signal p_cap    : std_logic;
    signal p_now    : std_logic_vector(7 downto 0);
    signal p_frg    : std_logic_vector(7 downto 0);    -- IPv4 flags / offset bytes
    signal p_fr2    : std_logic_vector(7 downto 0);
    signal p_off    : unsigned(4 downto 0);
    signal p_ok     : std_logic;

    signal u_cap    : std_logic;
    signal u_now    : unsigned(15 downto 0);

    -- =========================================================================
    -- S1
    -- =========================================================================
    signal s1_v, s1_last, s1_first, s1_ovf : std_logic;
    signal s1_b     : unsigned(10 downto 0);
    signal s1_d     : std_logic_vector(63 downto 0);
    signal s1_k     : std_logic_vector(7 downto 0);
    signal s1_tag   : std_logic_vector(TAG_W-1 downto 0);

    signal l3ok     : std_logic;
    signal l3o14    : unsigned(13 downto 0);
    signal ph_lo    : unsigned(13 downto 0);
    signal ph_hi    : unsigned(13 downto 0);

    signal m_ip, m_ipf, m_ph, m_l4, m_l4f, m_opt : std_logic_vector(7 downto 0);
    signal opt_lane : std_logic_vector(7 downto 0);
    signal opt_now  : std_logic;

    signal fld_hit  : std_logic;
    signal fld_now  : std_logic_vector(15 downto 0);

    signal opt_r, ovf_r : std_logic;
    signal fld_r    : std_logic_vector(15 downto 0);
    signal opt_all  : std_logic;
    signal ovf_all  : std_logic;
    signal fld_all  : std_logic_vector(15 downto 0);

    signal flen      : unsigned(14 downto 0);
    signal struct4   : std_logic;
    signal struct_ok : std_logic;
    signal udp_ok    : std_logic;
    signal l4_able   : std_logic;
    signal v_done    : std_logic;
    signal v_ip4     : std_logic;

    -- =========================================================================
    -- S2
    -- =========================================================================
    signal s2_v, s2_first, s2_last : std_logic;
    signal s2_ip, s2_ph, s2_l4 : std_logic_vector(63 downto 0);
    signal c2_done, c2_ip4, c2_l4ok, c2_udp, c2_useph : std_logic;
    signal c2_proto : std_logic_vector(7 downto 0);
    signal c2_phlen : unsigned(15 downto 0);
    signal c2_fld   : std_logic_vector(15 downto 0);
    signal c2_ippos, c2_l4pos : unsigned(13 downto 0);
    signal c2_tag   : std_logic_vector(TAG_W-1 downto 0);

    signal w_ip, w_ph, w_l4 : unsigned(17 downto 0);
    signal ip_acc, ph_acc   : unsigned(23 downto 0);
    signal l4_acc           : unsigned(31 downto 0);
    signal ip_new, ph_new   : unsigned(23 downto 0);
    signal l4_new           : unsigned(31 downto 0);

    -- =========================================================================
    -- F1..F4
    -- =========================================================================
    signal f1_v, f2_v, f3_v : std_logic;
    signal f1_ip, f1_ph     : unsigned(23 downto 0);
    signal f1_l4, f2_l4     : unsigned(31 downto 0);
    signal f2_ip, f3_l4     : unsigned(16 downto 0);
    signal f3_ip            : unsigned(15 downto 0);
    signal c3_done, c3_ip4, c3_l4ok, c3_udp, c3_useph : std_logic;
    signal c3_proto : std_logic_vector(7 downto 0);
    signal c3_phlen : unsigned(15 downto 0);
    signal c3_fld   : std_logic_vector(15 downto 0);
    signal c3_ippos, c3_l4pos : unsigned(13 downto 0);
    signal c3_tag   : std_logic_vector(TAG_W-1 downto 0);
    signal c4_done, c4_ip4, c4_l4ok, c4_udp : std_logic;
    signal c4_fld   : std_logic_vector(15 downto 0);
    signal c4_ippos, c4_l4pos : unsigned(13 downto 0);
    signal c4_tag   : std_logic_vector(TAG_W-1 downto 0);
    signal c5_done, c5_ip4, c5_l4ok, c5_udp : std_logic;
    signal c5_fld   : std_logic_vector(15 downto 0);
    signal c5_ippos, c5_l4pos : unsigned(13 downto 0);
    signal c5_tag   : std_logic_vector(TAG_W-1 downto 0);

begin

    B0 <= in_data(7 downto 0);   B1 <= in_data(15 downto 8);  B2 <= in_data(23 downto 16);
    B3 <= in_data(31 downto 24); B4 <= in_data(39 downto 32); B5 <= in_data(47 downto 40);
    B6 <= in_data(55 downto 48); B7 <= in_data(63 downto 56);

    -- =========================================================================
    -- P: header fields, parsed from the beats as they arrive
    -- =========================================================================
    in_first <= '1' when ib = 0 and ib_ovf = '0' else '0';

    -- beat 1: EtherType at lanes 4-5; untagged, the IP header starts at lane 6
    et1   <= B4 & B5;
    tag1  <= '1' when et1 = x"8100" or et1 = x"88A8" else '0';
    -- beat 2, tagged: EtherType at lanes 0-1, the IP header at lane 2
    et2   <= B0 & B1;
    v4t   <= '1' when et2 = x"0800" and B2(7 downto 4) = "0100" else '0';
    v6t   <= '1' when et2 = x"86DD" and B2(7 downto 4) = "0110" else '0';
    -- beat 2: the length fields (the IHL too when tagged)
    l_v4  <= v4t when vlan = '1' else f4;
    l_l3o <= to_unsigned(18, 5) when vlan = '1' else to_unsigned(14, 5);
    l_hl  <= unsigned(B2(3 downto 0)) & "00" when vlan = '1' else hlen;
    l_il  <= unsigned(B4 & B5) when l_v4 = '1' and vlan = '1' else
             unsigned(B0 & B1) when l_v4 = '1' else
             unsigned(B6 & B7) when vlan = '1' else
             unsigned(B2 & B3);
    l_end <= resize(l_l3o, 17) + resize(l_il, 17) when l_v4 = '1' else
             resize(l_l3o, 17) + 40 + resize(l_il, 17);
    l_cap <= '1' when ib = 2 and ib_ovf = '0' and (vlan = '1' or l3k = '1') else '0';

    -- the protocol: beat 2 untagged, beat 3 tagged
    p_cap <= '1' when ib_ovf = '0' and
                      ((vlan = '1' and ib = 3) or (vlan = '0' and ib = 2)) and
                      l3k = '1' and (f4 = '1' or f6 = '1') else '0';
    p_now <= B3 when f4 = '1' and vlan = '1' else
             B7 when f4 = '1' else
             B0 when vlan = '1' else
             B4;
    p_frg <= B0 when vlan = '1' else B4;
    p_fr2 <= B1 when vlan = '1' else B5;

    process (p_now, f4, f6)
    begin
        p_ok <= '1';
        case p_now is
            when x"06" =>                                   -- TCP
                p_off <= to_unsigned(16, 5);
            when x"11" =>                                   -- UDP
                p_off <= to_unsigned(6, 5);
            when x"01" =>                                   -- ICMP
                p_off <= to_unsigned(2, 5); p_ok <= f4;
            when x"3A" =>                                   -- ICMPv6
                p_off <= to_unsigned(2, 5); p_ok <= f6;
            when others =>
                p_off <= to_unsigned(0, 5); p_ok <= '0';
        end case;
    end process;

    -- the UDP Length: at l4s + 4, lane 2 or 6 of its beat
    u_cap <= '1' when ib_ovf = '0' and udp = '1' and lenok = '1' and l3k = '1' and
                      (f4 = '1' or f6 = '1') and ib = udpp(13 downto 3) else '0';
    u_now <= unsigned(B6 & B7) when udpp(2) = '1' else unsigned(B2 & B3);

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            ib     <= (others => '0');
            ib_ovf <= '0';
            vlan   <= '0';
            l3k    <= '0';
            l3o    <= to_unsigned(14, 5);
            f4     <= '0';
            f6     <= '0';
            hlen   <= to_unsigned(20, 6);
            iplen  <= (others => '0');
            frag   <= '0';
            proto  <= (others => '0');
            l4p_ok <= '0';
            udp    <= '0';
            l4off  <= (others => '0');
            lenok  <= '0';
            l3e    <= (others => '0');
            l4s    <= (others => '1');
            l4e    <= (others => '0');
            l4cp   <= (others => '1');
            udpp   <= (others => '1');
            l4len  <= (others => '0');
            udplen <= (others => '0');
        elsif rising_edge(clk) then
            if in_valid = '1' then
                if in_last = '1' then
                    ib     <= (others => '0');
                    ib_ovf <= '0';
                elsif ib = 16#7FF# then
                    ib_ovf <= '1';
                else
                    ib <= ib + 1;
                end if;

                if in_first = '1' then
                    -- beat 0 is addresses only: start the frame afresh
                    vlan   <= '0';
                    l3k    <= '0';
                    l3o    <= to_unsigned(14, 5);
                    f4     <= '0';
                    f6     <= '0';
                    hlen   <= to_unsigned(20, 6);
                    iplen  <= (others => '0');
                    frag   <= '0';
                    proto  <= (others => '0');
                    l4p_ok <= '0';
                    udp    <= '0';
                    l4off  <= (others => '0');
                    lenok  <= '0';
                    l3e    <= (others => '0');
                    l4s    <= (others => '1');
                    l4e    <= (others => '0');
                    l4cp   <= (others => '1');
                    udpp   <= (others => '1');
                    l4len  <= (others => '0');
                    udplen <= (others => '0');
                end if;

                if ib = 1 and ib_ovf = '0' then
                    if tag1 = '1' then
                        vlan <= '1';
                    else
                        l3k  <= '1';
                        l3o  <= to_unsigned(14, 5);
                        f4   <= b2sl(et1 = x"0800" and B6(7 downto 4) = "0100");
                        f6   <= b2sl(et1 = x"86DD" and B6(7 downto 4) = "0110");
                        hlen <= unsigned(B6(3 downto 0)) & "00";
                        if et1 = x"86DD" then
                            l4s  <= to_unsigned(54, 14);
                            udpp <= to_unsigned(58, 14);
                        else
                            l4s  <= 14 + resize(unsigned(B6(3 downto 0)) & "00", 14);
                            udpp <= 18 + resize(unsigned(B6(3 downto 0)) & "00", 14);
                        end if;
                    end if;
                end if;

                if ib = 2 and ib_ovf = '0' and vlan = '1' then
                    l3k  <= '1';
                    l3o  <= to_unsigned(18, 5);
                    f4   <= v4t;
                    f6   <= v6t;
                    hlen <= unsigned(B2(3 downto 0)) & "00";
                    if v6t = '1' then
                        l4s  <= to_unsigned(58, 14);
                        udpp <= to_unsigned(62, 14);
                    else
                        l4s  <= 18 + resize(unsigned(B2(3 downto 0)) & "00", 14);
                        udpp <= 22 + resize(unsigned(B2(3 downto 0)) & "00", 14);
                    end if;
                end if;

                if l_cap = '1' then
                    iplen <= l_il;
                    lenok <= b2sl(l_end <= 16#04000#);
                    l3e   <= l_end(14 downto 0);
                    l4e   <= l_end(14 downto 0);
                    if l_v4 = '1' then
                        l4len <= l_il - resize(l_hl, 16);
                    else
                        l4len <= l_il;
                    end if;
                end if;

                if p_cap = '1' then
                    proto  <= p_now;
                    l4p_ok <= p_ok;
                    udp    <= b2sl(p_now = x"11");
                    l4off  <= p_off;
                    l4cp   <= l4s + resize(p_off, 14);
                    if f4 = '1' then
                        frag <= b2sl(p_frg(5) = '1' or p_frg(4 downto 0) /= "00000" or
                                     p_fr2 /= x"00");
                    end if;
                end if;

                if u_cap = '1' then
                    udplen <= u_now;
                    if u_now >= 8 and u_now <= l4len then
                        l4e <= resize(l4s, 15) + u_now(14 downto 0);
                    end if;
                end if;
            end if;
        end if;
    end process;

    -- =========================================================================
    -- S1: mask the beat against the fields parsed up to and including it
    -- =========================================================================
    process (clk, rst_n)
    begin
        if rst_n = '0' then
            s1_v     <= '0';
            s1_last  <= '0';
            s1_first <= '0';
            s1_ovf   <= '0';
            s1_b     <= (others => '0');
            s1_d     <= (others => '0');
            s1_k     <= (others => '0');
            s1_tag   <= (others => '0');
        elsif rising_edge(clk) then
            s1_v <= in_valid;
            if in_valid = '1' then
                s1_last  <= in_last;
                s1_first <= in_first;
                s1_ovf   <= ib_ovf;
                s1_b     <= ib;
                s1_d     <= in_data;
                s1_k     <= in_keep;
                s1_tag   <= in_tag;
            end if;
        end if;
    end process;

    l3ok  <= l3k and (f4 or f6);
    l3o14 <= resize(l3o, 14);
    ph_lo <= l3o14 + 12 when f4 = '1' else l3o14 + 8;
    ph_hi <= l3o14 + 20 when f4 = '1' else l3o14 + 40;

    -- (the Verilog passes 14-bit offsets to ge8's 15-bit input: zero-extended,
    -- and a sum computed at the input's 15 bits)
    m_ip  <= (ge8(s1_b, resize(l3o14, 15)) and not ge8(s1_b, resize(l4s, 15)))
             when (l3k = '1' and f4 = '1') else x"00";
    m_ipf <= (ge8(s1_b, resize(l3o14, 15) + 10) and not ge8(s1_b, resize(l3o14, 15) + 12))
             when (zero_fields = '1' and l3k = '1' and f4 = '1') else x"00";
    m_ph  <= (ge8(s1_b, resize(ph_lo, 15)) and not ge8(s1_b, resize(ph_hi, 15)))
             when l3ok = '1' else x"00";
    m_l4  <= (ge8(s1_b, resize(l4s, 15)) and not ge8(s1_b, l4e))
             when (l3ok = '1' and lenok = '1') else x"00";
    m_l4f <= (ge8(s1_b, resize(l4cp, 15)) and not ge8(s1_b, resize(l4cp, 15) + 2))
             when zero_fields = '1' else x"00";
    m_opt <= (ge8(s1_b, resize(l3o14, 15) + 20) and not ge8(s1_b, resize(l4s, 15)))
             when (l3k = '1' and f4 = '1') else x"00";

    -- an option byte 0x83 / 0x89 (see header)
    process (m_opt, s1_d)
    begin
        for oj in 0 to 7 loop
            opt_lane(oj) <= m_opt(oj) and b2sl(s1_d(8*oj+7 downto 8*oj) = x"83" or
                                               s1_d(8*oj+7 downto 8*oj) = x"89");
        end loop;
    end process;
    opt_now <= '0' when opt_lane = x"00" else '1';

    -- the L4 checksum field as received (an even lane)
    fld_hit <= '1' when s1_b = l4cp(13 downto 3) else '0';
    fld_now <= s1_d(7 downto 0)   & s1_d(15 downto 8)  when l4cp(2 downto 1) = "00" else
               s1_d(23 downto 16) & s1_d(31 downto 24) when l4cp(2 downto 1) = "01" else
               s1_d(39 downto 32) & s1_d(47 downto 40) when l4cp(2 downto 1) = "10" else
               s1_d(55 downto 48) & s1_d(63 downto 56);

    -- per-frame flags gathered at S1
    opt_all <= ((not s1_first) and opt_r) or opt_now;
    ovf_all <= ((not s1_first) and ovf_r) or s1_ovf;
    fld_all <= fld_now when fld_hit = '1' else
               x"0000" when s1_first = '1' else
               fld_r;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            opt_r <= '0';
            ovf_r <= '0';
            fld_r <= (others => '0');
        elsif rising_edge(clk) then
            if s1_v = '1' then
                opt_r <= opt_all;
                ovf_r <= ovf_all;
                fld_r <= fld_all;
            end if;
        end if;
    end process;

    -- frame verdicts, taken with the last beat (P still holds this frame:
    -- a next frame's first beat changes it only at the end of this cycle)
    flen      <= resize(s1_b & "000", 15) + resize(ones8(s1_k), 15);
    struct4   <= b2sl(f4 = '1' and l3k = '1' and hlen >= 20 and iplen >= resize(hlen, 16));
    struct_ok <= lenok and (struct4 or (f6 and l3k));
    udp_ok    <= b2sl(udplen >= 8 and udplen <= l4len);
    l4_able   <= b2sl(struct_ok = '1' and l4p_ok = '1' and
                      not (f4 = '1' and (frag = '1' or opt_all = '1')) and
                      l4len >= resize(l4off, 16) + 2 and (udp = '0' or udp_ok = '1'));
    v_done    <= b2sl(struct_ok = '1' and l3e <= flen and ovf_all = '0');
    v_ip4     <= b2sl(struct4 = '1' and resize(l4s, 15) <= flen and ovf_all = '0');

    -- =========================================================================
    -- S2: sum the masked beat into the frame's accumulators
    -- =========================================================================
    process (clk, rst_n)
    begin
        if rst_n = '0' then
            s2_v     <= '0';
            s2_first <= '0';
            s2_last  <= '0';
            s2_ip    <= (others => '0');
            s2_ph    <= (others => '0');
            s2_l4    <= (others => '0');
            c2_done  <= '0';
            c2_ip4   <= '0';
            c2_l4ok  <= '0';
            c2_udp   <= '0';
            c2_useph <= '0';
            c2_proto <= (others => '0');
            c2_phlen <= (others => '0');
            c2_fld   <= (others => '0');
            c2_ippos <= (others => '0');
            c2_l4pos <= (others => '0');
            c2_tag   <= (others => '0');
        elsif rising_edge(clk) then
            s2_v <= s1_v;
            if s1_v = '1' then
                s2_first <= s1_first;
                s2_last  <= s1_last;
                s2_ip    <= s1_d and bytes_of(m_ip and not m_ipf);
                s2_ph    <= s1_d and bytes_of(m_ph);
                s2_l4    <= s1_d and bytes_of(m_l4 and not m_l4f);
            end if;
            if s1_v = '1' and s1_last = '1' then
                c2_done  <= v_done;
                c2_ip4   <= v_ip4;
                c2_l4ok  <= v_done and l4_able;
                c2_udp   <= udp;
                c2_useph <= f6 or b2sl(proto /= x"01");
                c2_proto <= proto;
                if udp = '1' then
                    c2_phlen <= udplen;
                else
                    c2_phlen <= l4len;
                end if;
                c2_fld   <= fld_all;
                c2_ippos <= l3o14 + 10;
                c2_l4pos <= l4cp;
                c2_tag   <= s1_tag;
            end if;
        end if;
    end process;

    w_ip   <= sum4(s2_ip);
    w_ph   <= sum4(s2_ph);
    w_l4   <= sum4(s2_l4);
    ip_new <= resize(w_ip, 24) when s2_first = '1' else ip_acc + resize(w_ip, 24);
    ph_new <= resize(w_ph, 24) when s2_first = '1' else ph_acc + resize(w_ph, 24);
    l4_new <= resize(w_l4, 32) when s2_first = '1' else l4_acc + resize(w_l4, 32);

    -- =========================================================================
    -- F1..F4: totals, pseudo-header, folds
    -- =========================================================================
    process (clk, rst_n)
    begin
        if rst_n = '0' then
            ip_acc <= (others => '0');
            ph_acc <= (others => '0');
            l4_acc <= (others => '0');
            f1_v   <= '0';
            f2_v   <= '0';
            f3_v   <= '0';
            f1_ip  <= (others => '0');
            f1_ph  <= (others => '0');
            f1_l4  <= (others => '0');
            f2_l4  <= (others => '0');
            f2_ip  <= (others => '0');
            f3_l4  <= (others => '0');
            f3_ip  <= (others => '0');
            c3_done <= '0'; c3_ip4 <= '0'; c3_l4ok <= '0'; c3_udp <= '0';
            c3_useph <= '0'; c3_proto <= (others => '0'); c3_phlen <= (others => '0');
            c3_fld <= (others => '0');
            c3_ippos <= (others => '0'); c3_l4pos <= (others => '0'); c3_tag <= (others => '0');
            c4_done <= '0'; c4_ip4 <= '0'; c4_l4ok <= '0'; c4_udp <= '0';
            c4_fld <= (others => '0'); c4_ippos <= (others => '0'); c4_l4pos <= (others => '0');
            c4_tag <= (others => '0');
            c5_done <= '0'; c5_ip4 <= '0'; c5_l4ok <= '0'; c5_udp <= '0';
            c5_fld <= (others => '0'); c5_ippos <= (others => '0'); c5_l4pos <= (others => '0');
            c5_tag <= (others => '0');
            res_valid    <= '0';
            res_tag      <= (others => '0');
            res_done     <= '0';
            res_ip4      <= '0';
            res_ip_sum   <= (others => '0');
            res_ip_pos   <= (others => '0');
            res_l4_ok    <= '0';
            res_l4_udp   <= '0';
            res_l4_sum   <= (others => '0');
            res_l4_pos   <= (others => '0');
            res_l4_field <= (others => '0');
        elsif rising_edge(clk) then
            if s2_v = '1' then
                ip_acc <= ip_new;
                ph_acc <= ph_new;
                l4_acc <= l4_new;
            end if;

            -- F1: the frame's totals
            f1_v <= s2_v and s2_last;
            if s2_v = '1' and s2_last = '1' then
                f1_ip    <= ip_new;
                f1_ph    <= ph_new;
                f1_l4    <= l4_new;
                c3_done  <= c2_done;
                c3_ip4   <= c2_ip4;
                c3_l4ok  <= c2_l4ok;
                c3_udp   <= c2_udp;
                c3_useph <= c2_useph;
                c3_proto <= c2_proto;
                c3_phlen <= c2_phlen;
                c3_fld   <= c2_fld;
                c3_ippos <= c2_ippos;
                c3_l4pos <= c2_l4pos;
                c3_tag   <= c2_tag;
            end if;

            -- F2: add the pseudo-header; first fold of the IPv4 sum
            f2_v <= f1_v;
            if f1_v = '1' then
                if c3_useph = '1' then
                    f2_l4 <= f1_l4 + (resize(f1_ph, 32) + resize(unsigned(c3_proto), 32) +
                                      resize(c3_phlen, 32));
                else
                    f2_l4 <= f1_l4;
                end if;
                f2_ip    <= resize(f1_ip(15 downto 0), 17) + resize(f1_ip(23 downto 16), 17);
                c4_done  <= c3_done;
                c4_ip4   <= c3_ip4;
                c4_l4ok  <= c3_l4ok;
                c4_udp   <= c3_udp;
                c4_fld   <= c3_fld;
                c4_ippos <= c3_ippos;
                c4_l4pos <= c3_l4pos;
                c4_tag   <= c3_tag;
            end if;

            -- F3: first fold of the L4 sum; final fold of the IPv4 sum
            f3_v <= f2_v;
            if f2_v = '1' then
                f3_l4    <= resize(f2_l4(15 downto 0), 17) + resize(f2_l4(31 downto 16), 17);
                f3_ip    <= f2_ip(15 downto 0) + resize(f2_ip(16 downto 16), 16);
                c5_done  <= c4_done;
                c5_ip4   <= c4_ip4;
                c5_l4ok  <= c4_l4ok;
                c5_udp   <= c4_udp;
                c5_fld   <= c4_fld;
                c5_ippos <= c4_ippos;
                c5_l4pos <= c4_l4pos;
                c5_tag   <= c4_tag;
            end if;

            -- F4: final fold of the L4 sum; results
            res_valid <= f3_v;
            if f3_v = '1' then
                res_l4_sum   <= std_logic_vector(f3_l4(15 downto 0) +
                                                 resize(f3_l4(16 downto 16), 16));
                res_ip_sum   <= std_logic_vector(f3_ip);
                res_done     <= c5_done;
                res_ip4      <= c5_ip4;
                res_l4_ok    <= c5_l4ok;
                res_l4_udp   <= c5_udp;
                res_l4_field <= c5_fld;
                res_ip_pos   <= std_logic_vector(c5_ippos);
                res_l4_pos   <= std_logic_vector(c5_l4pos);
                res_tag      <= c5_tag;
            end if;
        end if;
    end process;

end architecture rtl;
