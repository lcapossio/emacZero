# ZCU106 SFP Demo (1000BASE-X, 2500BASE-X)

This directory runs emacZero on the AMD ZCU106 (`xczu7ev-ffvc1156-2-e`)
through **SFP cage 0** at 1 Gb/s. It uses the MAC's `PHY_INTERFACE="GMII"`
mode behind the AMD 1G/2.5G Ethernet PCS/PMA IP (1000BASE-X on a GTH
transceiver). A [2500BASE-X build](#2500base-x-build) runs the same demo at
2.5 Gb/s line rate. The demo answers ARP and ping, echoes UDP on port 9999, and
has the Arty demo's throughput test: an iperf2 UDP sink and a line-rate UDP
generator.

> **Status: tested on hardware with both reference clocks (Si570 and
> Si5328) through the SFP0 <-> SFP1 loopback tests below (on an earlier
> build), and to a PC through a 1000BASE-T copper SFP in both directions at
> once: 100% of line rate from the FPGA, and as fast as the PC sends (99.8%)
> to it (see [Throughput test](#throughput-test)).**

## Data path

```
SFP0 <-> GTH (Quad 225, X0Y10) <-> PCS/PMA IP (1000BASE-X) <-GMII-> eth_mac_sys
                                                                     |
                               ARP responder, ICMP echo, UDP echo <--+
```

The whole MAC side runs on the PCS/PMA 125 MHz `userclk2`. That one clock is
the `eth_mac_sys` system clock and both of its GMII clocks, so the MAC and the
L3 demo are a single clock domain that keeps up with 1 Gb/s line rate.

A 50 MHz clock (the 300 MHz Si570 user clock divided by 6) runs a
transceiver bring-up watchdog, the PCS/PMA independent clock and, in the
Si5328 build, the Si5328 I2C setup.

## Reference clock

The GTH needs a reference clock; it is not the Ethernet clock. The GT
multiplies it up to the 1.25 Gb/s line rate and produces the 125 MHz
`userclk2` itself, so the MAC side is the same with either source.

| Build | Source | Pins | Frequency | Setup |
|-------|--------|------|-----------|-------|
| `si570` (default) | USER_MGT_SI570 (U56) via SI53340 (U51) | Quad 226 MGTREFCLK1, U10/U9 | 156.25 MHz | None: it starts at 156.25 MHz |
| `si5328` | Si5328 (U20) | Quad 225 MGTREFCLK1, W10/W9 | 125 MHz | Programmed over I2C at power-up |

The Si570 is the clock the AMD ZCU102 1000BASE-X example
([ZCU102-Ethernet](https://github.com/Xilinx-Wiki-Projects/ZCU102-Ethernet)
`pl_eth_1g`, `gtrefclkrate 156.25`) and the verilog-ethernet ZCU106 SFP+
example use. It enters on Quad 226 and reaches the SFP0 channel in Quad 225
over the GT reference clock routing between neighboring quads.

## Hardware Setup

- Board: AMD ZCU106. Jumper J16 ("SFP Enable") in its default position.
- A 1 Gb/s SFP module in **SFP0**. Use a 1000BASE-SX/LX fiber module, or a
  1000BASE-T copper module that runs in **1000BASE-X** mode. SGMII-mode
  copper modules are not supported by this build.
- Demo FPGA MAC: `02:00:00:00:00:01`.
- Demo FPGA IP: `192.168.137.200`. This is the `IP_ADDR` CSR reset value;
  nothing in this demo writes the CSRs.
- Host NIC: 1 Gb/s SFP port, a switch, or an RJ45 port through a 1000BASE-T
  copper SFP in SFP0, with an address such as `192.168.137.1/24`.
- 1000BASE-X auto-negotiation is on by default. Set **DIP switch 0** to
  turn it off for link partners that do not negotiate.

## Build

Run from the repository root:

```bash
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106.tcl
```

For the Si5328 reference clock instead, add `-tclargs si5328`.

The script creates and synthesizes the PCS/PMA IP itself, so there are no
generated IP files in the repository. Output goes to `build_zcu106/`,
including `zcu106_top.bit`. Program it over JTAG with:

```bash
vivado -mode batch -source fpga/zcu106/scripts/program_zcu106.tcl
```

Then from the host:

```bash
ping 192.168.137.200
```

## LEDs

| LED | Meaning |
|----:|---------|
| 0 | Reference clock ready (always on in the `si570` build; Si5328 programmed in the `si5328` build) |
| 1 | At least one I2C NACK seen since reset (stays lit; `si5328` build only) |
| 2 | GTH reset done (the reference clock is running) |
| 3 | PCS link synchronization |
| 4 | 1000BASE-X link up |
| 5 | RX frame activity |
| 6 | TX frame activity |
| 7 | Heartbeat from the 125 MHz transceiver clock |

Bring-up normally shows LED 0, then LED 7 and LED 2 (in the `si5328` build,
possibly after up to ~20 s while the Si5328 locks), then LEDs 3 and 4 once a
link partner is connected.

## Throughput test

The demo has the Arty demo's throughput blocks, on the same ports:

| Port | Block | Use |
|-----:|-------|-----|
| UDP/9997 | `udp_blast_trigger` + `udp_blast` | A trigger datagram starts a bounded, back-to-back burst of iperf2-format datagrams to the sender. Its payload sets the extra gap, the frame count, the destination port and the payload size (18 to 1472 bytes). |
| UDP/5001 | `udp_iperf_sink` | Counts iperf2 datagrams: packets, bytes, sequence gaps, out of order |
| UDP/9996 | `udp_stats_reply` | `G` reads the sink counters, `C` reads and clears them |

The blast is the lowest-priority transmit source, so ARP, ping and stats
replies still go out between its frames. Its first frame comes 1 s after the
trigger, which gives a plain `iperf -u -s` time to start.

`scripts/sfp_perf_test.py` runs the test from the host in Python, with no
iperf needed. It also reads the NIC's own counters (`--nic`, the host's name
for the port facing the board), so frames the host stack drops are not
mistaken for link loss:

```bash
python fpga/zcu106/scripts/sfp_perf_test.py --nic <interface>
python fpga/zcu106/scripts/sfp_perf_test.py --nic <interface> --tests duplex --count 48800000
python fpga/zcu106/scripts/sfp_perf_test.py --nic <interface> --tests sweep
```

| Test | What it checks |
|------|----------------|
| `rx` | FPGA -> host, 1472-byte payloads at line rate: every datagram received, in sequence, right length; no NIC errors or loss |
| `tx` | Host -> FPGA, 1472-byte payloads as fast as the host sends: the FPGA counts every packet and byte |
| `duplex` | Both at the same time |
| `sweep` | Information only: one second of line-rate frames at each of 1518, 1024, 512, 256, 128 and 64 bytes, counted by the NIC |

Line rate for 1518-byte frames (1472-byte UDP payload) is 81,274 frames/s:
957.1 Mb/s of UDP payload, 987 Mb/s of Ethernet frames, 1000 Mb/s on the
wire with preamble and the 12-byte gap.

### Board counters

To tell where a lost frame went, `scripts/sfp_counters.py` reads counters on
the board over JTAG (hw_server on :3121):

- the MAC's own statistics (`eth_mac_sys` CSRs, through an fcapz JTAG-to-AXI
  bridge on USER4): TX and RX frames and bytes, RX bad frames and some of
  their causes, PAUSE frames received and sent
- an fcapz EIO on USER3: the PCS/PMA `status_vector`, link-down, sync-loss
  and RUDI(INVALID) events, disparity-error and not-in-table cycles, GMII
  `rx_er` events, and the frames the blast generated

```bash
python fpga/zcu106/scripts/sfp_counters.py --clear   # before the run
python fpga/zcu106/scripts/sfp_perf_test.py --nic <interface> --tests duplex --count 48800000
python fpga/zcu106/scripts/sfp_counters.py           # after it
```

MAC TX frames counts every frame that left the MAC toward the PCS/PMA: the
blast frames plus the replies (ARP, ping, UDP echo, stats). TX frames minus
blast frames is the replies sent less any frames the MAC lost. Each request
the host sends gets at most one reply, so the MAC lost at most
(requests - difference) frames; a host loss larger than that happened, at
least in part, outside the FPGA logic: in the PCS/PMA, the SFP, the cable or
the host NIC. Read the counters before and after a run, not during it:
polling adds host load, and a busy host drops frames on its side.

### Throughput results

ZCU106 (Si570 reference clock), a 1000BASE-T copper SFP in SFP0, an
Ethernet cable to a 1 Gb/s port on a PC:

| Run | FPGA -> host | Host -> FPGA |
|-----|--------------|--------------|
| 1 M frames each way, one direction at a time | 957.1 Mb/s, 100.00% of line rate, 0 lost | as fast as the host sends, all 1,000,000 counted by the FPGA, 0 lost |
| 10 min full duplex, 48.8 M frames each way | 957.1 Mb/s, 100.00% of line rate, 0 lost, 0 out of order, 0 NIC errors | 954.9 Mb/s (99.77%; the host's send rate), all 48,800,000 counted, 0 lost |

The 10-minute run moved about 1.19e12 bits with no FCS error in either
direction, so the bit error rate is below 2.5e-12 at 95% confidence. Its
host -> FPGA side had 36 datagrams arrive out of order: the host stack
reordered them (the FPGA receive path is a single in-order pipeline) and
none were lost.

During a 5-million-frame line-rate blast, 20 of 20 pings were answered in
under 1 ms and a stats query was answered, and the host still received all
5,000,000 blast datagrams in order at 957.1 Mb/s.

The host -> FPGA rate is the host's own send rate, measured over the run; on
a short run the host's send buffering can make it read slightly above line
rate.

The `sweep` test shows the host's limit, not the link's: the NIC counts every
frame at 1518 and 1024 bytes, but from 512 bytes down it tops out at a
roughly fixed 200-350 kframes/s whatever the frame size (64-byte frames reach
only about 170 Mb/s), the receive ceiling of one UDP flow on that PC. The FPGA sends
64-byte frames at the full 1.488 Mframe/s with exactly 12-byte gaps in the
`ZCU106-PERF` simulation, which this host cannot count.

## SFP0 <-> SFP1 loopback test

Without a 1G host on the other end of the fiber, the loopback build tests the
whole path on one board: plug a module into each cage and connect SFP0 to
SFP1 with a duplex fiber (TX to RX both ways).

```
emacZero demo  <-> PCS/PMA <-> SFP0 ==fiber== SFP1 <-> PCS/PMA <-> tester
(02:..:01, .200)                                          (02:..:02, .1)
```

`rtl/sfp_lb_tester.v` has its own MAC and plays the host: it sends ARP
requests, pings (18 to 1472 bytes of data) and UDP frames to port 9999 (18 to
1472 bytes), one at a time, and checks every reply byte by byte, including
its length, FCS, IPv4 header checksum and ICMP checksum. No reply within
about 1 ms counts as a timeout. The second PCS/PMA shares the first one's
reference clock and user clocks.

Build, program and run it (`-tclargs si5328 lb` for the Si5328 clock). The
script uses the fcapz host library from the `fcapz` submodule over one
hw_server session:

```bash
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106.tcl -tclargs lb
vivado -mode batch -source fpga/zcu106/scripts/program_zcu106.tcl -tclargs build_zcu106_lb/zcu106_top.bit
python fpga/zcu106/scripts/sfp_lb_test.py                   # all tests
python fpga/zcu106/scripts/sfp_lb_test.py --tests links,soak --soak 3600
```

| Test | What it does |
|------|--------------|
| `links` | Bitstream identity, reference clock, userclk2 frequency, both links up |
| `traffic` | ARP / ICMP / UDP for `--seconds`; every reply must be correct |
| `negative` | Frames the demo must ignore, mixed with normal traffic (see below) |
| `short` | ICMP 0..17-byte and UDP 1..18-byte payloads (padded frames); every reply must be correct |
| `sfp1-laser`, `sfp0-laser` | Laser off for 1 s, links must recover; skipped when the link never drops |
| `sfp1-reset` | Resets the SFP1 PCS/PMA; both links must drop and recover |
| `an-off` | Auto-negotiation off on both cores, then back on; traffic each way |
| `an-restart` | Restarts auto-negotiation on both cores; links must recover |
| `soak` | Long traffic run (`--soak` seconds) with a bit error rate bound |

Every test that recovers a link then runs 5 s of traffic that must be
error-free. On a failure the script prints the first bad reply (reason, kind,
sequence number, byte) and GMII frame counters for each hop, which show
whether frames were lost on the way out or on the way back. LEDs in this
build:

| LED | Meaning |
|----:|---------|
| 0 | SFP0 link up |
| 1 | SFP1 link up |
| 2 | Both GTs reset done |
| 3 | Correct reply seen |
| 4 | Bad reply or timeout seen |
| 5 | Tester running |
| 6 | At least one failure counted since the last clear |
| 7 | Heartbeat |

The negative test sends eight variants, each one change from a valid ping
(or ARP, or UDP frame): 0 another destination MAC, 1 another destination
IP, 2 ARP for another IP, 3 UDP to another port, 4 bad IPv4 header checksum,
5 bad ICMP checksum, 6 bad FCS, 7 GMII `tx_er` in mid-frame. None of them
may get a reply.

The normal payloads start at 18 bytes, the smallest that needs no padding;
the `short` test covers the padded sizes below that. It sends no 0-byte UDP
datagram: `net_rx` passes UDP payload on byte by byte, with the end marked on
the last byte, so an empty datagram never reaches `udp_echo` and gets no
reply.
The `ZCU106-SFP-LB` simulation runs the same tester, in all its modes,
against the demo back to back.

**10GBASE-SR modules.** 1000BASE-SX modules are the right part. A 10GBASE-SR
SFP+ module is not specified for 1.25 Gb/s, but it has no CDR and the FPGA
does not read its ID EEPROM, so it often passes 1000BASE-X on an FPGA-to-FPGA
link with the same module at both ends. If the links do not come up with
10G modules, try 1000BASE-SX modules before suspecting the design.

### Results

With a pair of Cable Matters 10GBASE-SR modules, on both reference clocks:

| | Si570 (156.25 MHz) | Si5328 (125 MHz) |
|---|---|---|
| 10 min soak | 32,135,265 requests, all correct | 31,961,598 requests, all correct |
| Bit error rate (95% confidence) | < 2e-11 | < 1.8e-11 |
| Worst round trip | 59.3 us (1472-byte UDP) | 59.3 us |
| Negative variants 0..7 | all ignored | all ignored |
| Short payloads (5 s) | 583,048 of 583,048 correct | 580,698 of 580,698 correct |
| SFP1 reset, AN off / on, AN restart | links recover in 0.1-0.2 s, clean traffic after | same |
| Laser off (either cage) | no link drop: skipped | same |

The soak and bit error rate rows come from the build before the `net_rx` /
`eth_mac_tx` / `udp_echo` fixes below; the other rows are from a later build,
still before the `icmp_echo` fix, the 12-byte `eth_mac_tx` gap and the
throughput blocks. The loopback tests have not been rerun on hardware since
those changes; the throughput results above are from the current RTL.

The progress lines can show more replies than requests: counters change
during a JTAG read. Only the final read, after the tester stops, is checked.

Neither `TX_DISABLE` output drops the link on this board. For SFP0, jumper
J16 forces the laser on; SFP1 probably has the same kind of override.

### Found by these tests

The loopback tests found these bugs in the shared blocks, now fixed:

- `net_rx` took the ICMP / UDP payload up to the end of the Ethernet frame,
  not the IPv4 total length, so the padding of a short request was echoed
  back as payload. It now stops at the IPv4 total length.
- `eth_mac_tx` padded a 59-byte frame to 61 bytes instead of 60.
- `net_rx` did not check the IPv4 header checksum or the ICMP checksum, so
  requests with a bad checksum were answered. It now drops frames with a bad
  IPv4 header (version, IHL, checksum, total length) and flags an ICMP
  message with a bad checksum as an error.
- On a frame with `terror` (bad FCS, or `rx_er`), `net_rx` still passed the
  last byte on with `icmp_last` / `udp_last`, so the echo blocks answered
  the damaged frame. `net_rx` now marks the last byte with `icmp_err` /
  `udp_err` (also for a frame shorter than its IPv4 total length), and every
  consumer drops the message.
- `udp_echo` never ended its reply to a 1-byte datagram (no `tlast`), which
  hung the transmit path. The padding bug above had hidden it.

Pinging the demo from a PC through a 1000BASE-T SFP in SFP0 found one more,
also fixed: `icmp_echo` buffered only 256 bytes of ICMP, so pings with more
than 248 bytes of data came back corrupt, and from 504 bytes on not at all
(the loopback tester only sent up to 248). It now takes a full 1500-byte
packet, and the tester pings with 18 to 1472 bytes.

Still open:

- The UDP checksum is not checked (RFC 1122 says a nonzero one should be).
- The destination IP check in `net_rx` assumes a 20-byte IPv4 header.
- One earlier loopback build with the Si5328 clock (from the first version
  of this test) never got a reply, with both links up; it failed every time
  it was loaded, while later builds of both clocks passed every time. It has
  not been explained.

## 2500BASE-X build

`-tclargs 2g5` (with or without `lb`) builds the PCS/PMA cores for
2500BASE-X: the same 1G/2.5G Ethernet PCS/PMA IP with `MaxDataRate 2_5G`.
The line runs at 3.125 Gb/s and `userclk2` at 312.5 MHz. Only the Si570
reference clock is supported; output goes to `build_zcu106_2g5/` or
`build_zcu106_lb_2g5/`.

```bash
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106.tcl -tclargs lb 2g5
vivado -mode batch -source fpga/zcu106/scripts/program_zcu106.tcl -tclargs build_zcu106_lb_2g5/zcu106_top.bit
python fpga/zcu106/scripts/sfp_lb_test.py
```

What changes from the 1G build:

- **Clocks.** The MAC's GMII side runs on `userclk2` (312.5 MHz, one byte
  per clock). The MAC's system side, the demo, the loopback tester and the
  JTAG-AXI bridge run on 125 MHz from an MMCM on the 300 MHz user clock;
  the MAC's `gmii_cdc` FIFOs carry frames between the two. The datapath moves
  one byte per system clock, so throughput is capped at about 1 Gb/s in each
  direction. The [`2g5full` build](#25g-demo-at-line-rate-2g5full) (the
  demo) and the [line-rate build](#25g-line-rate-build) (a traffic test) run
  the MAC at 312.5 MHz instead and reach the full 2.5G.
- **No auto-negotiation.** The IP has none at 2.5G (the AN ports are
  removed), so DIP switch 0 has no effect, and the `an-off` and `an-restart`
  tests are skipped. The link partner must also run 2500BASE-X without AN.
- **PAUSE.** The MACs are built with `GMII_LINE_RATE = 2500`, so a received
  PAUSE quantum is 204.8 ns with the MAC at 312.5 MHz (`2g5full`, stream)
  and 208 ns in this build: at 125 MHz the divider rounds 25.6 clocks up
  to 26.
- **Modules.** 1000BASE-T copper SFPs cannot carry 2500BASE-X. Use fiber
  modules rated for 2.5G or more, or a 2.5GBASE-T copper module whose host
  side is 2500BASE-X (see [results to a host](#25g-results-to-a-host)).
- The heartbeat LED runs on `userclk2`, so it blinks 2.5 times faster.
- The loopback EIO reports a 2.5G flag and the `userclk2` meter, which
  `sfp_lb_test.py` checks against 312.5 MHz.

Loopback results with SFP0 and SFP1 joined by a fiber (Si570 clock):

| | 2500BASE-X |
|---|---|
| 10 min soak | 25,023,553 requests, all correct |
| Bit error rate (95% confidence) | < 1.4e-11 |
| Worst round trip | 47.5 us (1472-byte UDP) |
| Traffic (30 s) | 1,253,330 requests, all correct |
| Negative variants 0..7 | all ignored |
| Short payloads (5 s) | 829,239 of 829,239 correct |
| SFP1 reset | links recover in 0.1 s, clean traffic after |
| Laser off (either cage) | no link drop: skipped |

The `ZCU106-SFP-LB-2G5` simulation runs the loopback with a 312.5 MHz GMII
clock and checks that a long reply goes out whole at 3.2 ns per byte.

### 2.5G results to a host

`2g5` build (no `lb`) on SFP0 with a 2.5GBASE-T copper SFP, through a 2.5G
switch (flow control off) to a PC with a 2.5G NIC, 2026-12-26:

| | Result |
|---|---|
| Link | PCS/PMA link and sync up, no link-down, sync-loss, disparity or not-in-table events |
| Ping | 10/10 at 32 bytes, 10/10 at 1472 bytes (DF set) |
| Board to host (`sfp_perf_test.py --tests rx`, 200,000 frames) | 957.1 Mb/s, 100% of the 1 Gb/s cap, none lost |
| Host to board, unthrottled (host at 1.2-1.4 Gb/s) | 75-90% lost as MAC `RX_ERR` frames, 0 FCS errors |
| Host to board at `--tx-mbps 900` | 2.5% lost (8.7% with traffic both ways) |

Board to host is limited only by the 1 Gb/s system side. Host to board, the
PC's frames arrive back to back at 2.5 Gb/s, faster than `gmii_cdc` drains
its RX FIFO at one byte per 125 MHz cycle; a burst longer than the FIFO
(16 KB at `MAX_FRAME = 9018`) is cut short and counted in `RX_ERR`, even when
the average rate is under 1 Gb/s. The [`2g5full` build](#25g-demo-at-line-rate-2g5full)
has no such limit.

On this link the PCS/PMA also signals GMII carrier extend (`rx_er` high,
`rx_dv` low, `rxd` = `0x0F`) for one cycle right after some frames, about two
a second: an analyzer capture showed it after odd-length multicast frames
from other hosts on the LAN, not after the PC's pings. The MAC ignores
`rx_er` outside a frame, so no frame is affected, but `sfp_counters.py`'s
GMII `rx_er` event count includes these.

### 2.5G demo at line rate (2g5full)

`-tclargs 2g5full` (`LINE_RATE_2G5 = 2`; output in `build_zcu106_2g5full/`)
is the `2g5` build with the MAC, the whole demo and the JTAG-AXI bridge on
`userclk2` at 312.5 MHz: one clock domain, no MMCM, and `gmii_cdc` no longer
limits the rate. The demo gets `CLK_FREQ_HZ = 312_500_000`: PAUSE quanta and
the 1 s blast start delay follow it, and the iperf2 timestamps tick every
312 cycles (0.16% fast). It is not available with `lb`.

```bash
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106.tcl -tclargs 2g5full
vivado -mode batch -source fpga/zcu106/scripts/program_zcu106.tcl -tclargs build_zcu106_2g5full/zcu106_top.bit
python fpga/zcu106/scripts/sfp_perf_test.py --nic <interface> --line-rate 2500
```

Timing: WNS +0.043 ns, WHS +0.010 ns (12,412 LUTs, 20,902 registers). One
register stage on the demo's RX stream was needed: the MAC's RX FIFO reads
its block RAM unregistered, and `net_rx` compares each byte as it arrives.
The `ZCU106-PERF-2G5` simulation runs `tb_zcu106_perf` at 312.5 MHz: blasts
back to back at the 12-byte gap, a line-rate sink, full duplex.

Results with the same copper SFP, switch and PC as above, 2026-12-26:

| | Result |
|---|---|
| Link, ping | link and sync up, no PCS events; ping 10/10 at 32 and 1472 bytes |
| Host to board, unthrottled (1,000,000 frames, host at 1.31 Gb/s) | none lost, 0 MAC RX errors |
| Host to board, unthrottled (5,000,000 frames) | none lost, 0 MAC RX errors |
| Full duplex (500,000 frames each way) | host to board none lost while the board blasts at 2.5G; MAC TX 500,004, RX 500,037, 0 errors |
| Board to host (200,000 frames) | sent in 1.008 s (ideal 0.984 s); the PC received 62% |

The PC cannot show board-to-host at 2.5G, or host-to-board above about
1.3 Gb/s. Its receive path drops frames above 100-130k frames/s,
whatever their size: at 200k frames/s it loses about 40% of 512-byte frames
at 855 Mb/s, the same as 1472-byte frames at 2.5 Gb/s, while below 100k
frames/s nothing is lost. The board's own counters show every blast frame
sent, and the `stream` build below shows the MAC at 100% of 2.5G both ways.

### 2.5G line-rate build

`-tclargs stream` builds `zcu106_stream_top` (output in
`build_zcu106_stream/`) to show the MAC at full 2.5G line rate. It needs the
same SFP0 <-> SFP1 fiber.

```
SFP0 <-> PCS/PMA <-GMII-> eth_mac_sys <-> axis_wide_cdc <-32-bit-> generator / checker 1
 ||fiber                  (312.5 MHz)                   (125 MHz)
SFP1 <-> PCS/PMA <-GMII-> eth_mac_sys <-> axis_wide_cdc <-32-bit-> generator / checker 2
```

Each side is `sfp_stream_node.v`: an
`eth_mac_sys` on `userclk2` (312.5 MHz as system clock and GMII clocks,
`GMII_LINE_RATE = 2500`, both checksum offloads built), `rtl/axis_wide_cdc.v`
for a 32-bit user port on 125 MHz, a generator that sends frames back to back
and a checker that verifies every frame from the other side: header
(including the sending node's ID), length, every payload byte, sequence
number. A gap in the sequence counts as lost frames; a duplicate or
reordered frame counts separately and cannot cancel a gap. Both directions
run at once. The ARP /
ping / UDP-echo demo is not in this build; the `2g5full` build above runs it
at 312.5 MHz.

```bash
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106.tcl -tclargs stream
vivado -mode batch -source fpga/zcu106/scripts/program_zcu106.tcl -tclargs build_zcu106_stream/zcu106_stream_top.bit
python fpga/zcu106/scripts/sfp_stream_test.py                         # 1514, 512, 60 bytes
python fpga/zcu106/scripts/sfp_stream_test.py --lengths 1514 --seconds 600
```

The script runs each frame length for 6 s and reads each checker's byte
count over a 2.147 s window (2^28 cycles of the 125 MHz clock). Line rate
for a frame of L bytes (before the FCS) is 312.5 MB/s x L / (L + 24): FCS,
preamble and the 12-byte gap take the other 24 bytes. A length passes when
every frame sent arrived good, with none bad, lost, duplicated or
reordered, each window shows at least 99% of line rate, each side sent at
least 99% of line rate over the whole run as timed on the host, and no
link drop or GT / MAC reset happened. A reset zeroes the other counters, so
the EIO also has a reset count on the free-running 50 MHz clock. The
script reads the EIO marker and layout before it writes anything, and
refuses other images (the loopback image uses the same control bits
differently).

Results, both directions at once (timing: WNS +0.125 ns, WHS +0.010 ns):

| Frame length | Frame data, each direction | On the wire | Frames each way (6 s) | Bad / lost |
|---|---|---|---|---|
| 1514 B | 2.4610 Gb/s | 2.5000 Gb/s, 100.00% | 1,229,908 | 0 / 0 |
| 512 B | 2.3881 Gb/s | 2.5000 Gb/s, 100.00% | 3,526,623 | 0 / 0 |
| 60 B | 1.7857 Gb/s | 2.5000 Gb/s, 100.00% | 22,606,869 | 0 / 0 |

A 10-minute run at 1514 bytes carried 121,917,865 frames each way at the same
rate, all good, none lost, no link drops: 2.95e12 frame bits without an
error, a bit error rate below 1.02e-12 (95% confidence). That count is 600 s
of line rate (203,186 frames/s), so no reset cut the run short.

These results are from EIO layout 1, before the checker counted duplicates
and reordering apart from loss and before the reset count and the
whole-run rate check. The script now needs a layout 2 bitstream: rebuild
with `-tclargs stream`.

LEDs in this build: 0 SFP0 link, 1 SFP1 link, 2 both GTs reset done,
3 / 4 side 1 / 2 sending, 5 any bad, lost, duplicated or reordered frame
since clear, 6 MACs out of reset, 7 heartbeat.

## Si5328 build

Only used with `-tclargs si5328`. The Si5328 (U20) drives Quad 225
MGTREFCLK1 (pins W10/W9). UG1244 says that is CKOUT1; other board notes say
CKOUT2, so the register list enables both outputs at 125 MHz. The Si5328 has
no non-volatile memory, so `rtl/i2c_init.v` programs it after configuration:

- Bus: PL IIC1 (AH19/AL21) -> TCA9548A U34 at `0x74`, channel 4.
- Mode: free-run from the 114.285 MHz crystal, CKOUT1 = CKOUT2 = 125 MHz. The divider
  values are the ones ARTIQ uses for 125 MHz from the same crystal. The full
  register list is in `rtl/zcu106_si5328_rom.vh`.
- Address: the Linux device tree says `0x69`, while UG1244 says `0x68`.
  The design tries `0x69` first and switches address on every retry. LED 1 on together with LED 0 means the first address was NACKed and
  the retry at the other one succeeded, which is fine.
- The Si5328 can take around 20 s to lock. Until the transceiver reports
  reset done, a watchdog re-pulses the PCS/PMA reset every 2 s.
- IIC1 is shared with the PS I2C1 controller and the board system controller.
  The design waits 1 s after configuration before its first I2C access.
  `i2c_init` cannot detect losing arbitration to another master, so keep
  other I2C1 traffic off the bus until LED 0 is on.

If LED 0 never lights, the I2C writes are not being acknowledged. If LED 0
lights but LED 2 and LED 7 never do, the Si5328 is not producing 125 MHz.
On the test board the loopback build's frequency meter read userclk2 at
125.000 MHz with the Si5328 clock.

## Files

| File | Purpose |
|------|---------|
| `rtl/zcu106_top.v` | Board top: clocks, refclk select (`REFCLK_SI5328`), PCS/PMA, LEDs; SFP1 loopback under `ZCU106_SFP1_LB` |
| `rtl/zcu106_eth_demo.v` | emacZero MAC (GMII) plus the ARP / ICMP / UDP-echo demo |
| `rtl/sfp_lb_tester.v` | Loopback tester: its own MAC, request generator and reply checker |
| `rtl/zcu106_stream_top.v` | 2.5G line-rate build top (`stream`): two PCS/PMA cores, two stream nodes, EIO |
| `rtl/sfp_stream_node.v` | MAC at 312.5 MHz, 32-bit `axis_wide_cdc` port, frame generator and checker |
| `rtl/i2c_init.v` | Power-up I2C register writer with NACK retry |
| `rtl/zcu106_si5328_rom.vh` | I2C write list: mux select and Si5328 registers |
| `constraints/zcu106.xdc` | Pins (from the Vivado ZCU106 board files) and clocks |
| `constraints/refclk_si570.xdc` | Reference clock pins and period, `si570` build |
| `constraints/refclk_si5328.xdc` | Reference clock pins and period, `si5328` build |
| `constraints/sfp1_lb.xdc` | SFP1 pins and the fcapz JTAG clock, `lb` build |
| `scripts/build_zcu106.tcl` | Non-project Vivado build, including IP generation |
| `scripts/program_zcu106.tcl` | Program a bitstream (default `build_zcu106/zcu106_top.bit`) over JTAG |
| `scripts/sfp_lb_test.py` | Run the loopback tests through the fcapz EIO |
| `scripts/sfp_stream_test.py` | Run the 2.5G line-rate test through the fcapz EIO |
| `scripts/sfp_perf_test.py` | Host throughput test against the demo's iperf2 sink and UDP blast |
| `scripts/sfp_counters.py` | Read or clear the MAC statistics and PCS/PMA event counters over JTAG |

The ARP responder and TX arbiter are reused from `fpga/arty_a7/rtl/`.
The I2C sequence is simulated by `ZCU106-I2C-INIT` in `build_and_test.py`.
