-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- axis_wide_cdc.vhd - Wide AXI4-Stream user port for eth_mac_sys
--
-- Puts a USER_BYTES-wide AXIS port on a user clock in front of the MAC's
-- byte-wide AXIS ports on the MAC clock, so the MAC can run at the line byte
-- rate (312.5 MHz at 2.5G) while the user logic runs slower and wider (for
-- example 32 bits at 125 MHz: 4 Gb/s each way).
--
--   TX: s_axis_* (user_clk, USER_BYTES) -> async FIFO -> unpack -> tx_* (mac_clk, 8)
--   RX: rx_* (mac_clk, 8) -> pack -> async FIFO -> m_axis_* (user_clk, USER_BYTES)
--
-- Lane order: frame byte n is in lane n % USER_BYTES (lane 0 = tdata[7:0]).
-- Every beat but the last carries USER_BYTES bytes; tkeep is used only on the
-- tlast beat, where it must be contiguous from lane 0 (1, 3, 7, F for 4
-- bytes). On that beat the bytes up to the highest set tkeep bit are sent; a
-- tkeep of 0 sends lane 0 alone. On RX, tkeep is all ones except on the
-- tlast beat, lanes past the last byte are 0, m_axis_tsof is set on the first
-- beat of a frame and m_axis_terror on the last (as eth_mac_sys sets them on
-- its byte port).
--
-- The packing and unpacking run on the MAC clock and are one byte per clock;
-- the FIFOs cross USER_BYTES-wide words, so the user side needs a clock of at
-- least the MAC byte rate / USER_BYTES to keep up. The TX byte output is
-- registered.
--
-- Depth: eth_mac_sys's GMII transmitter is cut-through. Once a frame starts it
-- needs a byte every MAC clock, and a gap aborts the frame (tx_er). The TX FIFO
-- has to cover the pointer synchronizers' round trip (two user clocks for a
-- freed word to show as space, two MAC clocks for its refill to show as data)
-- on top of the clock ratio, so a user clock just above the minimum or a
-- shallow FIFO can underrun mid-frame. Verified: the default
-- FIFO_ADDR_WIDTH = 5 with USER_BYTES = 4 at 125 MHz against 312.5 MHz,
-- back-to-back frames, no TX checksum offload (ETH-MAC-SYS-WIDE-2G5). Other
-- depths and ratios are not; a MAC with TX_CSUM_OFFLOAD = 1 buffers whole
-- frames before sending and does not underrun.
--
-- Reset: assert user_rst_n and mac_rst_n together (their releases may
-- differ). Each FIFO resets its write and read pointers on their own sides,
-- so resetting one side alone leaves the other pointer where it was, and the
-- FIFO can replay words already sent or lose words not yet read.
-- VHDL port of rtl/axis_wide_cdc.v (formally proven equivalent; see sim/parity/).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

library work;
use work.emz_util_pkg.all;

entity axis_wide_cdc is
    generic (
        USER_BYTES      : integer := 4;              -- user port width in bytes, >= 2
        FIFO_ADDR_WIDTH : integer := 5;              -- words per FIFO = 2^FIFO_ADDR_WIDTH
        FIFO_RAM_STYLE  : string  := "DISTRIBUTED"
    );
    port (
        user_clk      : in  std_logic;
        user_rst_n    : in  std_logic;
        mac_clk       : in  std_logic;
        mac_rst_n     : in  std_logic;

        -- ---- User TX in (user_clk) ----
        s_axis_tdata  : in  std_logic_vector(8*USER_BYTES-1 downto 0);
        s_axis_tkeep  : in  std_logic_vector(USER_BYTES-1 downto 0);
        s_axis_tvalid : in  std_logic;
        s_axis_tready : out std_logic;
        s_axis_tlast  : in  std_logic;

        -- ---- User RX out (user_clk) ----
        m_axis_tdata  : out std_logic_vector(8*USER_BYTES-1 downto 0);
        m_axis_tkeep  : out std_logic_vector(USER_BYTES-1 downto 0);
        m_axis_tvalid : out std_logic;
        m_axis_tready : in  std_logic;
        m_axis_tlast  : out std_logic;
        m_axis_terror : out std_logic;
        m_axis_tsof   : out std_logic;

        -- ---- MAC TX byte port (mac_clk): to eth_mac_sys s_axis_* ----
        tx_tdata      : out std_logic_vector(7 downto 0);
        tx_tvalid     : out std_logic;
        tx_tready     : in  std_logic;
        tx_tlast      : out std_logic;

        -- ---- MAC RX byte port (mac_clk): from eth_mac_sys m_axis_* ----
        rx_tdata      : in  std_logic_vector(7 downto 0);
        rx_tvalid     : in  std_logic;
        rx_tready     : out std_logic;
        rx_tlast      : in  std_logic;
        rx_terror     : in  std_logic;
        rx_tsof       : in  std_logic
    );
end entity axis_wide_cdc;

architecture rtl of axis_wide_cdc is

    constant N  : integer := USER_BYTES;
    function lane_w return integer is
    begin
        if N > 2 then
            return clog2(N);
        end if;
        return 1;
    end function lane_w;
    constant IW : integer := lane_w;                 -- lane index width
    constant DW : integer := 8 * N;
    constant LAST_LANE : unsigned(IW-1 downto 0) := to_unsigned((N - 1) mod 2**IW, IW);
    constant ZERO_IDX  : unsigned(IW-1 downto 0) := (others => '0');

    -- ---- TX ----
    -- FIFO word: {last, keep, data}
    signal txf_wr_data  : std_logic_vector(DW+N downto 0);
    signal txf_wr_en    : std_logic;
    signal txf_rd_data  : std_logic_vector(DW+N downto 0);
    signal txf_empty    : std_logic;
    signal txf_full     : std_logic;
    signal txf_rd_en    : std_logic;

    signal txh_data     : std_logic_vector(DW-1 downto 0);
    signal txh_keep     : std_logic_vector(N-1 downto 0);
    signal txh_last     : std_logic;
    signal txh_last_idx : unsigned(IW-1 downto 0);

    signal tx_idx       : unsigned(IW-1 downto 0);
    signal tx_tvalid_i  : std_logic;
    signal tx_tdata_i   : std_logic_vector(7 downto 0);
    signal tx_tlast_i   : std_logic;
    signal tx_load      : std_logic;
    signal tx_word_end  : std_logic;
    signal tx_lane      : std_logic_vector(7 downto 0);

    -- ---- RX ----
    -- FIFO word: {sof, err, last, keep, data}
    signal rxf_full     : std_logic;
    signal rxf_empty    : std_logic;
    signal rxf_rd_en    : std_logic;
    signal rxf_wr_data  : std_logic_vector(DW+N+2 downto 0);
    signal rxf_wr_en    : std_logic;
    signal rxf_rd_data  : std_logic_vector(DW+N+2 downto 0);

    signal rx_idx       : unsigned(IW-1 downto 0);
    signal rx_acc       : std_logic_vector(DW-1 downto 0);  -- bytes 0..rx_idx-1 of the current word
    signal rx_sof       : std_logic;                        -- current word is a frame's first
    signal rx_take      : std_logic;
    signal rx_word_end  : std_logic;
    signal rx_word      : std_logic_vector(DW-1 downto 0);
    signal rx_keep      : std_logic_vector(N-1 downto 0);
    signal rx_word_sof  : std_logic;

begin

    -- The Verilog instantiates a module named after the error; VHDL states it
    -- directly.
    assert N >= 2
        report "EMACZERO_CONFIG_ERROR_axis_wide_cdc_USER_BYTES_must_be_at_least_2"
        severity failure;

    -- =========================================================================
    -- TX: user words -> async FIFO -> bytes on mac_clk
    -- =========================================================================
    s_axis_tready <= not txf_full;
    txf_wr_data   <= s_axis_tlast & s_axis_tkeep & s_axis_tdata;
    txf_wr_en     <= s_axis_tvalid and not txf_full;

    u_tx_fifo : entity work.async_fifo
        generic map (
            DATA_WIDTH => DW + N + 1,
            ADDR_WIDTH => FIFO_ADDR_WIDTH,
            RAM_STYLE  => FIFO_RAM_STYLE
        )
        port map (
            wr_clk        => user_clk,
            wr_rst_n      => user_rst_n,
            wr_data       => txf_wr_data,
            wr_en         => txf_wr_en,
            wr_full       => txf_full,
            wr_data_count => open,
            rd_clk        => mac_clk,
            rd_rst_n      => mac_rst_n,
            rd_data       => txf_rd_data,
            rd_en         => txf_rd_en,
            rd_empty      => txf_empty
        );

    txh_data <= txf_rd_data(DW-1 downto 0);
    txh_keep <= txf_rd_data(DW+N-1 downto DW);
    txh_last <= txf_rd_data(DW+N);

    -- Index of the head word's last byte: N-1, or the highest set tkeep bit
    -- on a tlast word (0 when tkeep is 0).
    process (txh_last, txh_keep)
        variable v : unsigned(IW-1 downto 0);
    begin
        v := LAST_LANE;
        if txh_last = '1' then
            v := ZERO_IDX;
            for k in 1 to N-1 loop
                if txh_keep(k) = '1' then
                    v := to_unsigned(k mod 2**IW, IW);
                end if;
            end loop;
        end if;
        txh_last_idx <= v;
    end process;

    tx_load     <= (not tx_tvalid_i) or tx_tready;
    tx_word_end <= '1' when tx_idx = txh_last_idx else '0';
    txf_rd_en   <= tx_load and (not txf_empty) and tx_word_end;

    -- Byte lane tx_idx of the head word
    process (txh_data, tx_idx)
        variable v : std_logic_vector(7 downto 0);
    begin
        v := (others => '0');
        for i in 0 to N-1 loop
            if to_integer(tx_idx) = i then
                v := txh_data(8*i+7 downto 8*i);
            end if;
        end loop;
        tx_lane <= v;
    end process;

    process (mac_clk, mac_rst_n)
    begin
        if mac_rst_n = '0' then
            tx_idx      <= (others => '0');
            tx_tvalid_i <= '0';
            tx_tdata_i  <= (others => '0');
            tx_tlast_i  <= '0';
        elsif rising_edge(mac_clk) then
            if tx_load = '1' then
                tx_tvalid_i <= not txf_empty;
                if txf_empty = '0' then
                    tx_tdata_i <= tx_lane;
                    tx_tlast_i <= txh_last and tx_word_end;
                    if tx_word_end = '1' then
                        tx_idx <= (others => '0');
                    else
                        tx_idx <= tx_idx + 1;
                    end if;
                end if;
            end if;
        end if;
    end process;

    tx_tdata  <= tx_tdata_i;
    tx_tvalid <= tx_tvalid_i;
    tx_tlast  <= tx_tlast_i;

    -- =========================================================================
    -- RX: bytes on mac_clk -> pack -> async FIFO -> user words
    -- =========================================================================
    rx_tready   <= not rxf_full;
    rx_take     <= rx_tvalid and not rxf_full;
    rx_word_end <= '1' when (rx_tlast = '1') or (rx_idx = LAST_LANE) else '0';

    -- Word written on its last byte: earlier lanes from rx_acc, this byte in
    -- lane rx_idx, later lanes 0.
    process (rx_acc, rx_idx, rx_tdata)
    begin
        for j in 0 to N-1 loop
            if j < to_integer(rx_idx) then
                rx_word(8*j+7 downto 8*j) <= rx_acc(8*j+7 downto 8*j);
                rx_keep(j)                <= '1';
            elsif j = to_integer(rx_idx) then
                rx_word(8*j+7 downto 8*j) <= rx_tdata;
                rx_keep(j)                <= '1';
            else
                rx_word(8*j+7 downto 8*j) <= (others => '0');
                rx_keep(j)                <= '0';
            end if;
        end loop;
    end process;
    rx_word_sof <= rx_tsof when rx_idx = ZERO_IDX else rx_sof;

    process (mac_clk, mac_rst_n)
    begin
        if mac_rst_n = '0' then
            rx_idx <= (others => '0');
            rx_acc <= (others => '0');
            rx_sof <= '0';
        elsif rising_edge(mac_clk) then
            if rx_take = '1' then
                for i in 0 to N-1 loop
                    if to_integer(rx_idx) = i then
                        rx_acc(8*i+7 downto 8*i) <= rx_tdata;
                    end if;
                end loop;
                if rx_idx = ZERO_IDX then
                    rx_sof <= rx_tsof;
                end if;
                if rx_word_end = '1' then
                    rx_idx <= (others => '0');
                else
                    rx_idx <= rx_idx + 1;
                end if;
            end if;
        end if;
    end process;

    rxf_wr_data <= rx_word_sof & (rx_terror and rx_tlast) & rx_tlast & rx_keep & rx_word;
    rxf_wr_en   <= rx_take and rx_word_end;
    rxf_rd_en   <= m_axis_tready and not rxf_empty;

    u_rx_fifo : entity work.async_fifo
        generic map (
            DATA_WIDTH => DW + N + 3,
            ADDR_WIDTH => FIFO_ADDR_WIDTH,
            RAM_STYLE  => FIFO_RAM_STYLE
        )
        port map (
            wr_clk        => mac_clk,
            wr_rst_n      => mac_rst_n,
            wr_data       => rxf_wr_data,
            wr_en         => rxf_wr_en,
            wr_full       => rxf_full,
            wr_data_count => open,
            rd_clk        => user_clk,
            rd_rst_n      => user_rst_n,
            rd_data       => rxf_rd_data,
            rd_en         => rxf_rd_en,
            rd_empty      => rxf_empty
        );

    m_axis_tvalid <= not rxf_empty;
    m_axis_tdata  <= rxf_rd_data(DW-1 downto 0);
    m_axis_tkeep  <= rxf_rd_data(DW+N-1 downto DW);
    m_axis_tlast  <= rxf_rd_data(DW+N);
    m_axis_terror <= rxf_rd_data(DW+N+1);
    m_axis_tsof   <= rxf_rd_data(DW+N+2);

end architecture rtl;
