# emacZero Register Reference

AXI4-Lite slave at the `s_axi_*` port of `eth_mac_sys`. All registers are
32 bits wide and word-aligned; byte addressing is supported via `WSTRB`.
Reads of unimplemented addresses return `0x00000000`; writes are silently
dropped.

- **Bus**: AXI4-Lite, single-cycle response, always `OKAY`.
- **Address width**: 8 bits (`ADDR_WIDTH=8`), giving 256 bytes of CSR space.
- **Endianness**: little-endian byte lanes per AXI4 convention.

## Map

| Offset | Name | Access | Reset | Description |
|-------:|------|:------:|------:|-------------|
| `0x00` | VERSION | RO | `0x0002454D` | Version and unique ID |
| `0x04` | CTRL | RW | `0x00000020` | Master control bits (`0x00000023` with `TXRX_EN_AT_RESET=1`) |
| `0x08` | STATUS | RO | - | Live status |
| `0x0C` | MAC_LO | RW | `0x00000001` | `our_mac[31:0]` |
| `0x10` | MAC_HI | RW | `0x00000200` | `our_mac[47:32]`, upper 16 bits read as 0 |
| `0x14` | MDIO_CMD | RW | `0x00000000` | Clause-22/45 MDIO command |
| `0x18` | MDIO_WDATA | RW | `0x00000000` | MDIO write payload |
| `0x1C` | MDIO_RDATA | RO | - | MDIO read payload |
| `0x20` | IRQ_EN | RW | `0x00000000` | Interrupt enable mask |
| `0x24` | IRQ_STATUS | W1C | `0x00000000` | Interrupt latched status |
| `0x28` | TX_FRAME | RO/WC | `0x00000000` | TX frame count |
| `0x2C` | TX_BYTE | RO/WC | `0x00000000` | TX byte count |
| `0x30` | RX_FRAME | RO/WC | `0x00000000` | RX frames delivered to the AXIS sink |
| `0x34` | RX_BYTE | RO/WC | `0x00000000` | RX byte count |
| `0x38` | RX_ERR | RO/WC | `0x00000000` | RX error count (frames delivered with `terror`) |
| `0x3C` | SCRATCH | RW | `0x00000000` | Scratch register |
| `0x40` | IP_ADDR | RW | `0xC0A889C8` | Demo L3 stack IPv4 (`cfg_ip_addr`, default 192.168.137.200) |
| `0x44` | MCAST_LO | RW* | `0x00000000` | `mcast_hash_table[31:0]` |
| `0x48` | MCAST_HI | RW* | `0x00000000` | `mcast_hash_table[63:32]` |
| `0x4C` | RX_ERR_ALIGN | RO/WC | `0x00000000` | RX frames with `rx_er` asserted |
| `0x50` | RX_ERR_OVERFLOW | RO/WC | `0x00000000` | RX frames truncated by FIFO overflow |
| `0x54` | RX_ERR_OVERSIZE | RO/WC | `0x00000000` | RX frames longer than current MAX |
| `0x58` | RX_BCAST | RO/WC | `0x00000000` | RX broadcast frames |
| `0x5C` | RX_MCAST | RO/WC | `0x00000000` | RX multicast frames |
| `0x60` | RX_SIZE_64 | RO/WC | `0x00000000` | RX frames exactly 64 wire bytes |
| `0x64` | RX_SIZE_65_127 | RO/WC | `0x00000000` | RX frames 65-127 bytes |
| `0x68` | RX_SIZE_128_255 | RO/WC | `0x00000000` | RX frames 128-255 bytes |
| `0x6C` | RX_SIZE_256_511 | RO/WC | `0x00000000` | RX frames 256-511 bytes |
| `0x70` | RX_SIZE_512_1023 | RO/WC | `0x00000000` | RX frames 512-1023 bytes |
| `0x74` | RX_SIZE_1024_1518 | RO/WC | `0x00000000` | RX frames 1024-1518 bytes |
| `0x78` | RX_SIZE_JUMBO | RO/WC | `0x00000000` | RX frames > 1518 bytes |
| `0x7C` | RX_DROP | RO/WC | `0x00000000` | RX frames dropped whole (no FIFO room at their start) |
| `0x80` | RX_ERR_CSUM | RO/WC | `0x00000000` | RX frames failed for a wrong IP / L4 checksum (CTRL[9]) |
| `0x84` | PAUSE_CTRL | RW | `0x00000000` | 802.3x PAUSE control |
| `0x88` | PAUSE_QUANTA | RW | `0x00000000` | Quanta payload of next emitted PAUSE frame |
| `0x8C` | PAUSE_RX_CNT | RO/WC | `0x00000000` | Received PAUSE frames |
| `0x90` | PAUSE_TX_CNT | RO/WC | `0x00000000` | Transmitted PAUSE frames |
| `0x94` | SAF_DBG | RO | `0x00000000` | `mii_tx_saf` framer/FIFO debug snapshot (MII path; `0` on RGMII) |
| `0x98` | CAPS | RO | build | Build parameters software needs: optional features, RX FIFO size, `MAX_FRAME` |
| `0x9C` | PAUSE_XOFF | RW | RX FIFO / 2 | Automatic PAUSE: XOFF threshold, RX FIFO bytes |
| `0xA0` | PAUSE_XON | RW | RX FIFO / 4 | Automatic PAUSE: XON threshold, RX FIFO bytes |
| `0xA4` | PAUSE_REFRESH | RW | `0x00000000` | Automatic PAUSE: XOFF repeat interval, quanta |

`*` Present only when `MCAST_HASH_FILTER == 1`. When disabled, both multicast
hash registers read 0 and writes are ignored.

## 0x00 - VERSION

Current value: `0x0002_454D`. The constants live in
[`rtl/version.vh`](../rtl/version.vh) and are mirrored in
[`sw/emaczero/emaczero.h`](../sw/emaczero/emaczero.h) and
[`emaczero.core`](../emaczero.core); `build_and_test.py` enforces consistency
across all three on every run.

| Bits | Meaning |
|-----:|---------|
| `[31:24]` | Major version, currently `0x00`. |
| `[23:16]` | Minor version, currently `0x02`. |
| `[15:0]` | Unique identifier, currently `0x454D` (ASCII `"EM"`). |

## 0x04 - CTRL

| Bits | Name | Reset | Description |
|-----:|------|:-----:|-------------|
| `[0]` | `tx_en` | `0`* | TX path enable. While 0, `s_axis_tready` is held low and no new frame is taken. A change takes effect at the next frame boundary of `s_axis`: a frame part-way accepted when TX is disabled, or whose first beat the source is already offering, is still taken whole and sent. PAUSE frames are not gated. The source must still not leave gaps inside a frame: with `TX_CSUM_OFFLOAD=0` on GMII / RGMII the framer is cut-through, and a gap of 8 or more cycles aborts the frame with `tx_er`. |
| `[1]` | `rx_en` | `0`* | RX path enable. While 0, `m_axis_tvalid` is held low and the MAC drains received frames itself. A change takes effect at the next frame boundary of the MAC's RX stream: a frame part-way out to `m_axis` when RX is disabled, or whose first beat `m_axis` is already offering, is still delivered whole (it still needs the sink's `tready`; `m_axis_tvalid` never drops before a handshake), and one part-way through when RX is enabled is drained whole, so the sink never gets a frame without its start or its TLAST. |
| `[2]` | `promisc` | `0` | Accept frames regardless of dst-MAC. |
| `[4:3]` | `speed` | `00` | `00` = 1G, `01` = 100M, `10` = 10M. |
| `[5]` | `full_duplex` | `1` | Informational only; MAC is full-duplex by construction. |
| `[6]` | `jumbo_en` | `0` | Accept frames up to `MAX_FRAME` wire bytes instead of 1518 (1522 with an 802.1Q / 802.1ad tag). Both limits count the FCS; jumbo never lowers the limit below the standard one. |
| `[7]` | `tx_csum_off` | `0` | TX checksum insertion when `TX_CSUM_OFFLOAD=1`: the IPv4 header checksum and the TCP / UDP / ICMP / ICMPv6 checksum are computed and written, whatever software put there, within the scope below (outside it the L4 field is left as software wrote it). Sampled at each frame's first byte, so it may change at any time. No datapath effect when the parameter is 0. |
| `[8]` | `passthrough` | `0` | Sniffer mode: bypass MAC filter and deliver errored frames tagged via `m_axis_terror`. |
| `[9]` | `rx_csum_off` | `0` | RX checksum verification when `RX_CSUM_OFFLOAD=1`: a frame whose IPv4 header or TCP / UDP / ICMP / ICMPv6 checksum is wrong ends with `m_axis_terror` and counts in `RX_ERR` and `RX_ERR_CSUM`; a UDP checksum of 0 is not judged (see below). The frame is still delivered: the consumer must discard it. Sampled at each frame's SFD. No effect when the parameter is 0. |
| `[31:10]` | reserved | `0` | Reads as 0; writes ignored. |

\* `tx_en` and `rx_en` reset to the value of the `eth_mac_sys` parameter
`TXRX_EN_AT_RESET` (default 0). With 0 the core neither accepts an `s_axis`
frame nor delivers an `m_axis` frame until software sets them; 1 sets both at
reset, for designs with no CPU. The TX and RX frame-boundary gates leave reset
in the same state as these bits.

Checksum offload scope (both directions): Ethernet II with at most one 802.1Q
(0x8100) or 802.1ad (0x88A8) tag; IPv4 with any header length, or the IPv6
fixed header followed directly by TCP (6), UDP (17) or ICMPv6 (58). The sums
cover the IP datagram as its length field gives it, not padding; UDP covers
only its own Length field's bytes, which is also the length in its
pseudo-header. Left to software, passed through with the L4 checksum
unchanged and unchecked (the IPv4 header checksum is still handled):

- IPv4 fragments;
- IPv4 with a loose or strict source route option (the pseudo-header would
  need the route's final destination), or an option with a length below 2;
- UDP whose Length is below 8 or beyond the IP payload;
- on RX, a datagram longer than its frame (the IPv4 header is checked as soon
  as it has arrived).

IPv6 packets with extension headers, and anything inside a tunnel, pass
through unchanged and unchecked. On RX a UDP checksum of 0 is not judged, over
IPv4 or IPv6: it means "no checksum" over IPv4, and over IPv6 RFC 6935/6936
let a receiver accept it per socket (Linux: `udp6zerocsumrx`, e.g. for
VXLAN), so the frame passes without `terror` or a count in `RX_ERR_CSUM` and
software applies its own policy. On TX a UDP checksum that computes to 0 is
sent as 0xFFFF. A driver should therefore claim RX checksum offload only for
the packets above, not report a datagram with a zero UDP checksum as
verified, and verify the rest itself (for Zephyr, report the
per-protocol capabilities and keep IPv6 extension-header and fragment checks
in software). RX checksum offload only flags a failing frame with
`m_axis_terror`; whatever consumes `m_axis` must drop frames that end with it.

Reset value `0x20` = `full_duplex`: TX and RX stay disabled until software
has programmed the MAC address and sets `tx_en` and `rx_en`. With the
`eth_mac_sys` parameter `TXRX_EN_AT_RESET=1` the reset value is `0x23` =
`tx_en | rx_en | full_duplex` (the behaviour of v0.2.0 and earlier), for designs with no
CPU to enable them.

## 0x08 - STATUS

| Bits | Name | Description |
|-----:|------|-------------|
| `[0]` | `tx_active` | TX FSM is currently transmitting a frame. |
| `[1]` | `tx_fifo_busy` | TX FIFO has buffered data not yet drained. |
| `[2]` | `mdio_busy` | MDIO controller has a transaction in flight. |
| `[31:3]` | reserved | Reads as 0. |

## 0x0C / 0x10 - MAC_LO / MAC_HI

Primary unicast MAC address used for filtering in non-promiscuous mode.

- `MAC_LO[31:0]` = bytes `[3:0]` of the MAC.
- `MAC_HI[15:0]` = bytes `[5:4]` of the MAC; `MAC_HI[31:16]` reads 0.
- Reset = `02:00:00:00:00:01`.

## 0x14 - MDIO_CMD

Writing with `go = 1` and `mdio_busy = 0` launches a transaction; `go` always
reads as `0`.

| Bits | Name | Description |
|-----:|------|-------------|
| `[4:0]` | `reg` | C22 register address, or C45 DEVAD. |
| `[9:5]` | `phy` | PHY port address, 0-31. |
| `[10]` | `write` | C22 only: `1` = write, `0` = read. |
| `[11]` | `go` | Set to start; reads back as `0`. |
| `[12]` | `c45_en` | `0` = clause-22, `1` = clause-45. |
| `[14:13]` | `c45_op` | C45: `00` ADDR, `01` WRITE, `10` READ-INC, `11` READ. |
| `[31:15]` | reserved | Writes ignored. |

## 0x18 / 0x1C - MDIO_WDATA / MDIO_RDATA

Both are 16-bit values in bits `[15:0]`; upper bits read as 0.

## 0x20 / 0x24 - IRQ_EN / IRQ_STATUS

| Bit | Source | Trigger |
|----:|--------|---------|
| `[0]` | `tx_done` | TX FSM finished a frame. |
| `[1]` | `rx_frame` | A complete RX frame was accepted. |
| `[2]` | `mdio_done` | MDIO transaction finished. |

`IRQ_EN` is a RW mask. `IRQ_STATUS` is W1C. Top-level `irq` is
`|(IRQ_STATUS & IRQ_EN)`.

## 0x28 / 0x2C / 0x30 / 0x34 / 0x38 / 0x50 / 0x7C - Statistics

| Offset | Name | Counts |
|-------:|------|--------|
| `0x28` | TX_FRAME | Frames transmitted, each counted once it has ended: user frames and the MAC's own PAUSE frames (also in PAUSE_TX_CNT). On MII it counts at the wire, after the frame and its IFG; frames still in the TX FIFO are not counted yet. On GMII and RGMII it counts at the framers' outputs (user frames and PAUSE frames each have their own framer), ahead of the TX CDC FIFO, so a frame is counted before it has left that FIFO, and a frame the framer aborts with `tx_er` (the source left a gap, or the frame passed `MAX_FRAME`) counts too. |
| `0x2C` | TX_BYTE | Bytes with TX_EN high, counted where TX_FRAME counts: preamble and SFD, the frame with its padding, and the FCS. A 1518-byte frame (FCS included) counts 1526. |
| `0x30` | RX_FRAME | Frames delivered to the AXIS sink: one per TLAST handshake (`tvalid && tready`), errored frames included. While RX is disabled (CTRL[1]=0, applied from the next frame boundary) the MAC drains its own FIFO with `m_axis_tvalid` held low, and frames drained that way are counted here too. |
| `0x34` | RX_BYTE | Bytes with `rx_dv` on the MAC's GMII input, whether or not the frame is delivered. |
| `0x38` | RX_ERR | Frames delivered with `m_axis_terror` (FCS, `rx_er`, overflow, oversize, runt, or with CTRL[9] a wrong checksum), counted on the same handshake as RX_FRAME, including frames drained while RX is disabled. The core does not drop them; the consumer must discard them. |
| `0x50` | RX_ERR_OVERFLOW | Frames that started with RX FIFO room and ran out mid-frame: truncated and delivered with terror, so also in RX_FRAME and RX_ERR. |
| `0x7C` | RX_DROP | Frames that passed the MAC filter but found no RX FIFO room at their start, because the sink held `m_axis_tready` low. Dropped whole: no AXIS words, so they are in no other RX frame or classification counter (RX_BYTE does include their bytes). Counted whatever their FCS or length. |
| `0x80` | RX_ERR_CSUM | RX frames failed only for a wrong IP / L4 checksum (CTRL[9]). A frame that also has a bad FCS or another error is not counted here. |

Every frame that passes the MAC filter ends up in exactly one of RX_FRAME or
RX_DROP, so once the RX FIFO has drained, `RX_FRAME + RX_DROP` is the number
of frames for this station and `RX_DROP + RX_ERR` the number not delivered
clean. A frame still waiting in the FIFO is in neither until the sink takes
its TLAST, and the totals only hold between clears and below saturation.
Frames for other addresses and fragments shorter than 6 bytes are in
neither.

RX_DROP was added after the original map. On a core without it, `0x7C` reads
0 (unmapped offsets read 0), so software can add it to its totals
unconditionally.

Writing any value to a TX counter clears both TX counters. Writing any value
to an RX counter clears all RX counters in the `eth_stats` RX block.

## 0x3C - SCRATCH

32-bit RW with no hardware side effects. Useful for software self-tests.

## 0x40 - IP_ADDR

32-bit RW holding the IPv4 address (`cfg_ip_addr[31:0]`, byte order
`{a,b,c,d}` for `a.b.c.d`) used by the optional demonstration L3 stack for
ARP, ICMP, and UDP address matching. Reset value `0xC0A889C8`
(192.168.137.200). The bare MAC leaves `cfg_ip_addr` unconnected; the value is
still readable/writable in the CSR block. Because it is a live wire into the
L3 responders, changing it retargets the demo IP at runtime with no rebuild -
the Arty debug bitstream exercises exactly this over the fpgacapZero
JTAG-to-AXI bridge.

## 0x44 / 0x48 - MCAST_LO / MCAST_HI

When `MCAST_HASH_FILTER == 1`, an incoming multicast frame is hashed into a
64-bit table; the bit at that index gates acceptance.

## 0x84 - PAUSE_CTRL

| Bits | Name | Description |
|-----:|------|-------------|
| `[0]` | `tx_send` | W1S: emit one PAUSE frame using `PAUSE_QUANTA`, latched with the write. Reads 0. A `tx_send` that arrives while a PAUSE frame is being generated waits for it (one is held; a later one replaces it), and `[5]` reads 1 until it starts. With automatic PAUSE on, it is sent after at most one automatic frame. The PAUSE frame has its own framer and FIFO. Once it is complete in that FIFO and the media-side scheduler sees it, it goes ahead of every user frame the scheduler has not yet committed to, also while the TX gate holds them. A user frame already going out finishes first, and so does one the scheduler has just committed to: on MII the two media clocks before its TX_EN, on GMII / RGMII the last two media clocks of its start gap. |
| `[1]` | `rx_en` | When `1`, received PAUSE frames load the local TX gate counter. |
| `[2]` | `auto_en` | When `1`, the RX FIFO level sends PAUSE frames on its own (see Automatic PAUSE below). `PAUSE_QUANTA`, `PAUSE_XOFF`, `PAUSE_XON` and `PAUSE_REFRESH` are latched when it goes from 0 to 1. |
| `[3]` | `auto_active` | RO. The RX FIFO level has reached `PAUSE_XOFF` and not yet fallen below `PAUSE_XON`. 0 while `auto_en` is 0. |
| `[4]` | `auto_cfg_err` | RO. `auto_en` was set with an invalid configuration, so automatic PAUSE is off. Clear `auto_en`, fix the registers, set it again. 0 while `auto_en` is 0. |
| `[5]` | `tx_pending` | RO. A `tx_send` is waiting for the PAUSE generator. |
| `[31:6]` | reserved | Reads as 0. |

A write to PAUSE_CTRL sets `rx_en` and `auto_en` as well as issuing
`tx_send`: read the register and keep those bits when sending a PAUSE frame.

Once the TX gate counter is non-zero and the gate has crossed into the TX
clock domain, no new user frame starts at the PHY pins. A frame already going
out finishes, and so does one the media side had already committed to (the
latencies are below). The MAC's own PAUSE frames are still sent. Frames queued in the TX FIFO are held there, on every PHY.

A received PAUSE frame is recognized on the PHY receive stream, ahead of the
RX FIFO, so it takes effect when it ends at the PHY pins, not when the frames
received before it have been delivered. 802.3 Annex 31B allows 512 bit times
(1024 at 1 Gb/s) from the end of a PAUSE frame until no new frame starts.
Measured in simulation (cocotb suites `eth_mac_sys_pause_rx_*`), from RX_DV
falling at the PHY pins:

| PHY, rate | sys clk | to the TX gate | latest new frame start at the TX pins |
|-----------|--------:|---------------:|--------------------------------------:|
| GMII 1G | 125 MHz | 42 ns | 10 ns |
| MII 100M | 100 MHz | 123 ns | 238 ns |
| RGMII 100M | 100 MHz | 193 ns | 160 ns |
| RGMII 10M | 100 MHz | 1723 ns | 1442 ns |

A frame that starts after RX_DV fell had already passed the point where it
could be held. The TX gate closes as soon as the PAUSE frame is recognized,
but the countdown waits for the frame then on the wire to end (802.3 Figure
31B-2, `transmission_in_progress`): with the transmitter idle the first
quantum starts at once; otherwise it starts when that frame's TX_EN falls,
so no data frame starts for the full quanta after it. The wait covers a
data frame that slips out just after the PAUSE, before the gate reaches the
TX clock domain. Our own PAUSE frames whose TX enable reaches `eth_pause`
(through its two-flop synchronizer) more than three sys clocks after the
PAUSE do not stop the countdown, also when they were requested before it
arrived. One whose TX enable rose just before the PAUSE does, and on MII it
can then reach the pin, one TX clock later, a little after those three
clocks. The end of a frame is taken one register before the pins on MII
and GMII, and at the GMII side of `rgmii_if` on RGMII, a few ns to under
1% of a quantum early. A quanta of 0 cancels the pause at once, also while
the countdown is waiting. (cocotb `pause_mid_frame` in the
`eth_mac_sys_pause_rx_*` suites.)

On hardware (Arty A7, MII at 100M, 100 MHz sys clock, the DP83848 PHY in MII
loopback so the MAC receives its own PAUSE frames, sampled at the FPGA pins
every 10 ns): the TX gate closed 130 ns after RX_DV fell, before the next
queued data frame's IFG ended, and a quanta of 1 held TX for 5130 ns.
On a ZCU106 (1000BASE-X, GMII at 1G, 125 MHz sys clock, the PCS/PMA core's
transceiver in internal loopback, sampled at the MAC's GMII every 8 ns): the
gate closed 48 ns after RX_DV fell, with 1518-byte frames queued at line
rate, and a quanta of 1 held TX for 520 ns (512 bit times = 512 ns).

## 0x88 - PAUSE_QUANTA

Bits `[15:0]` are the quanta value loaded into the next PAUSE frame. One
quantum is 512 bit-times of the current line rate. The receive-side pause
timer takes the line rate from `CTRL[4:3]`, which resets to `00` (1G); on an
MII build set it to `01` (100M) or `10` (10M) to match the link, or received
quanta are timed 10x or 100x too short. GMII builds always use 1G.

## 0x8C / 0x90 - PAUSE_RX_CNT / PAUSE_TX_CNT

Saturating 32-bit counters. Writing any value to either register clears both
PAUSE counters together.

PAUSE_RX_CNT counts valid PAUSE frames received: destination
`01:80:C2:00:00:01`, EtherType `0x8808`, opcode `0x0001`, a good FCS, no
`rx_er` while RX_DV is high, and at least 64 bytes. It counts them whether or not
`PAUSE_CTRL[1]` is set; only with `rx_en` does a frame's quanta hold off
transmission. A frame that fails any check is ignored.

PAUSE_TX_CNT counts PAUSE frames the MAC sends (`PAUSE_CTRL[0]` and automatic ones), one clock
after the frame's last byte is handed on: to the PAUSE framer on GMII and
RGMII, to the control-frame FIFO on MII. TX_FRAME counts the same frame later,
so until then PAUSE_TX_CNT is ahead of it.

## 0x94 - SAF_DBG

Read-only debug snapshot of the store-and-forward MII transmit path
(`mii_tx_saf`), with the media-clock (`mii_tx_clk`) read-side state synchronized
into the AXI (`sys_clk`) domain so the word reads stable while the framer is
quiescent. Reads `0` on the RGMII build (no `mii_tx_saf`). Layout:

| Bits | Field | Meaning |
|-----:|-------|---------|
| `[5:0]` | committed | Committed-frame count (write side), low 6 bits |
| `[11:6]` | drained | Drained-frame count (read side, synced), low 6 bits |
| `[12]` | rd_empty | Frame FIFO read-side empty |
| `[15:13]` | state | Framer FSM: 0 IDLE, 1 PRE, 2 SFD, 3 DATA, 4 PAD, 5 FCS, 6 IFG |
| `[31:16]` | reserved | `0` |

A healthy idle read has `committed == drained`, `rd_empty = 1`, `state = IDLE`.
`committed == drained` with `rd_empty = 0` while idle indicates uncommitted data
stuck in the FIFO (the failure mode fixed by the oversized-frame guard).

## 0x98 - CAPS

Read-only. Reports the build parameters that change what software may use,
so a driver need not be told them separately. Writes are ignored.

| Bits | Field | Meaning |
|-----:|-------|---------|
| `[0]` | mcast_hash | `MCAST_HASH_FILTER=1`: MCAST_LO / MCAST_HI exist |
| `[1]` | tx_csum | `TX_CSUM_OFFLOAD=1`: `CTRL[7]` turns the TX checksum inserter on |
| `[2]` | rx_csum | `RX_CSUM_OFFLOAD=1`: `CTRL[9]` turns the RX checksum checker on |
| `[3]` | auto_pause | Automatic PAUSE (`PAUSE_CTRL[2]`, PAUSE_XOFF / XON / REFRESH) exists |
| `[8:4]` | rx_fifo_aw | `RX_AXIS_ADDR_WIDTH`: the RX FIFO holds `2**rx_fifo_aw` bytes |
| `[9]` | core_10g | `0` here; `1` on `eth_mac_sys_10g`, whose map is in [10G core](#10g-core-eth_mac_sys_10g) |
| `[15:10]` | reserved | `0` |
| `[31:16]` | max_frame | `MAX_FRAME`, in bytes (low 16 bits) |

`CTRL[7]` and `CTRL[9]` read back as written whether or not the logic behind
them was built, so CAPS is the only way for software to tell. `max_frame` is
never 0, so a nonzero CAPS means the core has the register. Cores built
before it read 0 here (unmapped offsets read 0): software should then assume
no checksum offload and find out about the multicast hash filter by writing
MCAST_LO and reading it back.

## 0x9C / 0xA0 / 0xA4 - PAUSE_XOFF / PAUSE_XON / PAUSE_REFRESH

Automatic PAUSE, turned on by `PAUSE_CTRL[2]`. The level is the RX FIFO's
occupancy in bytes, the FIFO between the MAC and `m_axis` that fills when the
`m_axis` sink stalls (`2**RX_AXIS_ADDR_WIDTH` bytes, `CAPS[8:4]`). Frames that
will end in `terror` count until they are read out.

| Register | Bits | Meaning |
|----------|-----:|---------|
| PAUSE_XOFF | `[19:0]` | Send XOFF (a PAUSE frame with the latched `PAUSE_QUANTA`) when the level reaches this. |
| PAUSE_XON | `[19:0]` | Once XOFF was sent, send XON (a PAUSE frame with quanta 0) when the level falls below this. |
| PAUSE_REFRESH | `[15:0]` | While the level stays at or above PAUSE_XON, send XOFF again this many quanta after the last one left the PAUSE generator. 0: half of `PAUSE_QUANTA` (at least 1). |

The four values are latched when `auto_en` goes from 0 to 1; writes after
that take effect at the next enable. Once the level reaches PAUSE_XOFF after
an enable, an XOFF with the new quanta goes out at once, even if one sent
before carried the old quanta and its refresh is not yet due. They must satisfy `PAUSE_QUANTA != 0`,
`0 < PAUSE_XON <= PAUSE_XOFF <= 2**RX_AXIS_ADDR_WIDTH - 4` (the FIFO's
admission watermark) and, if PAUSE_REFRESH is not 0, `PAUSE_REFRESH <
PAUSE_QUANTA`. Otherwise `auto_cfg_err` is set and nothing is sent. The reset
values (half and a quarter of the FIFO) are valid but not loss-free (below).

Clearing `auto_en` after an XOFF sends one XON. A request that is no longer
wanted before its frame starts is dropped: an XOFF whose level has fallen
below PAUSE_XON, or an XON whose level has reached PAUSE_XOFF again. The
automatic frames share the PAUSE generator with `tx_send`, are counted in
PAUSE_TX_CNT and, like every PAUSE frame, are not held by a received PAUSE
or by `CTRL[0]`. A `tx_send` frame's quanta replaces the partner's timer like
any other, so software that sends its own PAUSE frames should turn automatic
PAUSE off first.

The refresh interval counts from the PAUSE generator, not the PHY pins: the
repeat can still wait at the pins behind one of our frames that has already
started. For the partner to stay paused, `PAUSE_QUANTA` must cover the
refresh interval plus that wait: in bytes at the line rate (one quantum is 64
bytes), `64 * QUANTA > 64 * REFRESH + F_tx + 104`, with `F_tx` our largest
frame (DA to FCS; `MAX_FRAME + 4` on TX). With the default refresh, a quanta
of 64 or more covers standard frames and 300 or more covers 9018-byte ones.
The refresh counter's quantum is one clock shorter than the receive-side
one, which `CLK_FREQ_HZ` rounds up, so it never runs long at any clock
frequency: the interval is at most PAUSE_REFRESH true quanta plus one clock.

### Headroom

After the level reaches XOFF, these can still arrive and must fit in the FIFO
for no frame to be lost (an upper bound, in bytes at the line rate):

```text
H = 2 * (F_rx + 20) the receive CDC stage: it is store-and-forward, so the
                    rest of the frame being written and the next one, already
                    arriving, are ahead of the FIFO
  + L               PAUSE generation and TX CDC latency: about 250 system
                    clocks (256 at 1G with 125 MHz, 32 at 100M with 100 MHz)
  + F_tx + 20       our frame already going out; the PAUSE waits for it
  + 84              the PAUSE frame, its preamble and IFG
  + R               the partner's reaction: 64 at 10/100, 128 at 1G
                    (512 / 1024 bit times), plus cable and PHY delay
  + F_rx + 20       the partner's frame already started when it reacts

loss-free when  PAUSE_XOFF + H <= 2**RX_AXIS_ADDR_WIDTH - 4
```

`F_rx` is the largest received frame, DA to FCS: 1522 for standard frames
(RX accepts a VLAN tag on 1518), `MAX_FRAME` with `jumbo_en`. With standard
frames H is about 6.6 KB, so the default 2 KB FIFO (`MAX_FRAME=1518`) cannot
be loss-free: set `RX_AXIS_ADDR_WIDTH=13` (8 KB) and PAUSE_XOFF at most about
1500 (`test_eth_mac_sys_pause_headroom.py` checks this case on GMII and MII).
For 9018-byte frames H is about 36.6 KB: `RX_AXIS_ADDR_WIDTH=16` (64 KB),
PAUSE_XOFF at most about 28000. This assumes the partner obeys PAUSE and
sends nothing else the filter accepts while paused (in promiscuous mode its
own MAC Control frames are delivered too), and a system clock fast enough
for the receive path to keep up with back-to-back frames: 125 MHz at 1G,
50 MHz or more at 100M (the MII path takes three clocks a byte before the
FIFO; at 25 MHz it refuses bytes upstream however low PAUSE_XOFF is).
`RX_DROP` and `RX_ERR_OVERFLOW` show when the headroom was not enough.

## 10G core (eth_mac_sys_10g)

`rtl/eth_mac_sys_10g.v` has its own, smaller map in the same 256-byte
space. Offsets it shares with the 1G core keep their meaning; everything else
reads 0. CAPS `[9]` = 1 identifies it. There is no MDIO or IRQ.

| Offset | Name | Access | Description |
|-------:|------|--------|-------------|
| `0x00` | VERSION | RO | As the 1G core |
| `0x04` | CTRL | RW | `[0]` tx_en `[1]` rx_en `[2]` promisc `[6]` jumbo_en `[7]` tx_csum_off `[8]` passthrough (every address, bad frames delivered with tuser) `[9]` rx_csum_off. tx_en / rx_en act between frames; `[7]` / `[9]` only with the offload built (see below). |
| `0x08` | STATUS | RO | `[0]` PCS block lock `[1]` PCS high BER `[2]` TX FIFO not empty `[3]` local fault `[4]` remote fault (link fault, see below) `[5]` TX paused by a received PAUSE frame |
| `0x0C` / `0x10` | MAC_LO / MAC_HI | RW | Station address, as the 1G core |
| `0x3C` | SCRATCH | RW | |
| `0x40` | IP_ADDR | RW | IPv4 address for a board-level L3 stack (`cfg_ip_addr`), as the 1G core; reset value `IP_ADDR_AT_RESET` (default 192.168.137.200) |
| `0x44` / `0x48` | MCAST_LO / MCAST_HI | RW | Multicast hash table, `MCAST_HASH_FILTER=1` only (same hash as the 1G core); without it every multicast frame is accepted |
| `0x80` | RX_ERR_CSUM | RO/WC | Frames failed for a wrong IPv4 header or L4 checksum with no other error (`RX_CSUM_OFFLOAD=1`, CTRL[9]) |
| `0x84` | PAUSE_CTRL | RW | As the 1G core: `[0]` tx_send (W1S) `[1]` rx_en `[2]` auto_en; RO `[3]` auto_active `[4]` auto_cfg_err `[5]` tx_pending |
| `0x88` | PAUSE_QUANTA | RW | `[15:0]` quanta of the PAUSE frames sent |
| `0x8C` / `0x90` | PAUSE_RX_CNT / PAUSE_TX_CNT | RO/WC | Valid PAUSE frames received / PAUSE frames sent; saturating, a write to either clears both |
| `0x98` | CAPS | RO | `[0]` mcast_hash `[1]` tx_csum `[2]` rx_csum `[3]` = 1 (automatic PAUSE) `[8:4]` RX FIFO size, log2 bytes `[9]` = 1 `[31:16]` MAX_FRAME_JUMBO |
| `0x9C` / `0xA0` | PAUSE_XOFF / PAUSE_XON | RW | `[19:0]` automatic PAUSE levels, RX FIFO bytes; reset half and a quarter of the FIFO |
| `0xA4` | PAUSE_REFRESH | RW | `[15:0]` XOFF repeat interval, quanta (0: half of PAUSE_QUANTA, at least 1) |
| `0xA8` | LOCAL_FAULTS | RO/WC | Times a local fault was reported (STATUS `[3]` set) |
| `0xAC` | REMOTE_FAULTS | RO/WC | Times a remote fault was reported (STATUS `[4]` set) |
| `0xB0` / `0xB4` | TX_FRAMES | RO/WC | Frames sent with a good FCS (64-bit) |
| `0xB8` / `0xBC` | TX_BYTES | RO/WC | Their bytes, padding and FCS included (64-bit) |
| `0xC0` / `0xC4` | RX_FRAMES | RO/WC | Good frames received, before the filter and the FIFO (64-bit) |
| `0xC8` / `0xCC` | RX_BYTES | RO/WC | Their bytes, FCS included (64-bit) |
| `0xD0` | RX_ERR_FCS | RO/WC | |
| `0xD4` | RX_ERR_CTL | RO/WC | Control character in the frame or bad SFD |
| `0xD8` | RX_ERR_OVERSIZE | RO/WC | Over 1518 (1522 tagged), or MAX_FRAME_JUMBO with jumbo_en |
| `0xDC` | RX_ERR_UNDERSIZE | RO/WC | Under 64 bytes |
| `0xE0` / `0xE4` | RX_BCAST / RX_MCAST | RO/WC | Good broadcast / multicast frames |
| `0xE8` | RX_DROP | RO/WC | Frames lost because the RX FIFO was full |
| `0xEC` | RX_DISCARD | RO/WC | Frames dropped on purpose: filter, RX disabled, or bad without passthrough |
| `0xF0` | TX_UNDERRUN | RO/WC | Cannot happen with the store-and-forward TX FIFO; kept as a check |
| `0xF4` | TX_DROP | RO/WC | Frames too long for the TX FIFO (or, with `TX_CSUM_OFFLOAD=1`, for the checksum inserter's buffer of the same size), or thrown away while a transceiver reset held the TX path |
| `0xF8` | TX_ERR | RO/WC | Frames sent with a bad FCS on purpose (`s_axis_tuser`) |
| `0xFC` | LOCK_LOSS | RO/WC | Times PCS block lock was lost |

A write of any value clears the counter it addresses. For the 64-bit
counters, reading the low word latches the high word; read the high word
next.

A transceiver reset (`xgmii_tx_rst_n` or `xgmii_rx_rst_n`) resets that
direction's FIFO on both sides and loses the frames in it; the registers
and counters keep their values. While the TX side is held in reset,
`s_axis` beats are taken and thrown away (each frame counts in TX_DROP).
On RX, a beat already waiting on `m_axis` stays stable until it transfers.
If a frame remains open, the MAC closes it with an extra beat carrying
`tlast` and `tuser`.

Link fault (IEEE 802.3 clause 46, `rtl/eth_rs_10g.v`): four local or remote
fault sequences of one type on the received XGMII, each fewer than 128
columns after the one before, report that fault in STATUS. Sequences of the
other type keep it reported (four of them in a row change it to that type);
it clears after 128 columns with no fault sequence at all. The PCS sends
local fault sequences while it has no block lock, so a dark or cut fibre
shows as a local fault, and the far end, which then receives remote fault
sequences, as a remote fault. With a local fault, idle time on the
transmitted XGMII carries remote fault sequences instead. With either fault,
the TX MAC finishes the frame it is sending and starts no new one: frames
wait in the TX FIFO and `s_axis` is held off (no frame is dropped), until
the fault clears.

Checksum offload (parameters `TX_CSUM_OFFLOAD` and `RX_CSUM_OFFLOAD`,
default 0; CAPS `[1]` / `[2]` tell software which were built) has the 1G
core's scope and rules ([checksum offload scope](#0x04---ctrl)), with these
differences:

- TX (`rtl/tx_csum_off64.v`, CTRL[7], taken at each frame's first beat):
  the inserter stores each frame before it sends it on, in a buffer as large
  as the TX FIFO (`2**TX_FIFO_ADDR_WIDTH` words), so a frame waits there for
  about its own length; at the same rate in and out it does not slow the
  stream. A frame too long for the buffer is dropped (TX_DROP). A
  transceiver TX reset throws frames away as they leave the inserter, so a
  frame it still holds when the reset ends is sent, whole.
- RX (`rtl/csum_calc64.v`, CTRL[9], taken at each frame's first beat): a
  frame whose IPv4 header checksum or L4 checksum is wrong is a bad frame,
  treated like one with a bad FCS: dropped (RX_DISCARD), or delivered with
  `m_axis_tuser` under passthrough. It counts in RX_ERR_CSUM when it has no
  MAC error (a frame with a bad FCS counts in RX_ERR_FCS only) and still
  counts in RX_FRAMES. The check delays the received stream by 7
  `xgmii_rx_clk` cycles.
- IPv4 options are not walked: the L4 checksum is left alone (TX) or not
  checked (RX) when any option byte is 0x83 or 0x89 (loose or strict source
  route), so every source route is covered, and an unwalkable option list
  without those bytes is still summed. The IPv4 header checksum is handled
  whatever the options.

PAUSE (`rtl/eth_pause_10g.v`) works as on the 1G core (PAUSE_CTRL and the
automatic PAUSE rules above), with these differences:

- A received PAUSE frame is recognized at the RX MAC's output, ahead of the
  address filter and the RX FIFO: destination `01:80:C2:00:00:01`, EtherType
  `0x8808`, opcode `0x0001`, and a good frame (good FCS, at least 64 bytes,
  no control or error character). It is also delivered on `m_axis` when the
  filter accepts it, as on the 1G core (a multicast frame: with
  `MCAST_HASH_FILTER=1` and its hash bit clear it is dropped and counted in
  RX_DISCARD).
- One quantum is 512 bit times, exactly 8 XGMII words, so the pause timer
  counts 8 transmit clock enables per quantum, with no rounding. With
  `rx_en`, data frames that have not started are held as soon as the frame
  is recognized; the frames already committed to the TX MAC (the one on the
  line and one whose first beat was already offered to it) finish, and the
  countdown starts when the last of them has sent its terminate, so no data
  frame starts for the full pause_time after it. A quanta of 0 cancels the
  pause at once. In simulation (`sys_pause_rx`), the gap on the line from
  that terminate to the next start was 8 * pause_time words plus at most 4.
- Our own PAUSE frames (tx_send and automatic) go to the TX MAC ahead of
  data frames that have not started, are not held by a received pause or by
  `CTRL[0]`, and are counted in TX_FRAMES and TX_BYTES (64 bytes each). A
  link fault holds them like data frames.
- The automatic PAUSE level is the RX FIFO's write-side count in bytes (8
  per word), including the frame being written. PAUSE_XOFF may be at most
  the FIFO size minus 8. The refresh interval counts quanta of transmit
  clock enables from the moment an automatic XOFF left the generator.
- Headroom: after the level reaches XOFF, the rest of the frame being
  received, our frame already going out (the XOFF waits for it), the PAUSE
  frame, the partner's reaction (802.3 allows a 10 Gb/s partner 60 quanta,
  3840 bytes) and the partner's frame already started can still arrive:
  about `H = 3 * (F + 24) + 3840 + 200` bytes, `F` the largest frame with
  its FCS. Loss-free when `PAUSE_XOFF + H` is at most the FIFO size: with
  the default 16 KB RX FIFO and standard frames, PAUSE_XOFF up to about
  7600; for 9018-byte frames a 64 KB FIFO (`RX_FIFO_ADDR_WIDTH=13`).
- `xgmii_rx_clk` to `xgmii_tx_clk` carries the received pause_time as a
  multi-bit value: when the two clocks are unrelated, bound that path
  (`set_max_delay -datapath_only` under a TX clock period) instead of
  cutting it, as `fpga/zcu106/constraints/zcu106_10g.xdc` does.

## Arty UDP Demo Sideband Ports

These are not AXI4-Lite CSRs. They are UDP ports decoded by the Arty A7 demo
top (`fpga/arty_a7/rtl/arty_a7_top.v`) after `net_rx`.

| UDP Port | Block | Direction | Description |
|---------:|-------|-----------|-------------|
| `5001` | `udp_iperf_sink` | host -> FPGA | Passive iperf2 UDP receiver. |
| `9996` | `udp_stats_reply` | host -> FPGA -> host | Binary stats query/clear responder. |
| `9997` | `udp_blast_trigger` | host -> FPGA | Starts `udp_blast`. |
| `9999` | `udp_echo` | host -> FPGA -> host | UDP echo responder. |

The `udp_stats_reply` payload is 44 bytes:

| Bytes | Field |
|------:|-------|
| `0..3` | Magic `IPS0` |
| `4..7` | Packet count |
| `8..11` | Payload byte count |
| `12..15` | First iperf sequence ID |
| `16..19` | Last iperf sequence ID |
| `20..23` | Sequence gap count |
| `24..27` | Out-of-order count |
| `28..31` | iperf final datagram count |
| `32..35` | Last source IPv4 address |
| `36..37` | Last source UDP port |
| `38..39` | Flags/reserved |
| `40..43` | Magic `DONE` |

## C Header

The bare-metal driver header [`sw/emaczero/emaczero.h`](../sw/emaczero/emaczero.h)
mirrors this map and is the source of truth for offsets and bit fields. Keep
both files in sync when adding registers.
