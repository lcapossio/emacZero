-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- axis_async_frame_fifo.vhd - asynchronous store-and-forward frame FIFO
--
-- Frames go in on wr_clk and come out on rd_clk, whole: the read side sees a
-- frame only once its last word has been written, so a frame is never read
-- out faster than it arrives and never cut short. A frame can be dropped as
-- it is written:
--   - s_drop on any of its words (the 10G RX path uses it for the address
--     filter and for bad frames): the write pointer goes back to the start of
--     the frame and nothing of it is ever read.
--   - no room: with DROP_WHEN_FULL=1 (a writer with no backpressure, such as
--     the RX MAC) a word that finds the FIFO full drops its frame, and the
--     rest of that frame is discarded. With DROP_WHEN_FULL=0, s_ready
--     backpressures the writer instead, and a frame is dropped only when it
--     alone fills the whole FIFO (it could never complete).
-- One pulse per frame reports what happened: wr_frame_ok, wr_frame_drop
-- (s_drop) or wr_frame_overflow (no room).
--
-- Clock crossing: the read pointer crosses to the write side in Gray code as
-- usual. The committed write pointer jumps by a whole frame at once, so it
-- crosses by handshake instead: the write side holds a snapshot of it and
-- toggles a request; the read side, once the request is through its
-- synchronizer, takes the (by then stable) snapshot and toggles an
-- acknowledge back; then the next snapshot can go. The read side therefore
-- only ever learns of whole frames, and can read a frame as fast as it likes,
-- whichever clock is faster. One transfer takes about three cycles of each
-- clock and carries every frame committed since the last one.
--
-- Reset: both sides hold pointers into the same memory, so reset them
-- together. With one side reset alone, the other would go on from its old
-- pointer and read or overwrite stale memory. Both must be in reset at once
-- at some point; either may come out first (eth_mac_sys_10g resets each
-- crossing whole).
--
-- Storage is block RAM with a registered read into a one-word output stage
-- (the first-word-fall-through head), one word per rd_clk sustained.
-- m_data / m_last are valid while m_valid is high; m_valid and m_ready pops.
-- VHDL port of rtl/axis_async_frame_fifo.v (formally proven equivalent; see
-- sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity axis_async_frame_fifo is
    generic (
        DATA_WIDTH     : integer := 73;
        ADDR_WIDTH     : integer := 11;     -- depth 2**ADDR_WIDTH words
        DROP_WHEN_FULL : integer := 1
    );
    port (
        wr_clk            : in  std_logic;
        wr_rst_n          : in  std_logic;
        s_data            : in  std_logic_vector(DATA_WIDTH-1 downto 0);
        s_last            : in  std_logic;
        s_drop            : in  std_logic;
        s_valid           : in  std_logic;
        s_ready           : out std_logic;
        wr_frame_ok       : out std_logic;
        wr_frame_drop     : out std_logic;
        wr_frame_overflow : out std_logic;
        -- words held, write side: lags reads by the pointer sync, never under
        wr_count          : out std_logic_vector(ADDR_WIDTH downto 0);

        rd_clk            : in  std_logic;
        rd_rst_n          : in  std_logic;
        m_data            : out std_logic_vector(DATA_WIDTH-1 downto 0);
        m_last            : out std_logic;
        m_valid           : out std_logic;
        m_ready           : in  std_logic
    );
end entity axis_async_frame_fifo;

architecture rtl of axis_async_frame_fifo is

    constant DEPTH : integer := 2 ** ADDR_WIDTH;
    constant W     : integer := ADDR_WIDTH + 1;

    function bin2gray(b : unsigned(W-1 downto 0)) return unsigned is
    begin
        return b xor shift_right(b, 1);
    end function;

    function gray2bin(g : unsigned(W-1 downto 0)) return unsigned is
        variable b : unsigned(W-1 downto 0);
    begin
        b := g;
        for i in 1 to W-1 loop
            b := b xor shift_right(g, i);
        end loop;
        return b;
    end function;

    type mem_t is array (0 to DEPTH-1) of std_logic_vector(DATA_WIDTH downto 0);
    signal mem : mem_t;
    attribute ram_style : string;
    attribute ram_style of mem : signal is "block";

    signal rd_ptr     : unsigned(W-1 downto 0);     -- read side: next word to read
    signal rd_gray    : unsigned(W-1 downto 0);
    signal ack        : std_logic;                  -- read side: acknowledge toggle

    -- write side
    signal wr_ptr     : unsigned(W-1 downto 0);     -- next word to write
    signal commit     : unsigned(W-1 downto 0);     -- end of the last whole frame
    signal snap       : unsigned(W-1 downto 0);     -- commit as last offered to the read side
    signal req        : std_logic;                  -- toggles to offer snap
    signal ack_s1     : std_logic;
    signal ack_s2     : std_logic;
    signal discard    : std_logic;                  -- dropping the rest of a frame
    signal drop_acc   : std_logic;                  -- s_drop seen earlier in this frame
    signal rd_gray_s1 : unsigned(W-1 downto 0);     -- read pointer, synchronized
    signal rd_gray_s2 : unsigned(W-1 downto 0);

    signal rd_bin_w   : unsigned(W-1 downto 0);
    signal used       : unsigned(W-1 downto 0);
    signal full       : std_logic;
    signal fsize      : unsigned(W-1 downto 0);
    signal stuck      : std_logic;
    signal s_ready_i  : std_logic;
    signal beat       : std_logic;

    -- read side
    signal req_s1     : std_logic;
    signal req_s2     : std_logic;
    signal avail      : unsigned(W-1 downto 0);     -- end of the frames the read side knows of
    signal mem_empty  : std_logic;
    signal head       : std_logic_vector(DATA_WIDTH downto 0);  -- block RAM read register, no reset
    signal head_v     : std_logic;
    signal pop        : std_logic;
    signal mem_rd     : std_logic;

    attribute ASYNC_REG : string;
    attribute ASYNC_REG of ack_s1     : signal is "TRUE";
    attribute ASYNC_REG of ack_s2     : signal is "TRUE";
    attribute ASYNC_REG of rd_gray_s1 : signal is "TRUE";
    attribute ASYNC_REG of rd_gray_s2 : signal is "TRUE";
    attribute ASYNC_REG of req_s1     : signal is "TRUE";
    attribute ASYNC_REG of req_s2     : signal is "TRUE";

begin

    -- ------------------------------------------------------------ write side
    rd_bin_w <= gray2bin(rd_gray_s2);
    used     <= wr_ptr - rd_bin_w;
    full     <= used(ADDR_WIDTH);
    -- a frame that alone fills the FIFO can never complete
    fsize    <= wr_ptr - commit;
    stuck    <= full and fsize(ADDR_WIDTH);

    s_ready_i <= '1' when DROP_WHEN_FULL /= 0 else (discard or not full);
    s_ready   <= s_ready_i;
    wr_count  <= std_logic_vector(used);

    beat <= s_valid and s_ready_i;

    process (wr_clk)
    begin
        if rising_edge(wr_clk) then
            if beat = '1' and discard = '0' and full = '0' then
                mem(to_integer(wr_ptr(ADDR_WIDTH-1 downto 0))) <= s_last & s_data;
            end if;
        end if;
    end process;

    process (wr_clk, wr_rst_n)
    begin
        if wr_rst_n = '0' then
            wr_ptr            <= (others => '0');
            commit            <= (others => '0');
            snap              <= (others => '0');
            req               <= '0';
            discard           <= '0';
            drop_acc          <= '0';
            wr_frame_ok       <= '0';
            wr_frame_drop     <= '0';
            wr_frame_overflow <= '0';
        elsif rising_edge(wr_clk) then
            wr_frame_ok       <= '0';
            wr_frame_drop     <= '0';
            wr_frame_overflow <= '0';

            -- offer the latest commit once the last offer is acknowledged
            if req = ack_s2 and snap /= commit then
                snap <= commit;
                req  <= not req;
            end if;

            if beat = '1' then
                if discard = '1' then
                    if s_last = '1' then
                        discard           <= '0';
                        wr_frame_overflow <= '1';
                    end if;
                elsif full = '1' then
                    -- only reachable with DROP_WHEN_FULL=1: no room
                    wr_ptr   <= commit;
                    drop_acc <= '0';
                    if s_last = '1' then
                        wr_frame_overflow <= '1';
                    else
                        discard <= '1';
                    end if;
                elsif s_last = '1' then
                    drop_acc <= '0';
                    if drop_acc = '1' or s_drop = '1' then
                        wr_ptr        <= commit;
                        wr_frame_drop <= '1';
                    else
                        wr_ptr      <= wr_ptr + 1;
                        commit      <= wr_ptr + 1;
                        wr_frame_ok <= '1';
                    end if;
                else
                    wr_ptr   <= wr_ptr + 1;
                    drop_acc <= drop_acc or s_drop;
                end if;
            elsif stuck = '1' and discard = '0' and DROP_WHEN_FULL = 0 then
                -- backpressure mode: the frame being written fills the FIFO
                wr_ptr   <= commit;
                drop_acc <= '0';
                discard  <= '1';
            end if;
        end if;
    end process;

    process (wr_clk, wr_rst_n)
    begin
        if wr_rst_n = '0' then
            rd_gray_s1 <= (others => '0');
            rd_gray_s2 <= (others => '0');
            ack_s1     <= '0';
            ack_s2     <= '0';
        elsif rising_edge(wr_clk) then
            rd_gray_s1 <= rd_gray;
            rd_gray_s2 <= rd_gray_s1;
            ack_s1     <= ack;
            ack_s2     <= ack_s1;
        end if;
    end process;

    -- ------------------------------------------------------------- read side
    process (rd_clk, rd_rst_n)
    begin
        if rd_rst_n = '0' then
            req_s1 <= '0';
            req_s2 <= '0';
            ack    <= '0';
            avail  <= (others => '0');
        elsif rising_edge(rd_clk) then
            req_s1 <= req;
            req_s2 <= req_s1;
            if req_s2 /= ack then
                avail <= snap;      -- held since req toggled
                ack   <= req_s2;
            end if;
        end if;
    end process;

    mem_empty <= '1' when rd_ptr = avail else '0';
    pop       <= m_ready and head_v;
    mem_rd    <= (not mem_empty) and ((not head_v) or pop);

    process (rd_clk)
    begin
        if rising_edge(rd_clk) then
            if mem_rd = '1' then
                head <= mem(to_integer(rd_ptr(ADDR_WIDTH-1 downto 0)));
            end if;
        end if;
    end process;

    process (rd_clk, rd_rst_n)
    begin
        if rd_rst_n = '0' then
            rd_ptr  <= (others => '0');
            rd_gray <= (others => '0');
            head_v  <= '0';
        elsif rising_edge(rd_clk) then
            if mem_rd = '1' then
                rd_ptr  <= rd_ptr + 1;
                rd_gray <= bin2gray(rd_ptr + 1);
                head_v  <= '1';
            elsif pop = '1' then
                head_v  <= '0';
            end if;
        end if;
    end process;

    m_valid <= head_v;
    m_data  <= head(DATA_WIDTH-1 downto 0);
    m_last  <= head(DATA_WIDTH);

end architecture rtl;
