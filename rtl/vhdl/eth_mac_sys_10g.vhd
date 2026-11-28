-- SPDX-License-Identifier: Apache-2.0
-- Copyright (c) 2026 Leonardo Capossio - bard0 design
-- =============================================================================
-- eth_mac_sys_10g.vhd - 10G Ethernet MAC system: 64-bit AXI4-Stream in the
-- application clock domain, XGMII to a 10GBASE-R PCS, AXI4-Lite CSRs
--
--   clk domain                       | xgmii_tx_clk             | xgmii_rx_clk
--   s_axis -> [csum insert] -> TX frame FIFO -> eth_mac_10g_tx -> RS -> XGMII TX
--   m_axis <- RX frame FIFO <- filter <- [csum check] <- eth_mac_10g_rx <- XGMII RX
--                                                                   RS <-'
--
-- VHDL port of rtl/eth_mac_sys_10g.v (formally proven equivalent; see
-- sim/parity/). The behaviour, the register map, the clock crossings and
-- their reset rules are described in the header of rtl/eth_mac_sys_10g.v
-- and in docs/registers.md; this file follows it statement for statement.
-- MAC_ADDR_AT_RESET and IP_ADDR_AT_RESET are std_logic_vector generics (48
-- and 32 bits do not fit a VHDL integer).
-- =============================================================================

library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

use work.emz_version_pkg.all;
use work.emz_util_pkg.max_int;

entity eth_mac_sys_10g is
    generic (
        MAX_FRAME_JUMBO    : integer := 9018;
        TX_FIFO_ADDR_WIDTH : integer := 11;     -- 2**n 8-byte words (11: 16 KB)
        RX_FIFO_ADDR_WIDTH : integer := 11;
        MCAST_HASH_FILTER  : integer := 0;
        TX_CSUM_OFFLOAD    : integer := 0;      -- 1: build the TX checksum inserter
        RX_CSUM_OFFLOAD    : integer := 0;      -- 1: build the RX checksum checker
        -- Reset values, for designs with no CPU: TXRX_EN_AT_RESET sets
        -- CTRL[1:0], JUMBO_AT_RESET CTRL[6], MAC_ADDR_AT_RESET the station
        -- address, IP_ADDR_AT_RESET IP_ADDR (the 1G core's 192.168.137.200).
        TXRX_EN_AT_RESET   : integer := 0;
        JUMBO_AT_RESET     : integer := 0;
        MAC_ADDR_AT_RESET  : std_logic_vector(47 downto 0) := x"000000000000";
        IP_ADDR_AT_RESET   : std_logic_vector(31 downto 0) := x"C0A889C8"
    );
    port (
        clk            : in  std_logic;
        rst_n          : in  std_logic;

        -- AXI4-Lite CSR slave (clk)
        s_axi_awaddr   : in  std_logic_vector(7 downto 0);
        s_axi_awvalid  : in  std_logic;
        s_axi_awready  : out std_logic;
        s_axi_wdata    : in  std_logic_vector(31 downto 0);
        s_axi_wstrb    : in  std_logic_vector(3 downto 0);
        s_axi_wvalid   : in  std_logic;
        s_axi_wready   : out std_logic;
        s_axi_bresp    : out std_logic_vector(1 downto 0);
        s_axi_bvalid   : out std_logic;
        s_axi_bready   : in  std_logic;
        s_axi_araddr   : in  std_logic_vector(7 downto 0);
        s_axi_arvalid  : in  std_logic;
        s_axi_arready  : out std_logic;
        s_axi_rdata    : out std_logic_vector(31 downto 0);
        s_axi_rresp    : out std_logic_vector(1 downto 0);
        s_axi_rvalid   : out std_logic;
        s_axi_rready   : in  std_logic;

        -- AXI4-Stream TX slave (clk)
        s_axis_tdata   : in  std_logic_vector(63 downto 0);
        s_axis_tkeep   : in  std_logic_vector(7 downto 0);
        s_axis_tvalid  : in  std_logic;
        s_axis_tready  : out std_logic;
        s_axis_tlast   : in  std_logic;
        s_axis_tuser   : in  std_logic;

        -- AXI4-Stream RX master (clk)
        m_axis_tdata   : out std_logic_vector(63 downto 0);
        m_axis_tkeep   : out std_logic_vector(7 downto 0);
        m_axis_tvalid  : out std_logic;
        m_axis_tready  : in  std_logic;
        m_axis_tlast   : out std_logic;
        m_axis_tuser   : out std_logic;

        -- XGMII TX (xgmii_tx_clk): one word per xgmii_tx_ready
        xgmii_tx_clk   : in  std_logic;
        xgmii_tx_rst_n : in  std_logic;
        xgmii_txd      : out std_logic_vector(63 downto 0);
        xgmii_txc      : out std_logic_vector(7 downto 0);
        xgmii_tx_ready : in  std_logic;

        -- XGMII RX (xgmii_rx_clk): one word per xgmii_rx_valid
        xgmii_rx_clk   : in  std_logic;
        xgmii_rx_rst_n : in  std_logic;
        xgmii_rxd      : in  std_logic_vector(63 downto 0);
        xgmii_rxc      : in  std_logic_vector(7 downto 0);
        xgmii_rx_valid : in  std_logic;

        -- PCS status (any domain; synchronized here)
        pcs_block_lock : in  std_logic;
        pcs_hi_ber     : in  std_logic;

        -- IP_ADDR (clk), for a board-level L3 stack
        cfg_ip_addr    : out std_logic_vector(31 downto 0)
    );
end entity eth_mac_sys_10g;

architecture rtl of eth_mac_sys_10g is

    -- ---- helpers
    function bool2sl(b : boolean) return std_logic is
    begin
        if b then return '1'; else return '0'; end if;
    end function;

    function ones8(k : std_logic_vector(7 downto 0)) return unsigned is
        variable n : unsigned(3 downto 0);
    begin
        n := (others => '0');
        for j in 0 to 7 loop
            if k(j) = '1' then
                n := n + 1;
            end if;
        end loop;
        return n;
    end function;

    function wmask(old : std_logic_vector(31 downto 0);
                   d   : std_logic_vector(31 downto 0);
                   s   : std_logic_vector(3 downto 0)) return std_logic_vector is
        variable r : std_logic_vector(31 downto 0);
    begin
        for b in 0 to 3 loop
            if s(b) = '1' then
                r(8*b+7 downto 8*b) := d(8*b+7 downto 8*b);
            else
                r(8*b+7 downto 8*b) := old(8*b+7 downto 8*b);
            end if;
        end loop;
        return r;
    end function;

    -- 20'd8 << RX_FIFO_ADDR_WIDTH
    function rxf_bytes_f(aw : integer) return unsigned is
    begin
        return shift_left(to_unsigned(8, 20), aw);
    end function;

    function ctrl_rst_f(txrx, jumbo : integer) return std_logic_vector is
        variable r : std_logic_vector(31 downto 0);
    begin
        r := (others => '0');
        if txrx /= 0 then
            r(1 downto 0) := "11";
        end if;
        if jumbo /= 0 then
            r(6) := '1';
        end if;
        return r;
    end function;

    function caps_f return std_logic_vector is
        variable r : std_logic_vector(31 downto 0);
    begin
        r := (others => '0');
        r(31 downto 16) := std_logic_vector(to_unsigned(MAX_FRAME_JUMBO mod 65536, 16));
        r(9)            := '1';
        r(8 downto 4)   := std_logic_vector(to_unsigned(RX_FIFO_ADDR_WIDTH mod 32, 5) + 3);
        r(3)            := '1';
        r(2)            := bool2sl(RX_CSUM_OFFLOAD /= 0);
        r(1)            := bool2sl(TX_CSUM_OFFLOAD /= 0);
        r(0)            := bool2sl(MCAST_HASH_FILTER /= 0);
        return r;
    end function;

    constant RXF_BYTES : unsigned(19 downto 0) := rxf_bytes_f(RX_FIFO_ADDR_WIDTH);
    constant CTRL_RST  : std_logic_vector(31 downto 0) := ctrl_rst_f(TXRX_EN_AT_RESET, JUMBO_AT_RESET);
    constant CAPS      : std_logic_vector(31 downto 0) := caps_f;

    constant SEL_NONE  : std_logic_vector(1 downto 0) := "00";
    constant SEL_DATA  : std_logic_vector(1 downto 0) := "01";
    constant SEL_PAUSE : std_logic_vector(1 downto 0) := "10";

    -- =========================================================================
    -- CSRs (clk)
    -- =========================================================================
    signal ctrl        : std_logic_vector(31 downto 0);
    signal mac_addr    : std_logic_vector(47 downto 0);
    signal mc_hash     : std_logic_vector(63 downto 0);
    signal scratch     : std_logic_vector(31 downto 0);
    signal ip_addr     : std_logic_vector(31 downto 0);
    signal p_rx_en     : std_logic;
    signal p_auto_en   : std_logic;
    signal p_send      : std_logic;
    signal p_quanta    : std_logic_vector(15 downto 0);
    signal p_refresh   : std_logic_vector(15 downto 0);
    signal p_xoff      : std_logic_vector(19 downto 0);
    signal p_xon       : std_logic_vector(19 downto 0);

    signal cfg_tx_en   : std_logic;
    signal cfg_rx_en   : std_logic;
    signal cfg_promisc : std_logic;
    signal cfg_jumbo   : std_logic;
    signal cfg_pass    : std_logic;
    signal cfg_tx_csum : std_logic;
    signal cfg_rx_csum : std_logic;

    -- status synchronizers
    signal lock_s      : std_logic_vector(1 downto 0);
    signal hiber_s     : std_logic_vector(1 downto 0);
    signal lock_d      : std_logic;
    signal lock_lost   : std_logic;

    signal rx_fault    : std_logic_vector(1 downto 0);
    signal flt_s1      : std_logic_vector(1 downto 0);
    signal flt_s2      : std_logic_vector(1 downto 0);
    signal flt_s3      : std_logic_vector(1 downto 0);
    signal flt_st      : std_logic_vector(1 downto 0);
    signal flt_d       : std_logic_vector(1 downto 0);
    signal st_lf       : std_logic;
    signal st_rf       : std_logic;
    signal lf_new      : std_logic;
    signal rf_new      : std_logic;

    -- crossing resets
    signal txl_arst_n  : std_logic;
    signal rxl_arst_n  : std_logic;
    signal txa_c       : std_logic;
    signal rxa_c       : std_logic;
    signal txa_s       : std_logic_vector(1 downto 0);
    signal rxa_s       : std_logic_vector(2 downto 0);
    signal a_tx_rst_n  : std_logic;
    signal a_rx_rst_n  : std_logic;
    signal a_rx_fall   : std_logic;
    signal txt_s       : std_logic_vector(2 downto 0);
    signal rxt_s       : std_logic_vector(2 downto 0);
    signal t_tx_rst_n  : std_logic;
    signal t_rx_rst_n  : std_logic;

    attribute ASYNC_REG : string;
    attribute ASYNC_REG of lock_s  : signal is "TRUE";
    attribute ASYNC_REG of hiber_s : signal is "TRUE";
    attribute ASYNC_REG of flt_s1  : signal is "TRUE";
    attribute ASYNC_REG of flt_s2  : signal is "TRUE";
    attribute ASYNC_REG of txa_c   : signal is "TRUE";
    attribute ASYNC_REG of rxa_c   : signal is "TRUE";
    attribute ASYNC_REG of txa_s   : signal is "TRUE";
    attribute ASYNC_REG of rxa_s   : signal is "TRUE";
    attribute ASYNC_REG of txt_s   : signal is "TRUE";
    attribute ASYNC_REG of rxt_s   : signal is "TRUE";

    -- TX gating
    signal tx_en_eff   : std_logic;
    signal tx_mid      : std_logic;
    signal g_ready     : std_logic;
    signal s_tready_i  : std_logic;
    signal tx_take     : std_logic;
    signal tx_mid_next : std_logic;
    signal tx_hold     : std_logic;
    signal s_tvalid_g  : std_logic;

    signal w_tdata     : std_logic_vector(63 downto 0);
    signal w_tkeep     : std_logic_vector(7 downto 0);
    signal w_tvalid    : std_logic;
    signal w_tlast     : std_logic;
    signal w_tuser     : std_logic;
    signal w_drop      : std_logic;
    signal w_tready    : std_logic;

    signal w_mid       : std_logic;
    signal tx_flush    : std_logic;
    signal txf_s_ready : std_logic;
    signal tx_dump     : std_logic;
    signal w_take      : std_logic;
    signal w_mid_next  : std_logic;
    signal tx_dumped   : std_logic;

    signal txf_ovf     : std_logic;
    signal txf_drop    : std_logic;
    signal txf_count   : std_logic_vector(TX_FIFO_ADDR_WIDTH downto 0);
    signal txf_s_data  : std_logic_vector(72 downto 0);
    signal txf_s_valid : std_logic;
    signal txf_m_data  : std_logic_vector(72 downto 0);
    signal txf_m_last  : std_logic;
    signal txf_m_valid : std_logic;
    signal txf_m_ready : std_logic;

    -- TX arbiter
    signal tx_fault    : std_logic;
    signal tx_paused   : std_logic;
    signal p_tdata     : std_logic_vector(63 downto 0);
    signal p_tkeep     : std_logic_vector(7 downto 0);
    signal p_tvalid    : std_logic;
    signal p_tlast     : std_logic;
    signal a_sel       : std_logic_vector(1 downto 0);
    signal a_mid       : std_logic;
    signal a_pick      : std_logic_vector(1 downto 0);
    signal a_cur       : std_logic_vector(1 downto 0);
    signal a_p         : std_logic;
    signal mac_valid   : std_logic;
    signal a_data      : std_logic_vector(72 downto 0);
    signal a_last      : std_logic;
    signal mac_ready   : std_logic;
    signal p_tready    : std_logic;
    signal tx_beat     : std_logic;
    signal f_start     : std_logic;
    signal f_wait      : std_logic;
    signal f_end       : std_logic;

    signal tx_underrun : std_logic;
    signal mac_txd     : std_logic_vector(63 downto 0);
    signal mac_txc     : std_logic_vector(7 downto 0);

    -- TX stats
    constant TX_LEN_W  : integer := max_int(7, TX_FIFO_ADDR_WIDTH + 4);
    signal tx_acc      : unsigned(TX_LEN_W-1 downto 0);
    signal tx_err_acc  : std_logic;
    signal txs_wr      : std_logic;
    signal txs_data    : std_logic_vector(TX_LEN_W downto 0);    -- {err, len}
    signal tx_len_n    : unsigned(TX_LEN_W-1 downto 0);
    signal txs_q       : std_logic_vector(TX_LEN_W downto 0);
    signal txs_empty   : std_logic;

    -- RX configuration
    signal rcfg_s1     : std_logic_vector(116 downto 0);
    signal rcfg_s2     : std_logic_vector(116 downto 0);
    attribute ASYNC_REG of rcfg_s1 : signal is "TRUE";
    attribute ASYNC_REG of rcfg_s2 : signal is "TRUE";
    signal r_csum      : std_logic;
    signal r_rx_en     : std_logic;
    signal r_promisc   : std_logic;
    signal r_jumbo     : std_logic;
    signal r_pass      : std_logic;
    signal r_hash      : std_logic_vector(63 downto 0);
    signal r_mac       : std_logic_vector(47 downto 0);

    signal mrx_tdata   : std_logic_vector(63 downto 0);
    signal mrx_tkeep   : std_logic_vector(7 downto 0);
    signal mrx_tvalid  : std_logic;
    signal mrx_tlast   : std_logic;
    signal mrx_tuser   : std_logic;
    signal st_done     : std_logic;
    signal st_fcs      : std_logic;
    signal st_ctl      : std_logic;
    signal st_over     : std_logic;
    signal st_under    : std_logic;
    signal st_bc       : std_logic;
    signal st_mc       : std_logic;
    signal st_len      : std_logic_vector(13 downto 0);

    signal drx_tdata   : std_logic_vector(63 downto 0);
    signal drx_tkeep   : std_logic_vector(7 downto 0);
    signal drx_tvalid  : std_logic;
    signal drx_tlast   : std_logic;
    signal drx_tuser   : std_logic;
    signal rx_csum_evt : std_logic;

    -- address filter
    signal r_mid       : std_logic;
    signal dst         : std_logic_vector(47 downto 0);
    signal dst_bc      : std_logic;
    signal dst_mc      : std_logic;
    signal hidx        : std_logic_vector(5 downto 0);
    signal mc_ok       : std_logic;
    signal accept      : std_logic;
    signal rx_drop     : std_logic;

    signal rxf_drop    : std_logic;
    signal rxf_ovf     : std_logic;
    signal rxf_count   : std_logic_vector(RX_FIFO_ADDR_WIDTH downto 0);
    signal rxf_s_data  : std_logic_vector(72 downto 0);
    signal rxf_m_data  : std_logic_vector(72 downto 0);
    signal rxf_m_last  : std_logic;
    signal rxf_m_valid : std_logic;
    signal rxf_m_ready : std_logic;

    -- RX output
    signal rx_omid     : std_logic;
    signal rx_held     : std_logic;
    signal rx_close    : std_logic;
    signal rx_hold_data : std_logic_vector(73 downto 0);
    signal rx_word     : std_logic_vector(73 downto 0);
    signal rx_abort    : std_logic;
    signal rx_save     : std_logic;
    signal rx_otake    : std_logic;
    signal m_tvalid_i  : std_logic;
    signal m_tlast_i   : std_logic;

    signal rxs_d       : std_logic_vector(19 downto 0);
    signal rxs_q       : std_logic_vector(19 downto 0);
    signal rxs_empty   : std_logic;

    -- PAUSE
    signal p_pending    : std_logic;
    signal p_cfg_err    : std_logic;
    signal p_active     : std_logic;
    signal p_paused_sts : std_logic;
    signal rx_pause_evt : std_logic;
    signal tx_pause_evt : std_logic;

    -- counters
    signal c_rx_drop, c_rx_disc, c_tx_unr, c_prx, c_ptx, c_csum : std_logic_vector(7 downto 0);
    signal p_rx_drop, p_rx_disc, p_tx_unr, p_prx, p_ptx, p_csum : std_logic_vector(7 downto 0);
    signal d_rx_drop, d_rx_disc, d_tx_unr, d_prx, d_ptx, d_csum : unsigned(7 downto 0);
    signal n_rx_drop, n_rx_disc, n_tx_unr, n_pause_rx, n_pause_tx, n_rx_csum : unsigned(31 downto 0);
    signal s_prx       : unsigned(32 downto 0);
    signal s_ptx       : unsigned(32 downto 0);

    signal n_tx_frames, n_tx_bytes, n_rx_frames, n_rx_bytes : unsigned(63 downto 0);
    signal n_tx_err, n_tx_drop, n_lock_loss, n_lf, n_rf : unsigned(31 downto 0);
    signal n_rx_fcs, n_rx_ctl, n_rx_over, n_rx_under, n_rx_bc, n_rx_mc : unsigned(31 downto 0);
    signal hi_latch    : std_logic_vector(31 downto 0);

    signal txs_v       : std_logic;
    signal rxs_v       : std_logic;
    signal rxs_good    : std_logic;

    -- AXI4-Lite
    signal bvalid_i    : std_logic;
    signal rvalid_i    : std_logic;
    signal aw_pending : std_logic;
    signal w_pending  : std_logic;
    signal awready_i  : std_logic;
    signal wready_i   : std_logic;
    signal wr_go       : std_logic;
    signal rd_go       : std_logic;
    signal wa          : std_logic_vector(7 downto 0);
    signal wdata       : std_logic_vector(31 downto 0);
    signal wstrb       : std_logic_vector(3 downto 0);
    signal ra          : std_logic_vector(7 downto 0);
    signal wd_mac_hi   : std_logic_vector(31 downto 0);
    signal wd_quanta   : std_logic_vector(31 downto 0);
    signal wd_refresh  : std_logic_vector(31 downto 0);
    signal wd_xoff     : std_logic_vector(31 downto 0);
    signal wd_xon      : std_logic_vector(31 downto 0);

begin

    cfg_ip_addr <= ip_addr;

    cfg_tx_en   <= ctrl(0);
    cfg_rx_en   <= ctrl(1);
    cfg_promisc <= ctrl(2);
    cfg_jumbo   <= ctrl(6);
    cfg_pass    <= ctrl(8);
    cfg_tx_csum <= ctrl(7);
    cfg_rx_csum <= ctrl(9);

    -- ---- status synchronizers
    process (clk, rst_n)
    begin
        if rst_n = '0' then
            lock_s  <= "00";
            hiber_s <= "00";
            lock_d  <= '0';
        elsif rising_edge(clk) then
            lock_s  <= lock_s(0) & pcs_block_lock;
            hiber_s <= hiber_s(0) & pcs_hi_ber;
            lock_d  <= lock_s(1);
        end if;
    end process;
    lock_lost <= lock_d and not lock_s(1);

    -- link fault code (eth_rs_10g, rx domain): decoded once it held for two
    -- cycles, so a code passing between none and remote is not miscounted.
    process (clk, rst_n)
    begin
        if rst_n = '0' then
            flt_s1 <= "00";
            flt_s2 <= "00";
            flt_s3 <= "00";
            flt_st <= "00";
            flt_d  <= "00";
        elsif rising_edge(clk) then
            flt_s1 <= rx_fault;
            flt_s2 <= flt_s1;
            flt_s3 <= flt_s2;
            if flt_s2 = flt_s3 then
                flt_st <= flt_s3;
            end if;
            flt_d <= flt_st;
        end if;
    end process;
    st_lf  <= bool2sl(flt_st = "01");
    st_rf  <= bool2sl(flt_st = "11");
    lf_new <= st_lf and bool2sl(flt_d /= "01");
    rf_new <= st_rf and bool2sl(flt_d /= "11");

    -- ---- crossing resets (see the Verilog header)
    txl_arst_n <= rst_n and xgmii_tx_rst_n;
    rxl_arst_n <= rst_n and xgmii_rx_rst_n;

    process (clk, txl_arst_n)
    begin
        if txl_arst_n = '0' then
            txa_c <= '0';
        elsif rising_edge(clk) then
            txa_c <= '1';
        end if;
    end process;

    process (clk, rxl_arst_n)
    begin
        if rxl_arst_n = '0' then
            rxa_c <= '0';
        elsif rising_edge(clk) then
            rxa_c <= '1';
        end if;
    end process;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            txa_s <= "00";
            rxa_s <= "000";
        elsif rising_edge(clk) then
            txa_s <= txa_s(0) & txa_c;
            rxa_s <= rxa_s(1 downto 0) & rxa_c;
        end if;
    end process;
    a_tx_rst_n <= txa_s(1);     -- TX crossing, clk side
    a_rx_rst_n <= rxa_s(2);     -- RX crossing, clk side
    -- Save the exposed RX beat using the second synchronizer stage,
    -- one edge before the third stage resets the FIFO.
    a_rx_fall  <= rxa_s(2) and not rxa_s(1);

    process (xgmii_tx_clk, a_tx_rst_n)
    begin
        if a_tx_rst_n = '0' then
            txt_s <= "000";
        elsif rising_edge(xgmii_tx_clk) then
            txt_s <= txt_s(1 downto 0) & '1';
        end if;
    end process;

    process (xgmii_rx_clk, a_rx_rst_n)
    begin
        if a_rx_rst_n = '0' then
            rxt_s <= "000";
        elsif rising_edge(xgmii_rx_clk) then
            rxt_s <= rxt_s(1 downto 0) & '1';
        end if;
    end process;
    t_tx_rst_n <= txt_s(2);     -- TX crossing, xgmii_tx_clk side
    t_rx_rst_n <= rxt_s(2);     -- RX crossing, xgmii_rx_clk side

    -- =========================================================================
    -- TX: gating, checksum inserter, frame FIFO, MAC
    -- =========================================================================
    tx_take     <= s_axis_tvalid and s_tready_i;
    tx_mid_next <= (not s_axis_tlast) when tx_take = '1' else tx_mid;
    tx_hold     <= s_axis_tvalid and tx_en_eff and not s_tready_i;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            tx_mid    <= '0';
            tx_en_eff <= bool2sl(TXRX_EN_AT_RESET /= 0);
        elsif rising_edge(clk) then
            tx_mid <= tx_mid_next;
            if tx_mid_next = '0' and tx_hold = '0' then
                tx_en_eff <= cfg_tx_en;
            end if;
        end if;
    end process;
    s_tready_i    <= tx_en_eff and g_ready;
    s_axis_tready <= s_tready_i;
    s_tvalid_g    <= s_axis_tvalid and tx_en_eff;

    g_tx_csum : if TX_CSUM_OFFLOAD /= 0 generate
        u_tx_csum : entity work.tx_csum_off64
            generic map (
                BUF_ADDR_WIDTH => TX_FIFO_ADDR_WIDTH
            )
            port map (
                clk           => clk,
                rst_n         => rst_n,
                enable        => cfg_tx_csum,
                s_axis_tdata  => s_axis_tdata,
                s_axis_tkeep  => s_axis_tkeep,
                s_axis_tvalid => s_tvalid_g,
                s_axis_tready => g_ready,
                s_axis_tlast  => s_axis_tlast,
                s_axis_tuser  => s_axis_tuser,
                m_axis_tdata  => w_tdata,
                m_axis_tkeep  => w_tkeep,
                m_axis_tvalid => w_tvalid,
                m_axis_tready => w_tready,
                m_axis_tlast  => w_tlast,
                m_axis_tuser  => w_tuser,
                m_drop        => w_drop
            );
    end generate;

    g_no_tx_csum : if TX_CSUM_OFFLOAD = 0 generate
        w_tdata  <= s_axis_tdata;
        w_tkeep  <= s_axis_tkeep;
        w_tvalid <= s_tvalid_g;
        w_tlast  <= s_axis_tlast;
        w_tuser  <= s_axis_tuser;
        w_drop   <= '0';
        g_ready  <= w_tready;
    end generate;

    -- While the TX crossing is in reset, and for the rest of a frame part-way
    -- written when it began (tx_flush), words are taken and thrown away.
    tx_dump    <= (not a_tx_rst_n) or tx_flush;
    w_take     <= w_tvalid and w_tready;
    w_mid_next <= (not w_tlast) when w_take = '1' else w_mid;
    tx_dumped  <= w_take and w_tlast and tx_dump;      -- one frame lost
    w_tready   <= tx_dump or txf_s_ready;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            w_mid    <= '0';
            tx_flush <= '0';
        elsif rising_edge(clk) then
            w_mid <= w_mid_next;
            if a_tx_rst_n = '0' then
                tx_flush <= w_mid_next;
            elsif w_take = '1' and w_tlast = '1' then
                tx_flush <= '0';
            end if;
        end if;
    end process;

    txf_s_data  <= w_tuser & w_tkeep & w_tdata;
    txf_s_valid <= w_tvalid and not tx_dump;

    u_tx_fifo : entity work.axis_async_frame_fifo
        generic map (
            DATA_WIDTH     => 73,
            ADDR_WIDTH     => TX_FIFO_ADDR_WIDTH,
            DROP_WHEN_FULL => 0
        )
        port map (
            wr_clk            => clk,
            wr_rst_n          => a_tx_rst_n,
            s_data            => txf_s_data,
            s_last            => w_tlast,
            s_drop            => w_drop,
            s_valid           => txf_s_valid,
            s_ready           => txf_s_ready,
            wr_frame_ok       => open,
            wr_frame_drop     => txf_drop,
            wr_frame_overflow => txf_ovf,
            wr_count          => txf_count,
            rd_clk            => xgmii_tx_clk,
            rd_rst_n          => t_tx_rst_n,
            m_data            => txf_m_data,
            m_last            => txf_m_last,
            m_valid           => txf_m_valid,
            m_ready           => txf_m_ready
        );

    -- TX arbiter: PAUSE frames from eth_pause_10g and data frames from the
    -- TX FIFO take turns at the MAC, a whole frame at a time.
    a_pick <= SEL_PAUSE when (p_tvalid = '1' and tx_fault = '0') else
              SEL_DATA  when (txf_m_valid = '1' and tx_fault = '0' and tx_paused = '0') else
              SEL_NONE;
    a_cur  <= a_sel when a_sel /= SEL_NONE else a_pick;
    a_p    <= bool2sl(a_cur = SEL_PAUSE);
    mac_valid <= p_tvalid when a_p = '1' else (bool2sl(a_cur = SEL_DATA) and txf_m_valid);
    a_data <= ('0' & p_tkeep & p_tdata) when a_p = '1' else txf_m_data;
    a_last <= p_tlast when a_p = '1' else txf_m_last;
    txf_m_ready <= mac_ready and bool2sl(a_cur = SEL_DATA);
    p_tready    <= mac_ready and a_p;
    tx_beat     <= mac_valid and mac_ready;
    f_start     <= tx_beat and not a_mid;
    f_wait      <= mac_valid and (not mac_ready) and (not a_mid);

    process (xgmii_tx_clk, t_tx_rst_n)
    begin
        if t_tx_rst_n = '0' then
            a_sel <= SEL_NONE;
            a_mid <= '0';
        elsif rising_edge(xgmii_tx_clk) then
            if tx_beat = '1' and a_last = '1' then
                a_sel <= SEL_NONE;
            else
                a_sel <= a_cur;
            end if;
            if tx_beat = '1' then
                a_mid <= not a_last;
            end if;
        end if;
    end process;

    u_mac_tx : entity work.eth_mac_10g_tx
        port map (
            clk           => xgmii_tx_clk,
            rst_n         => t_tx_rst_n,
            ce            => xgmii_tx_ready,
            s_axis_tdata  => a_data(63 downto 0),
            s_axis_tkeep  => a_data(71 downto 64),
            s_axis_tvalid => mac_valid,
            s_axis_tlast  => a_last,
            s_axis_tuser  => a_data(72),
            s_axis_tready => mac_ready,
            xgmii_txd     => mac_txd,
            xgmii_txc     => mac_txc,
            stat_tx_frame => f_end,
            stat_underrun => tx_underrun
        );

    u_rs : entity work.eth_rs_10g
        port map (
            rx_clk   => xgmii_rx_clk,
            rx_rst_n => t_rx_rst_n,
            rxd      => xgmii_rxd,
            rxc      => xgmii_rxc,
            rx_valid => xgmii_rx_valid,
            rx_fault => rx_fault,
            tx_clk   => xgmii_tx_clk,
            tx_rst_n => t_tx_rst_n,
            tx_ce    => xgmii_tx_ready,
            mac_txd  => mac_txd,
            mac_txc  => mac_txc,
            txd      => xgmii_txd,
            txc      => xgmii_txc,
            tx_fault => tx_fault
        );

    -- TX per-frame stats, counted as the MAC takes the words: length on the
    -- wire (padded to 60, plus the FCS) and whether the FCS was bad on purpose
    tx_len_n <= tx_acc + resize(ones8(a_data(71 downto 64)), TX_LEN_W);

    process (xgmii_tx_clk, t_tx_rst_n)
    begin
        if t_tx_rst_n = '0' then
            tx_acc     <= (others => '0');
            tx_err_acc <= '0';
            txs_wr     <= '0';
            txs_data   <= (others => '0');
        elsif rising_edge(xgmii_tx_clk) then
            txs_wr <= '0';
            if tx_beat = '1' then
                if a_last = '1' then
                    tx_acc     <= (others => '0');
                    tx_err_acc <= '0';
                    txs_wr     <= '1';
                    if tx_len_n < 60 then
                        txs_data <= (tx_err_acc or a_data(72)) &
                                    std_logic_vector(to_unsigned(64, TX_LEN_W));
                    else
                        txs_data <= (tx_err_acc or a_data(72)) &
                                    std_logic_vector(tx_len_n + 4);
                    end if;
                else
                    tx_acc     <= tx_len_n;
                    tx_err_acc <= tx_err_acc or a_data(72);
                end if;
            end if;
        end if;
    end process;

    u_tx_stat : entity work.async_fifo
        generic map (DATA_WIDTH => TX_LEN_W+1, ADDR_WIDTH => 4, RAM_STYLE => "DISTRIBUTED")
        port map (
            wr_clk => xgmii_tx_clk, wr_rst_n => t_tx_rst_n,
            wr_data => txs_data, wr_en => txs_wr, wr_full => open,
            rd_clk => clk, rd_rst_n => a_tx_rst_n,
            rd_data => txs_q, rd_en => '1', rd_empty => txs_empty,
            wr_data_count => open
        );

    -- =========================================================================
    -- RX: MAC, filter, frame FIFO
    -- =========================================================================
    -- configuration into the RX domain (quasi-static, see the Verilog header)
    process (xgmii_rx_clk, t_rx_rst_n)
    begin
        if t_rx_rst_n = '0' then
            rcfg_s1 <= (others => '0');
            rcfg_s2 <= (others => '0');
        elsif rising_edge(xgmii_rx_clk) then
            rcfg_s1 <= cfg_rx_csum & cfg_rx_en & cfg_promisc & cfg_jumbo & cfg_pass &
                       mc_hash & mac_addr;
            rcfg_s2 <= rcfg_s1;
        end if;
    end process;
    r_csum    <= rcfg_s2(116);
    r_rx_en   <= rcfg_s2(115);
    r_promisc <= rcfg_s2(114);
    r_jumbo   <= rcfg_s2(113);
    r_pass    <= rcfg_s2(112);
    r_hash    <= rcfg_s2(111 downto 48);
    r_mac     <= rcfg_s2(47 downto 0);

    u_mac_rx : entity work.eth_mac_10g_rx
        generic map (
            MAX_FRAME_STD   => 1518,
            MAX_FRAME_JUMBO => MAX_FRAME_JUMBO
        )
        port map (
            clk                => xgmii_rx_clk,
            rst_n              => t_rx_rst_n,
            xgmii_rxd          => xgmii_rxd,
            xgmii_rxc          => xgmii_rxc,
            xgmii_rx_valid     => xgmii_rx_valid,
            jumbo_en           => r_jumbo,
            m_axis_tdata       => mrx_tdata,
            m_axis_tkeep       => mrx_tkeep,
            m_axis_tvalid      => mrx_tvalid,
            m_axis_tlast       => mrx_tlast,
            m_axis_tuser       => mrx_tuser,
            stat_done          => st_done,
            stat_len           => st_len,
            stat_err_fcs       => st_fcs,
            stat_err_ctl       => st_ctl,
            stat_err_oversize  => st_over,
            stat_err_undersize => st_under,
            stat_is_bcast      => st_bc,
            stat_is_mcast      => st_mc
        );

    -- checksum check: drx is mrx with tuser also set on the last beat of a
    -- frame whose checksums are wrong (with RX_CSUM_OFFLOAD=0, mrx itself)
    g_rx_csum : if RX_CSUM_OFFLOAD /= 0 generate
        -- The result comes LATENCY (6) cycles after the frame's last beat,
        -- registered here as ck_bad; the stream is delayed 7 cycles to meet
        -- it with that beat.
        constant DL : integer := 7;
        constant DW : integer := 74;   -- {tuser, tlast, tkeep, tdata}
        signal ck_mid   : std_logic;
        signal ck_en_f  : std_logic;
        signal ck_en    : std_logic_vector(0 downto 0);
        signal c_v      : std_logic;
        signal c_ip4    : std_logic;
        signal c_l4_ok  : std_logic;
        signal c_l4_udp : std_logic;
        signal c_tag    : std_logic_vector(0 downto 0);
        signal c_ip_sum : std_logic_vector(15 downto 0);
        signal c_l4_sum : std_logic_vector(15 downto 0);
        signal c_l4_fld : std_logic_vector(15 downto 0);
        signal ip_bad   : std_logic;
        signal l4_bad   : std_logic;
        signal ck_bad   : std_logic;
        signal dl_v     : std_logic_vector(DL-1 downto 0);
        signal dl_d     : std_logic_vector(DL*DW-1 downto 0);   -- no reset: shift registers
        signal dl_q     : std_logic_vector(DW-1 downto 0);
    begin
        -- CTRL[9], taken with a frame's first beat, rides as the tag
        ck_en(0) <= ck_en_f when ck_mid = '1' else r_csum;

        process (xgmii_rx_clk, t_rx_rst_n)
        begin
            if t_rx_rst_n = '0' then
                ck_mid  <= '0';
                ck_en_f <= '0';
            elsif rising_edge(xgmii_rx_clk) then
                if mrx_tvalid = '1' then
                    if ck_mid = '0' then
                        ck_en_f <= r_csum;
                    end if;
                    ck_mid <= not mrx_tlast;
                end if;
            end if;
        end process;

        u_rx_csum : entity work.csum_calc64
            generic map (TAG_W => 1)
            port map (
                clk          => xgmii_rx_clk,
                rst_n        => t_rx_rst_n,
                zero_fields  => '0',
                in_valid     => mrx_tvalid,
                in_data      => mrx_tdata,
                in_keep      => mrx_tkeep,
                in_last      => mrx_tlast,
                in_tag       => ck_en,
                res_valid    => c_v,
                res_tag      => c_tag,
                res_done     => open,
                res_ip4      => c_ip4,
                res_ip_sum   => c_ip_sum,
                res_ip_pos   => open,
                res_l4_ok    => c_l4_ok,
                res_l4_udp   => c_l4_udp,
                res_l4_sum   => c_l4_sum,
                res_l4_pos   => open,
                res_l4_field => c_l4_fld
            );
        ip_bad <= c_ip4 and bool2sl(c_ip_sum /= x"FFFF");
        l4_bad <= c_l4_ok and not (c_l4_udp and bool2sl(c_l4_fld = x"0000")) and
                  bool2sl(c_l4_sum /= x"FFFF");

        process (xgmii_rx_clk, t_rx_rst_n)
        begin
            if t_rx_rst_n = '0' then
                ck_bad <= '0';
                dl_v   <= (others => '0');
            elsif rising_edge(xgmii_rx_clk) then
                ck_bad <= c_v and c_tag(0) and (ip_bad or l4_bad);
                dl_v   <= dl_v(DL-2 downto 0) & mrx_tvalid;
            end if;
        end process;

        process (xgmii_rx_clk)
        begin
            if rising_edge(xgmii_rx_clk) then
                dl_d <= dl_d((DL-1)*DW-1 downto 0) &
                        mrx_tuser & mrx_tlast & mrx_tkeep & mrx_tdata;
            end if;
        end process;

        dl_q        <= dl_d(DL*DW-1 downto (DL-1)*DW);
        drx_tvalid  <= dl_v(DL-1);
        drx_tdata   <= dl_q(63 downto 0);
        drx_tkeep   <= dl_q(71 downto 64);
        drx_tlast   <= dl_q(72);
        drx_tuser   <= dl_q(73) or (dl_q(72) and ck_bad);
        rx_csum_evt <= dl_v(DL-1) and dl_q(72) and ck_bad and not dl_q(73);
    end generate;

    g_no_rx_csum : if RX_CSUM_OFFLOAD = 0 generate
        drx_tdata   <= mrx_tdata;
        drx_tkeep   <= mrx_tkeep;
        drx_tvalid  <= mrx_tvalid;
        drx_tlast   <= mrx_tlast;
        drx_tuser   <= mrx_tuser;
        rx_csum_evt <= '0';
    end generate;

    -- address filter on the first beat (bytes 0..5 = destination address)
    dst    <= drx_tdata(7 downto 0)   & drx_tdata(15 downto 8)  & drx_tdata(23 downto 16) &
              drx_tdata(31 downto 24) & drx_tdata(39 downto 32) & drx_tdata(47 downto 40);
    dst_bc <= bool2sl(dst = x"FFFFFFFFFFFF");
    dst_mc <= dst(40) and not dst_bc;
    hidx   <= dst(5 downto 0)   xor dst(11 downto 6)  xor dst(17 downto 12) xor
              dst(23 downto 18) xor dst(29 downto 24) xor dst(35 downto 30) xor
              dst(41 downto 36) xor dst(47 downto 42);
    mc_ok  <= '1' when MCAST_HASH_FILTER = 0 else r_hash(to_integer(unsigned(hidx)));
    accept <= r_rx_en and (r_pass or r_promisc or bool2sl(dst = r_mac) or
                           dst_bc or (dst_mc and mc_ok));
    rx_drop <= ((not r_mid) and (not accept)) or
               (drx_tlast and drx_tuser and not r_pass);

    process (xgmii_rx_clk, t_rx_rst_n)
    begin
        if t_rx_rst_n = '0' then
            r_mid <= '0';
        elsif rising_edge(xgmii_rx_clk) then
            if drx_tvalid = '1' then
                r_mid <= not drx_tlast;
            end if;
        end if;
    end process;

    rxf_s_data <= drx_tuser & drx_tkeep & drx_tdata;

    u_rx_fifo : entity work.axis_async_frame_fifo
        generic map (
            DATA_WIDTH     => 73,
            ADDR_WIDTH     => RX_FIFO_ADDR_WIDTH,
            DROP_WHEN_FULL => 1
        )
        port map (
            wr_clk            => xgmii_rx_clk,
            wr_rst_n          => t_rx_rst_n,
            s_data            => rxf_s_data,
            s_last            => drx_tlast,
            s_drop            => rx_drop,
            s_valid           => drx_tvalid,
            s_ready           => open,
            wr_frame_ok       => open,
            wr_frame_drop     => rxf_drop,
            wr_frame_overflow => rxf_ovf,
            wr_count          => rxf_count,
            rd_clk            => clk,
            rd_rst_n          => a_rx_rst_n,
            m_data            => rxf_m_data,
            m_last            => rxf_m_last,
            m_valid           => rxf_m_valid,
            m_ready           => rxf_m_ready
        );

    -- RX output: keep a stalled beat when the crossing resets, then mark
    -- the end of an interrupted frame (see the Verilog header).
    rx_word       <= rx_hold_data when rx_held = '1' else
                     "11" & x"01" & x"0000000000000000" when rx_close = '1' else
                     rxf_m_last & rxf_m_data;
    rx_abort      <= a_rx_fall and not rx_held and not rx_close;
    rx_save       <= rx_abort and rxf_m_valid and not m_axis_tready;
    rx_otake      <= m_tvalid_i and m_axis_tready;
    m_tvalid_i    <= rx_held or rx_close or rxf_m_valid;
    m_tlast_i     <= rx_word(73);
    m_axis_tvalid <= m_tvalid_i;
    m_axis_tlast  <= m_tlast_i;
    m_axis_tuser  <= rx_word(72);
    m_axis_tkeep  <= rx_word(71 downto 64);
    m_axis_tdata  <= rx_word(63 downto 0);
    rxf_m_ready   <= m_axis_tready and not rx_held and not rx_close;

    process (clk)
    begin
        if rising_edge(clk) then
            if rx_save = '1' then
                rx_hold_data <= rxf_m_last & rxf_m_data;
            end if;
        end if;
    end process;

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            rx_omid  <= '0';
            rx_held  <= '0';
            rx_close <= '0';
        elsif rising_edge(clk) then
            if rx_otake = '1' then
                rx_omid <= not m_tlast_i;
            end if;
            if rx_save = '1' then
                rx_held <= '1';
            elsif rx_otake = '1' then
                rx_held <= '0';
            end if;
            if rx_abort = '1' then
                if rx_save = '1' or rx_otake = '1' then
                    rx_close <= not m_tlast_i;
                else
                    rx_close <= rx_omid;
                end if;
            elsif rx_close = '1' and rx_held = '0' and rx_otake = '1' then
                rx_close <= '0';
            end if;
        end if;
    end process;

    -- RX per-frame stats from the MAC, carried to clk
    rxs_d <= st_mc & st_bc & st_under & st_over & st_ctl & st_fcs & st_len;

    u_rx_stat : entity work.async_fifo
        generic map (DATA_WIDTH => 20, ADDR_WIDTH => 4, RAM_STYLE => "DISTRIBUTED")
        port map (
            wr_clk => xgmii_rx_clk, wr_rst_n => t_rx_rst_n,
            wr_data => rxs_d, wr_en => st_done, wr_full => open,
            rd_clk => clk, rd_rst_n => a_rx_rst_n,
            rd_data => rxs_q, rd_en => '1', rd_empty => rxs_empty,
            wr_data_count => open
        );

    -- =========================================================================
    -- PAUSE
    -- =========================================================================
    u_pause : entity work.eth_pause_10g
        generic map (
            LEVEL_W   => RX_FIFO_ADDR_WIDTH + 1,
            LEVEL_MAX => to_integer(RXF_BYTES - 8)      -- reached one word before full
        )
        port map (
            clk              => clk,
            c_rst_n          => rst_n,
            c_tx_rst_n       => a_tx_rst_n,
            cfg_tx_send      => p_send,
            cfg_quanta       => p_quanta,
            cfg_rx_en        => p_rx_en,
            cfg_auto_en      => p_auto_en,
            cfg_auto_xoff    => p_xoff,
            cfg_auto_xon     => p_xon,
            cfg_auto_refresh => p_refresh,
            our_mac          => mac_addr,
            tx_pending       => p_pending,
            auto_cfg_err     => p_cfg_err,
            auto_active      => p_active,
            paused_sts       => p_paused_sts,
            rx_clk           => xgmii_rx_clk,
            rx_rst_n         => t_rx_rst_n,
            rx_tdata         => mrx_tdata,
            rx_tvalid        => mrx_tvalid,
            rx_tlast         => mrx_tlast,
            rx_tuser         => mrx_tuser,
            rx_level         => rxf_count,
            rx_pause_evt     => rx_pause_evt,
            tx_clk           => xgmii_tx_clk,
            tx_rst_n         => t_tx_rst_n,
            tx_ce            => xgmii_tx_ready,
            f_start          => f_start,
            f_wait           => f_wait,
            f_end            => f_end,
            tx_paused        => tx_paused,
            p_tdata          => p_tdata,
            p_tkeep          => p_tkeep,
            p_tvalid         => p_tvalid,
            p_tready         => p_tready,
            p_tlast          => p_tlast,
            tx_pause_evt     => tx_pause_evt
        );

    -- =========================================================================
    -- Counters (clk)
    -- =========================================================================
    u_cnt_csum : entity work.cdc_event_count
        generic map (WIDTH => 8)
        port map (src_clk => xgmii_rx_clk, src_rst_n => t_rx_rst_n, inc => rx_csum_evt,
                  dst_clk => clk, dst_rst_n => a_rx_rst_n, count => c_csum);
    u_cnt_pause_rx : entity work.cdc_event_count
        generic map (WIDTH => 8)
        port map (src_clk => xgmii_rx_clk, src_rst_n => t_rx_rst_n, inc => rx_pause_evt,
                  dst_clk => clk, dst_rst_n => a_rx_rst_n, count => c_prx);
    u_cnt_pause_tx : entity work.cdc_event_count
        generic map (WIDTH => 8)
        port map (src_clk => xgmii_tx_clk, src_rst_n => t_tx_rst_n, inc => tx_pause_evt,
                  dst_clk => clk, dst_rst_n => a_tx_rst_n, count => c_ptx);
    u_cnt_rx_drop : entity work.cdc_event_count
        generic map (WIDTH => 8)
        port map (src_clk => xgmii_rx_clk, src_rst_n => t_rx_rst_n, inc => rxf_ovf,
                  dst_clk => clk, dst_rst_n => a_rx_rst_n, count => c_rx_drop);
    u_cnt_rx_disc : entity work.cdc_event_count
        generic map (WIDTH => 8)
        port map (src_clk => xgmii_rx_clk, src_rst_n => t_rx_rst_n, inc => rxf_drop,
                  dst_clk => clk, dst_rst_n => a_rx_rst_n, count => c_rx_disc);
    u_cnt_tx_unr : entity work.cdc_event_count
        generic map (WIDTH => 8)
        port map (src_clk => xgmii_tx_clk, src_rst_n => t_tx_rst_n, inc => tx_underrun,
                  dst_clk => clk, dst_rst_n => a_tx_rst_n, count => c_tx_unr);

    process (clk, a_rx_rst_n)
    begin
        if a_rx_rst_n = '0' then
            p_rx_drop <= (others => '0');
            p_rx_disc <= (others => '0');
        elsif rising_edge(clk) then
            p_rx_drop <= c_rx_drop;
            p_rx_disc <= c_rx_disc;
        end if;
    end process;

    process (clk, a_rx_rst_n)
    begin
        if a_rx_rst_n = '0' then
            p_prx <= (others => '0');
        elsif rising_edge(clk) then
            p_prx <= c_prx;
        end if;
    end process;

    process (clk, a_rx_rst_n)
    begin
        if a_rx_rst_n = '0' then
            p_csum <= (others => '0');
        elsif rising_edge(clk) then
            p_csum <= c_csum;
        end if;
    end process;

    process (clk, a_tx_rst_n)
    begin
        if a_tx_rst_n = '0' then
            p_tx_unr <= (others => '0');
            p_ptx    <= (others => '0');
        elsif rising_edge(clk) then
            p_tx_unr <= c_tx_unr;
            p_ptx    <= c_ptx;
        end if;
    end process;

    d_rx_drop <= unsigned(c_rx_drop) - unsigned(p_rx_drop);
    d_rx_disc <= unsigned(c_rx_disc) - unsigned(p_rx_disc);
    d_tx_unr  <= unsigned(c_tx_unr)  - unsigned(p_tx_unr);
    d_prx     <= unsigned(c_prx) - unsigned(p_prx);
    d_ptx     <= unsigned(c_ptx) - unsigned(p_ptx);
    d_csum    <= unsigned(c_csum) - unsigned(p_csum);
    s_prx     <= resize(n_pause_rx, 33) + resize(d_prx, 33);
    s_ptx     <= resize(n_pause_tx, 33) + resize(d_ptx, 33);

    txs_v    <= not txs_empty;
    rxs_v    <= not rxs_empty;
    rxs_good <= bool2sl(rxs_q(17 downto 14) = "0000");

    -- =========================================================================
    -- AXI4-Lite
    -- =========================================================================
    wr_go         <= aw_pending and w_pending;
    awready_i     <= not aw_pending and not bvalid_i;
    wready_i      <= not w_pending and not bvalid_i;
    s_axi_awready <= awready_i;
    s_axi_wready  <= wready_i;
    s_axi_bresp   <= "00";
    s_axi_arready <= not rvalid_i;
    s_axi_rresp   <= "00";
    s_axi_bvalid  <= bvalid_i;
    s_axi_rvalid  <= rvalid_i;
    rd_go         <= s_axi_arvalid and not rvalid_i;
    ra            <= s_axi_araddr(7 downto 2) & "00";

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            aw_pending <= '0';
            w_pending  <= '0';
            wa         <= (others => '0');
            wdata      <= (others => '0');
            wstrb      <= (others => '0');
        elsif rising_edge(clk) then
            if wr_go = '1' then
                aw_pending <= '0';
                w_pending  <= '0';
            else
                if s_axi_awvalid = '1' and awready_i = '1' then
                    aw_pending <= '1';
                    wa         <= s_axi_awaddr(7 downto 2) & "00";
                end if;
                if s_axi_wvalid = '1' and wready_i = '1' then
                    w_pending <= '1';
                    wdata     <= s_axi_wdata;
                    wstrb     <= s_axi_wstrb;
                end if;
            end if;
        end if;
    end process;

    wd_mac_hi  <= wmask(x"0000" & mac_addr(47 downto 32), wdata, wstrb);
    wd_quanta  <= wmask(x"0000" & p_quanta,  wdata, wstrb);
    wd_refresh <= wmask(x"0000" & p_refresh, wdata, wstrb);
    wd_xoff    <= wmask(x"000" & p_xoff,     wdata, wstrb);
    wd_xon     <= wmask(x"000" & p_xon,      wdata, wstrb);

    process (clk, rst_n)
    begin
        if rst_n = '0' then
            ctrl        <= CTRL_RST;
            mac_addr    <= MAC_ADDR_AT_RESET;
            mc_hash     <= (others => '0');
            scratch     <= (others => '0');
            ip_addr     <= IP_ADDR_AT_RESET;
            p_rx_en     <= '0';
            p_auto_en   <= '0';
            p_send      <= '0';
            p_quanta    <= (others => '0');
            p_refresh   <= (others => '0');
            p_xoff      <= std_logic_vector(shift_right(RXF_BYTES, 1));
            p_xon       <= std_logic_vector(shift_right(RXF_BYTES, 2));
            n_pause_rx  <= (others => '0');
            n_pause_tx  <= (others => '0');
            bvalid_i    <= '0';
            rvalid_i    <= '0';
            s_axi_rdata <= (others => '0');
            hi_latch    <= (others => '0');
            n_rx_drop   <= (others => '0');
            n_rx_disc   <= (others => '0');
            n_tx_unr    <= (others => '0');
            n_rx_csum   <= (others => '0');
            n_tx_frames <= (others => '0'); n_tx_bytes <= (others => '0');
            n_rx_frames <= (others => '0'); n_rx_bytes <= (others => '0');
            n_tx_err    <= (others => '0'); n_tx_drop  <= (others => '0');
            n_lock_loss <= (others => '0');
            n_lf        <= (others => '0'); n_rf       <= (others => '0');
            n_rx_fcs    <= (others => '0'); n_rx_ctl   <= (others => '0');
            n_rx_over   <= (others => '0');
            n_rx_under  <= (others => '0'); n_rx_bc    <= (others => '0');
            n_rx_mc     <= (others => '0');
        elsif rising_edge(clk) then
            -- ---- counting
            if txs_v = '1' then
                if txs_q(TX_LEN_W) = '1' then
                    n_tx_err <= n_tx_err + 1;
                else
                    n_tx_frames <= n_tx_frames + 1;
                    n_tx_bytes  <= n_tx_bytes + resize(unsigned(txs_q(TX_LEN_W-1 downto 0)), 64);
                end if;
            end if;
            if rxs_v = '1' then
                if rxs_good = '1' then
                    n_rx_frames <= n_rx_frames + 1;
                    n_rx_bytes  <= n_rx_bytes + resize(unsigned(rxs_q(13 downto 0)), 64);
                    if rxs_q(18) = '1' then n_rx_bc <= n_rx_bc + 1; end if;
                    if rxs_q(19) = '1' then n_rx_mc <= n_rx_mc + 1; end if;
                end if;
                if rxs_q(14) = '1' then n_rx_fcs   <= n_rx_fcs + 1;   end if;
                if rxs_q(15) = '1' then n_rx_ctl   <= n_rx_ctl + 1;   end if;
                if rxs_q(16) = '1' then n_rx_over  <= n_rx_over + 1;  end if;
                if rxs_q(17) = '1' then n_rx_under <= n_rx_under + 1; end if;
            end if;
            n_rx_drop <= n_rx_drop + resize(d_rx_drop, 32);
            n_rx_disc <= n_rx_disc + resize(d_rx_disc, 32);
            n_tx_unr  <= n_tx_unr  + resize(d_tx_unr, 32);
            n_rx_csum <= n_rx_csum + resize(d_csum, 32);
            n_tx_drop <= n_tx_drop + resize(unsigned'('0' & txf_ovf), 32) +
                         resize(unsigned'('0' & txf_drop), 32) +
                         resize(unsigned'('0' & tx_dumped), 32);
            if lock_lost = '1' then n_lock_loss <= n_lock_loss + 1; end if;
            if lf_new = '1' then n_lf <= n_lf + 1; end if;
            if rf_new = '1' then n_rf <= n_rf + 1; end if;
            if s_prx(32) = '1' then
                n_pause_rx <= (others => '1');
            else
                n_pause_rx <= s_prx(31 downto 0);
            end if;
            if s_ptx(32) = '1' then
                n_pause_tx <= (others => '1');
            else
                n_pause_tx <= s_ptx(31 downto 0);
            end if;
            p_send <= '0';

            -- ---- writes; a write to a counter clears it (and wins over a
            -- count in the same cycle)
            if wr_go = '1' then
                bvalid_i <= '1';
                case wa is
                    when x"04" => ctrl <= wmask(ctrl, wdata, wstrb);
                    when x"0C" => mac_addr(31 downto 0) <= wmask(mac_addr(31 downto 0), wdata, wstrb);
                    when x"10" => mac_addr(47 downto 32) <= wd_mac_hi(15 downto 0);
                    when x"3C" => scratch <= wmask(scratch, wdata, wstrb);
                    when x"40" => ip_addr <= wmask(ip_addr, wdata, wstrb);
                    when x"44" =>
                        if MCAST_HASH_FILTER /= 0 then
                            mc_hash(31 downto 0) <= wmask(mc_hash(31 downto 0), wdata, wstrb);
                        else
                            -- no filter: stays zero (an assignment, so that
                            -- synthesis sees a flop, not a latch)
                            mc_hash(31 downto 0) <= (others => '0');
                        end if;
                    when x"48" =>
                        if MCAST_HASH_FILTER /= 0 then
                            mc_hash(63 downto 32) <= wmask(mc_hash(63 downto 32), wdata, wstrb);
                        else
                            -- no filter: stays zero (an assignment, so that
                            -- synthesis sees a flop, not a latch)
                            mc_hash(63 downto 32) <= (others => '0');
                        end if;
                    when x"84" =>
                        if wstrb(0) = '1' then
                            p_send    <= wdata(0);
                            p_rx_en   <= wdata(1);
                            p_auto_en <= wdata(2);
                        end if;
                    when x"88" => p_quanta <= wd_quanta(15 downto 0);
                    when x"8C" | x"90" =>
                        n_pause_rx <= (others => '0');
                        n_pause_tx <= (others => '0');
                    when x"9C" => p_xoff    <= wd_xoff(19 downto 0);
                    when x"A0" => p_xon     <= wd_xon(19 downto 0);
                    when x"A4" => p_refresh <= wd_refresh(15 downto 0);
                    when x"B0" | x"B4" => n_tx_frames <= (others => '0');
                    when x"B8" | x"BC" => n_tx_bytes  <= (others => '0');
                    when x"C0" | x"C4" => n_rx_frames <= (others => '0');
                    when x"C8" | x"CC" => n_rx_bytes  <= (others => '0');
                    when x"D0" => n_rx_fcs    <= (others => '0');
                    when x"D4" => n_rx_ctl    <= (others => '0');
                    when x"D8" => n_rx_over   <= (others => '0');
                    when x"DC" => n_rx_under  <= (others => '0');
                    when x"E0" => n_rx_bc     <= (others => '0');
                    when x"E4" => n_rx_mc     <= (others => '0');
                    when x"E8" => n_rx_drop   <= (others => '0');
                    when x"EC" => n_rx_disc   <= (others => '0');
                    when x"F0" => n_tx_unr    <= (others => '0');
                    when x"F4" => n_tx_drop   <= (others => '0');
                    when x"80" => n_rx_csum   <= (others => '0');
                    when x"F8" => n_tx_err    <= (others => '0');
                    when x"FC" => n_lock_loss <= (others => '0');
                    when x"A8" => n_lf        <= (others => '0');
                    when x"AC" => n_rf        <= (others => '0');
                    when others => null;
                end case;
            elsif bvalid_i = '1' and s_axi_bready = '1' then
                bvalid_i <= '0';
            end if;

            -- ---- reads
            if rd_go = '1' then
                rvalid_i <= '1';
                case ra is
                    when x"00" => s_axi_rdata <= EMZ_VERSION_MAJOR & EMZ_VERSION_MINOR & EMZ_VERSION_ID;
                    when x"04" => s_axi_rdata <= ctrl;
                    when x"08" => s_axi_rdata <= "00000000000000000000000000" & p_paused_sts &
                                                 st_rf & st_lf & bool2sl(unsigned(txf_count) /= 0) &
                                                 hiber_s(1) & lock_s(1);
                    when x"0C" => s_axi_rdata <= mac_addr(31 downto 0);
                    when x"10" => s_axi_rdata <= x"0000" & mac_addr(47 downto 32);
                    when x"3C" => s_axi_rdata <= scratch;
                    when x"40" => s_axi_rdata <= ip_addr;
                    when x"44" => s_axi_rdata <= mc_hash(31 downto 0);
                    when x"48" => s_axi_rdata <= mc_hash(63 downto 32);
                    when x"84" => s_axi_rdata <= "00000000000000000000000000" & p_pending &
                                                 p_cfg_err & p_active & p_auto_en & p_rx_en & '0';
                    when x"88" => s_axi_rdata <= x"0000" & p_quanta;
                    when x"8C" => s_axi_rdata <= std_logic_vector(n_pause_rx);
                    when x"90" => s_axi_rdata <= std_logic_vector(n_pause_tx);
                    when x"9C" => s_axi_rdata <= x"000" & p_xoff;
                    when x"A0" => s_axi_rdata <= x"000" & p_xon;
                    when x"A4" => s_axi_rdata <= x"0000" & p_refresh;
                    when x"98" => s_axi_rdata <= CAPS;
                    when x"B0" =>
                        s_axi_rdata <= std_logic_vector(n_tx_frames(31 downto 0));
                        hi_latch    <= std_logic_vector(n_tx_frames(63 downto 32));
                    when x"B8" =>
                        s_axi_rdata <= std_logic_vector(n_tx_bytes(31 downto 0));
                        hi_latch    <= std_logic_vector(n_tx_bytes(63 downto 32));
                    when x"C0" =>
                        s_axi_rdata <= std_logic_vector(n_rx_frames(31 downto 0));
                        hi_latch    <= std_logic_vector(n_rx_frames(63 downto 32));
                    when x"C8" =>
                        s_axi_rdata <= std_logic_vector(n_rx_bytes(31 downto 0));
                        hi_latch    <= std_logic_vector(n_rx_bytes(63 downto 32));
                    when x"B4" | x"BC" | x"C4" | x"CC" => s_axi_rdata <= hi_latch;
                    when x"D0" => s_axi_rdata <= std_logic_vector(n_rx_fcs);
                    when x"D4" => s_axi_rdata <= std_logic_vector(n_rx_ctl);
                    when x"D8" => s_axi_rdata <= std_logic_vector(n_rx_over);
                    when x"DC" => s_axi_rdata <= std_logic_vector(n_rx_under);
                    when x"E0" => s_axi_rdata <= std_logic_vector(n_rx_bc);
                    when x"E4" => s_axi_rdata <= std_logic_vector(n_rx_mc);
                    when x"E8" => s_axi_rdata <= std_logic_vector(n_rx_drop);
                    when x"EC" => s_axi_rdata <= std_logic_vector(n_rx_disc);
                    when x"F0" => s_axi_rdata <= std_logic_vector(n_tx_unr);
                    when x"F4" => s_axi_rdata <= std_logic_vector(n_tx_drop);
                    when x"80" => s_axi_rdata <= std_logic_vector(n_rx_csum);
                    when x"F8" => s_axi_rdata <= std_logic_vector(n_tx_err);
                    when x"FC" => s_axi_rdata <= std_logic_vector(n_lock_loss);
                    when x"A8" => s_axi_rdata <= std_logic_vector(n_lf);
                    when x"AC" => s_axi_rdata <= std_logic_vector(n_rf);
                    when others => s_axi_rdata <= (others => '0');
                end case;
            elsif rvalid_i = '1' and s_axi_rready = '1' then
                rvalid_i <= '0';
            end if;
        end if;
    end process;

end architecture rtl;
