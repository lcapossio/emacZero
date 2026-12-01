# ZCU106 SFP Demo (1000BASE-X)

This directory runs emacZero on the AMD ZCU106 (`xczu7ev-ffvc1156-2-e`)
through **SFP cage 0** at 1 Gb/s. It uses the MAC's `PHY_INTERFACE="GMII"`
mode behind the AMD 1G/2.5G Ethernet PCS/PMA IP (1000BASE-X on a GTH
transceiver). The demo answers ARP and ping, echoes UDP on port 9999, and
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

## 10GBASE-R bring-up (work in progress)

A separate design, `zcu106_10g_top`, runs 10GBASE-R (10.3125 Gb/s) on SFP
cages 0 and 1 with no AMD IP: the clean-room PCS in `rtl/pcs10gbr*.v` and the
GTH transceiver primitives (`GTHE4_COMMON`, `GTHE4_CHANNEL`) instantiated
directly, with their own reset sequencer. The two ports are identical
(`zcu106_10g_port.v`: a channel on the shared QPLL0, its clocks and resets,
and `zcu106_10g_lane.v`). In each, two test paths share the PCS and the GT:
raw XGMII test frames (`xgmii_test_gen.v`, `xgmii_test_chk.v`), and, in MAC
mode, Ethernet frames through the 10G MAC system (`rtl/eth_mac_sys_10g.v`: TX
and RX frame FIFOs across to the application clock, the 10G MACs, address
filter, counters and CSRs) from a 64-bit AXIS generator and checker
(`axis_test_gen64.v`, `axis_test_chk64.v`) on a 200 MHz application clock.
Each port's checkers check what its receiver gets: its own frames in a
near-end loopback, the other port's over a fibre from SFP0 to SFP1.

```
one port (zcu106_10g_lane), SFPn = SFP0 or SFP1:
xgmii_test_gen  ------------------------------> pcs10gbr TX -> GTHE4 (10.3125 Gb/s) -> SFPn
axis_test_gen64 (clk_app) -> eth_mac_sys_10g -^
SFPn -> GTHE4 -> pcs10gbr RX -> xgmii_test_chk
                             -> eth_mac_sys_10g -> axis_test_chk64 (clk_app)
```

- QPLL0 of Quad 225 makes 10.3125 GHz from the USER_MGT_SI570 156.25 MHz
  clock (Quad 226 MGTREFCLK1). The clock is connected to the COMMON's
  GTREFCLK00 and Vivado routes it over the south reference clock lines; the
  constraints hold the IBUFDS_GTE4 on the MGTREFCLK1 buffer, and the build
  stops if it moves (see `gthe4_common_10g.v` for what went wrong when the
  south input was chosen by hand). QPLL0REFCLKLOST reads 1 even with QPLL0
  locked in this arrangement; use the lock.
- The GT runs in raw mode: 64-bit TXDATA / RXDATA, 32-bit internal, 8b10b
  and the GT's own 64b66b gearbox off. TXUSRCLK / RXUSRCLK are 322.27 MHz and
  TXUSRCLK2 / RXUSRCLK2 161.13 MHz, from BUFG_GTs. The PCS takes a block 32
  cycles out of 33 (its 66:64 gearbox).
- The GT attributes are the ones a 10.3125 Gb/s raw-mode Transceiver Wizard
  configuration sets, cross-checked against a scratch Wizard project that is
  not kept in the repository. Every attribute that differs from the
  primitive's default is set, grouped by function, in
  `gthe4_channel_10g.v` / `gthe4_common_10g.v`.
- `gt10g_reset.v` sequences the resets on the free-running 50 MHz clock:
  power good, QPLL0 reset and lock, then TX and RX each: GT and PROGDIV
  reset release, user clock running, USERRDY, reset done. It does not wait
  for RXCDRLOCK (UG576 reserves it). Each step times out and retries.
- Both channels (SFP0 on GTHE4_CHANNEL_X0Y10, SFP1 on X0Y11, both in Quad
  225) run on the one QPLL0. Each has its own user clocks and its own reset
  sequencer; only port 0's drives the QPLL0 reset, so a full reset of port
  0 resets both, while a TX / RX restart or full reset of port 1 touches
  port 1 only.
- The application clock `clk_app` (200 MHz) comes from the 300 MHz system
  clock through an `MMCME4_BASE`, unrelated to the transceiver clocks, so
  both of `eth_mac_sys_10g`'s FIFOs really cross clock domains.
- An fcapz EIO on USER3 has a control block and a status block for each
  port. It sets the loopback (none, near-end PCS, near-end PMA), polarities,
  DFE or LPM receiver, TX swing and emphasis, the test path (raw XGMII,
  MAC mode or service mode), the generators and their frame length / gap,
  the laser and resets; it reads the GT and PCS state, block lock, BER counter, lock
  losses, both checkers' counters and frequency meters for TXUSRCLK2,
  RXUSRCLK2 and the reference clock. It also reaches each port's
  `eth_mac_sys_10g` AXI4-Lite CSRs, one access at a time, through
  `axil_cmd_master.v`.

Build, program and test (from the repository root):

```bash
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_10g.tcl
vivado -mode batch -source fpga/zcu106/scripts/program_zcu106.tcl \
    -tclargs build_zcu106_10g/zcu106_10g_top.bit
python fpga/zcu106/scripts/sfp10g_test.py status
python fpga/zcu106/scripts/sfp10g_test.py loop --loopback pma --seconds 10
python fpga/zcu106/scripts/sfp10g_test.py mac --loopback pma --len 60 --seconds 10
python fpga/zcu106/scripts/sfp10g_test.py --sfp 1 mac --loopback pma --len 1514
python fpga/zcu106/scripts/sfp10g_test.py mac --csum --sweep --len 1514 --seconds 10
python fpga/zcu106/scripts/sfp10g_test.py dual --len 60 --seconds 10
python fpga/zcu106/scripts/sfp10g_test.py dual --udp --len 9014 --seconds 10
python fpga/zcu106/scripts/sfp10g_test.py dual --csum --len 9014 --len1 60 --seconds 10
python fpga/zcu106/scripts/sfp10g_test.py fault --len 60
python fpga/zcu106/scripts/sfp10g_test.py --sfp 1 pause --len 1514 --seconds 10
python fpga/zcu106/scripts/sfp10g_test.py --sfp 1 pause --peer --len 1514 --seconds 10
python fpga/zcu106/scripts/sfp10g_test.py service --ip 192.168.10.200 --watch 30
python fpga/zcu106/scripts/sfp10g_test.py csr 0xC0      # read a MAC CSR
```

`loop` restarts the RX path, waits for block lock, runs back-to-back test
frames and passes when every frame comes back good and in sequence with no
lock loss (`--inject` adds one bit error, which must show up as exactly one
bad frame). `mac` does the same through `eth_mac_sys_10g`: frames of
`--len` bytes before the FCS (`--sweep` steps the length from 60 up to it
frame by frame, `--ipg` idles that many 200 MHz cycles between frames),
every byte checked after the RX FIFO. It prints the frame rate against the
line rate for that length and the MAC's own counters, read over the CSR
port, which must agree with the generator and checker. Frames longer than
the RX MAC's 9018-byte jumbo limit must all be counted oversize and
dropped (so `--sweep` and `--inject` take `--len` up to 9014). `csr` reads
or writes one CSR (register map in `docs/registers.md`). `--sfp` picks the
port `loop`, `mac`, `csr` and the resets act on (default 0). `dual` needs a
fibre from SFP0 to SFP1: it runs MAC mode on both ports at once, each sending
`--len` byte frames (port 1 `--len1` if given; `--sweep` makes both sweep
from 60) and checking every byte of the other's, and passes when every
frame each way arrived good and in order and both MACs' counters agree
(TX_FRAMES and TX_BYTES of one equal RX_FRAMES and RX_BYTES of the other, no
error, drop or underrun). Neither generator's traffic is meant for a switch
(the raw frames have no FCS, the MAC frames go to a made-up address at line
rate): use a loopback, or a fibre between the two cages.

`fault` checks link fault signalling over the same fibre. It runs dual
traffic, then inhibits SFP1's transmitter (the GT holds a constant level,
EIO bit `[123]`) for `--off` seconds, darkening SFP1 -> SFP0: neither laser
can be turned off on this board. SFP0 must then report a local fault and
SFP1 a remote fault (STATUS `[3]` / `[4]`), and both generators must be
held off. With the transmitter back on, both faults must clear and the
counters must have counted them (LOCAL_FAULTS, REMOTE_FAULTS). The traffic
is then stopped and drained. Up to there SFP0 -> SFP1, the direction that
stayed lit, must have lost nothing, and SFP1 -> SFP0 only the frames on the
fibre before SFP1 saw the remote fault: one sequence gap of at most 256
frames, and no bad frame. A second traffic window, started and ended idle,
must then deliver every frame sent both ways: the generator, TX_FRAMES,
RX_FRAMES and checker counts equal, with no bad frame, sequence gap or FCS
error. `status` also prints each MAC's link fault state.

`pause` checks 802.3x PAUSE on the `--sfp` port in a loopback (near-end PMA
by default). It runs MAC mode with `--len` byte frames (60..6000) while the
checker takes a beat on only 16 - `--throttle` of every 16 `clk_app`
cycles (EIO `[127:124]`, default 10: 6 in 16, well below line rate). First,
for 1 s without PAUSE, the RX FIFO must overflow (RX_DROP; a throttle the
checker keeps up with at that length fails here). Then automatic
PAUSE is turned on (PAUSE_XOFF leaving room for four frames above it in the
32 KB RX FIFO, PAUSE_XON half of that, `--quanta`, default 1024): the port's
own PAUSE frames come back through the loopback and slow its sender, and
for `--seconds` every frame must arrive good and in order with no RX_DROP.
PAUSE_TX_CNT must equal PAUSE_RX_CNT and be nonzero, TX_FRAMES and RX_FRAMES
must count the PAUSE frames too, and RX_DISCARD must equal PAUSE_RX_CNT: the
lane's MAC has the multicast hash filter with an empty table, so PAUSE
frames stop at the filter. The test reports frame and PAUSE counts. The
transmitter keeps sending during a near-end loopback, so run it on a port
whose fibre is not on a switch.

`pause --peer` sends data in both directions over the same SFP0 to SFP1
duplex fibre as `dual`. The `--sfp` receiver is throttled and sends automatic
PAUSE frames. Its peer honours PAUSE while continuing to receive data.
Only the throttled receiver may send PAUSE. The test compares the PAUSE
counts across the link and requires complete, in-order delivery and zero RX
drops in both directions with PAUSE enabled. Both variants require automatic
PAUSE to be disabled on the tested ports before starting. They restore the
prior PAUSE register settings and leave the generators stopped in test mode.

`service` puts the `--sfp` port in service mode, for a fibre to a 10G
switch with a PC on it. The port's `eth_mac_sys_10g` then carries the demo
L3 stack (`net_service64.v`: ARP responder, ping, UDP echo on port 9999)
instead of the test traffic, at MAC 02:00:00:00:00:01 and the `--ip`
address, which the script writes to the MAC's IP_ADDR register. From the
PC: `ping 192.168.10.200`, or send UDP datagrams to port 9999 and get them
back. `--watch N` prints the MAC's frame counters every second for N
seconds, and `--off` returns the port to the test traffic. Both ports use
the same MAC address, so put only one of them on a switch. The stack runs
one byte per 200 MHz clock; it is a service path, not a throughput test.

`--udp` (with `mac` or `dual`) makes the MAC-mode frames IPv4 / UDP
datagrams: 10.0.0.2 port 5001 to 10.0.0.1 port 5001, `--len` - 42 bytes of
UDP payload, IPv4 header checksum filled in, UDP checksum 0 (none, as RFC
768 allows over IPv4). The checker then checks every IPv4 and UDP header
field, the header checksum and both length fields as well as the payload,
and the script prints the UDP payload rate against the most a 10 Gb/s link
can carry in datagrams of that size: payload / (payload + 66), the 66
being the IPv4, UDP and Ethernet headers, the FCS, the preamble and the
minimum gap. That is 9.571 Gb/s for 1472-byte datagrams (1514-byte frames)
and 9.927 Gb/s for 8972-byte ones (9014-byte frames).

`mac --csum` tests the MAC's checksum offload (both lanes' MACs are built
with `TX_CSUM_OFFLOAD` and `RX_CSUM_OFFLOAD`, off from reset). It sets EIO
`[53]` with `[15]`: the generator sends the IPv4 header checksum XORed
with 0x5555 (wrong in every frame) and 0xBEEF as the UDP checksum, and the checker requires a correct, nonzero
UDP checksum, which it computes itself over each datagram and its
pseudo-header. First, for `--seconds`, CTRL[7] and CTRL[9] are set: the
inserter must correct every frame (all good at the checker) and none may
fail the MAC's own check (RX_ERR_CSUM 0). Then, for 1 s, CTRL[9] alone:
every frame must fail the check and be dropped (RX_ERR_CSUM = RX_DISCARD =
frames sent, nothing at the checker). CTRL is put back after.

`dual --csum` runs those phases on both ports at once over the duplex
fibre. With TX insertion and RX checking enabled on both ports, it checks
peer frame delivery, byte counts and the rate in each direction. With both
TX inserters disabled, each RX must count and discard every frame from
its peer. The script restores both ports' CTRL registers after the test.

Simulated: the reset sequencer against a model of the GT reset handshakes,
both test paths through PCS -> serial loopback -> PCS, and both ports' lanes
with a "fibre" between them, traffic both ways at once (the `gt10g_reset`,
`xgmii_test_loop*`, `mac10g_test_loop` and `mac10g_dual` cocotb suites; the
last two simulate `zcu106_10g_lane` itself, `mac10g_test_loop` also the
checksum test mode).
The GT itself is only tested on the board.

Tested on the board, full-duplex throughput (2026-11-30, SFP0 to SFP1 over
duplex fibre). The Verilog bitstream from `4c0dd80` with XDC fix `8586b42`
met routed timing (WNS +0.356 ns, WHS +0.010 ns). The FPGA traffic generators
ran within 0.12% of 10 Gb/s wire rate in each direction simultaneously.
The 10 s throughput runs had zero frame errors, drops, underruns or lock
losses.

- `dual --len 60 --seconds 10`: 14.87 Mpps and 7.61 Gb/s of Ethernet frames
  including FCS in each direction.
- `dual --udp --len 1514 --len1 9014 --seconds 10`: standard frames from
  SFP0 to SFP1 at 9.880 Gb/s and jumbo frames from SFP1 to SFP0 at
  9.989 Gb/s, including FCS. The host estimated UDP payload rates of 9.581
  and 9.938 Gb/s, within 0.12% of the respective line-rate limits of 9.571
  and 9.927 Gb/s.
- `dual --csum --len 9014 --len1 60 --seconds 10`: checksum insertion and
  checking sustained line rate in both directions. With TX insertion
  disabled, SFP1 discarded all 145,238 jumbo frames and SFP0 discarded all
  15,659,797 minimum frames. On each receiver `RX_ERR_CSUM` matched
  `RX_DISCARD`, and the application-side checker received no frames.
- `fault --len` at 60, 1514 and 9014 bytes: inhibiting SFP1's transmitter
  raised one local fault at SFP0 and one remote fault at SFP1. Both
  generators stopped during the fault and resumed on recovery. SFP0 to
  SFP1 lost zero frames throughout. SFP1 to SFP0 lost 7, 1 and 2 frames
  during the respective cuts, with one FCS error on the cut frame per run.
  After recovery both directions had zero losses, sequence gaps or FCS errors.
- `dual --udp --len 60 --len1 9014 --seconds 120`: all 1,808,496,375 minimum
  frames and 16,815,189 jumbo frames arrived in order, with matching MAC
  byte counts and zero errors, drops, underruns or lock losses. The
  host-timed rates were within 0.65% of the theoretical rates.
- `--sfp 1 pause --len 1514 --seconds 10`: PMA loopback dropped 431,485
  frames with PAUSE disabled. With automatic PAUSE it delivered all
  3,969,737 data frames and counted 441,080 PAUSE frames in each direction
  through the MAC, with zero data drops.
- `--sfp 1 pause --peer --len 1514 --seconds 10`: the throttled SFP1 receiver
  dropped 4,545,209 frames with PAUSE disabled. With PAUSE enabled, SFP1
  sent 576,156 PAUSE frames and SFP0 received all of them. SFP0 to SFP1
  delivered all 5,476,585 data frames and SFP1 to SFP0 all 11,287,923, with
  zero frame errors, drops, sequence gaps or lock losses.

The updated `pause` command passed again on 2026-12-01 with 1514-byte
frames and PAUSE enabled for 10 s. In SFP1 PMA loopback it counted 439,898
PAUSE frames sent and received. In peer mode with SFP0 throttled, SFP0 sent
419,060 PAUSE frames and SFP1 received all of them, with zero PAUSE frames
in the reverse direction. Both tests had zero data drops with PAUSE enabled.

Tested on the board, two ports (2026-11-27, 10GBASE-SR SFP+ in cages 0
and 1, one duplex fibre between them), every run checked frame by frame by
the receiving port's checker and against both MACs' counters (TX_FRAMES =
far RX_FRAMES = frames sent, TX_BYTES = far RX_BYTES, every error, drop and
underrun counter 0, no lock loss):

- `dual --len 60`: 149,920,681 frames SFP0 -> SFP1 and 149,561,963 frames
  SFP1 -> SFP0 in 10 s, both at line rate (14.88 Mpps), at the same time.
- `dual --sweep --len 1514 --len1 9000`: SFP0 sweeps 60..1514 at 99.9 % of
  line rate while SFP1 sweeps 60..9000 at 99.9 %.
- `dual --len 9000`: 9.98 Gb/s of frames each way; `--len 9014 --len1 60`:
  9014-byte frames one way, 64-byte frames at line rate the other.
- `dual --len 1514 --inject`: the injected error is exactly one bad frame
  at SFP1, none at SFP0. `dual --len 60 --lpm` (LPM receivers): line rate
  both ways, all good.
- `dual --udp`, IPv4 / UDP datagrams both ways, every header field, the
  IPv4 checksum and every payload byte checked: 8972-byte datagrams carry
  9.925 and 9.927 Gb/s of UDP payload (the most a 10 Gb/s link can carry at
  that size is 9.927 Gb/s); 1472-byte datagrams 9.56-9.58 Gb/s (at most
  9.571, within the host's timing); 18-byte datagrams at 14.88 Mpps each
  way; sweeps 60..1514 against 60..9014, an injected error, and LPM
  receivers all good. Through one port's PMA loopback: 9.916 Gb/s of UDP
  payload in 8972-byte datagrams.
- Each port alone, near-end PMA loopback: raw test frames at full rate and
  MAC mode at line rate, 64 to 9000 bytes.
- `fault --len 60`, `--len 1514` and `--len 9000`: with SFP1's transmitter
  inhibited, SFP0 reports a local fault and SFP1 a remote fault, and
  neither generator gets a frame out (0 in 1-2 s); both clear and traffic
  resumes when it comes back, each fault counted once. SFP0 -> SFP1 loses
  nothing (201,515,738 of 201,515,738 64-byte frames); SFP1 -> SFP0 loses
  1 to 8 frames in one gap, the ones on the fibre before SFP1 saw the
  remote fault (one cut short, counted as an FCS error); after the
  recovery both directions run clean (no bad frame, gap or FCS error).

Tested on the board, service mode (2026-11-27, SFP0 fibre to a 10G switch,
a PC on the switch at 2.5 Gb/s): `service --ip` with an address on either
of the PC's subnets. The PC resolves the port by ARP and pings it (under
1 ms). UDP echo on port 9999, one datagram at a time and every byte
compared: 18,000 datagrams of 1 to 1472 bytes, none lost or changed,
80-140 us per round trip. A sender that bursts at the PC's line rate loses
datagrams that arrive while a reply is going out (one reply buffer, as on
the 1G demo); 64-byte datagrams at 4,800 per second lost none. The MAC
counted no FCS error, drop or discard.

Tested on the board, PAUSE (2026-11-28, SFP1 near-end PMA loopback):
`pause` at 60, 1514 and 6000 bytes (throttle 10) and at 1514 bytes with
throttle 15. Without PAUSE the RX FIFO dropped 37 to 92% of the frames; with
automatic PAUSE nothing was dropped or out of order, and the sender ran at
99.8 to 100.1% of the throttled checker's rate (3,961,189 1514-byte frames in
10 s, 440,130 PAUSE frames sent, received and discarded at the filter). The
same bitstream ran MAC mode at line rate (60, 1514, 9000 bytes) and service
mode through the switch (ping, 6,000 UDP echoes, none lost or changed).

Tested on the board, checksum offload (2026-11-28, SFP1 near-end PMA
loopback): `mac --csum` at 60 bytes, 149,496,757 frames in 10 s at line
rate, every junk checksum corrected by the inserter and the UDP checksum
of each frame verified by the checker, none failing the MAC's own check;
with the checker alone all 15,517,960 frames failed it and were dropped.
Also `--csum` sweeping 60..1514 and 60..9014 (LPM receiver), 9014-byte
frames (9.98 Gb/s) and an injected error (exactly one bad frame), all at
99.9-100% of line rate. The same bitstream passed `mac`, `mac --udp`,
`loop` and `pause` on SFP1 and service mode on SFP0 through the switch.

Tested on the board, one port (2026-11-26, 10GBASE-SR SFP+ in cage 0,
fibre to a switch):

- Normal mode: QPLL0 lock, both GT paths up, PCS block lock to the switch
  with a BER count of 0 and no lock loss; RXUSRCLK2 reads 161.1363 MHz
  against 161.1325 MHz for TXUSRCLK2 (the switch's clock is about 23 ppm
  off ours). The switch's own frames arrive (counted as bad test frames).
- Near-end PMA loopback, DFE receiver: 156,395,938 back-to-back minimum
  test frames (10 words each) in 10 s, every frame good and in sequence,
  BER count 0. Frame lengths 1, 2, 9, 63, 190 and 255 words, back to back
  and with 5 idle words between frames: all good. An injected payload bit
  error shows up as exactly one bad frame and one bad word. LPM receiver:
  all good. Leaving the loopback, the link to the switch locks again after
  an RX restart.
- MAC mode, near-end PMA loopback, every frame checked byte by byte after
  the RX MAC, no FCS error, TX underrun or sequence gap in any run:
  148,982,816 frames of 60 bytes (64 with the FCS) in 10 s, 14.90 Mpps,
  which is line rate (14.88 Mpps; the excess is the host's timing); 1514
  bytes at 9.89 Gb/s of frames; a 60..2000 byte sweep (every tkeep
  pattern) at line rate; 9000 bytes at 10.0 Gb/s. 16000-byte frames all
  come back flagged oversize, as they must. An injected payload error is
  exactly one bad frame. LPM receiver: all good. Toward the switch, the
  switch's own frames pass the RX MAC's FCS check.
- MAC mode through `eth_mac_sys_10g` (both FIFOs crossing to the 200 MHz
  application clock), near-end PMA loopback, each run checked against the
  MAC's own counters as well (TX_FRAMES = RX_FRAMES = frames sent, byte
  counts equal, every error and drop counter 0): 149,093,038 frames of 60
  bytes in 10 s at line rate; 1514 bytes at 9.90 Gb/s; a 60..2000 byte
  sweep; 9000 bytes at 10.0 Gb/s; 16000-byte frames all counted
  RX_ERR_OVERSIZE and dropped; an injected payload error is exactly one bad
  frame; LPM receiver all good. Every run starts with an RX reset, which
  resets the RX FIFO on both sides: nothing stale comes out after it.

### Vivado clock and CDC review

Vivado 2025.2 derives all four GT output clocks from QPLL0 at a 3.103 ns
period. The XDC renames those clocks and groups only `sfp_refclk` for the
reference-clock meter. The recovered RX clocks still require asynchronous
CDC handling. The fresh routed build on 2026-12-01 cleared the previous
`TIMING-1` and `TIMING-3` findings and met timing with +0.376 ns setup and
+0.010 ns hold slack, zero unconstrained internal endpoints and zero DRC
violations. Both 3 ns per-port RX-to-TX bounds and all eight 4 ns bounds
between the application and GT user clocks retained their endpoint counts.

The new bitstream passed two 5 s fibre smoke tests. `dual --csum --len 60
--len1 9014 --seconds 5` ran at 99.99% of line rate in both directions and
discarded all 15,772,777 intentionally bad-checksum frames with TX insertion
disabled. `--sfp 1 pause --peer --len 1514 --seconds 5` counted 210,158 PAUSE
frames at both ends and zero data drops with automatic PAUSE enabled.

- `CDC-1` and `CDC-15` include distributed statistics FIFO paths and the
  received PAUSE quanta. The FIFO reads are qualified by synchronized Gray
  pointers. The PAUSE timer samples the held quanta after the synchronized
  receive toggle and its delay stages. These paths retain the 4 ns and 3 ns
  datapath bounds, respectively.
- `CDC-6` includes Gray pointers and event counters, plus quasi-static MAC
  and PAUSE configuration buses. The configuration protocol keeps settings
  stable around use. Automatic PAUSE latches its settings at enable and
  delays their use while they settle.
- The EIO findings include debug counter sampling (`CDC-10`, `CDC-11`),
  static generator and checker settings, and the CSR request bundle. The
  host holds CSR payload stable across its synchronized request toggle and
  handshake. All 30 `CDC-13` findings come from the test-only EIO throttle
  driving RX FIFO BRAM enables. Set that throttle with traffic stopped.
- The four MAC reset paths reported as `CDC-10` and `LUTAR-1` combine the
  application and GT resets for asynchronous assertion. Release goes
  through application-domain synchronizers. The reports retain these
  findings and the general `TIMING-9` CDC warning.

Clock groups take precedence over datapath-only timing bounds.
[AMD UG903](https://docs.amd.com/r/2025.2-English/ug903-vivado-using-constraints/Recommended-Asynchronous-Clock-Groups-Constraints)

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
| `rtl/i2c_init.v` | Power-up I2C register writer with NACK retry |
| `rtl/zcu106_si5328_rom.vh` | I2C write list: mux select and Si5328 registers |
| `constraints/zcu106.xdc` | Pins (from the Vivado ZCU106 board files) and clocks |
| `constraints/refclk_si570.xdc` | Reference clock pins and period, `si570` build |
| `constraints/refclk_si5328.xdc` | Reference clock pins and period, `si5328` build |
| `constraints/sfp1_lb.xdc` | SFP1 pins and the fcapz JTAG clock, `lb` build |
| `scripts/build_zcu106.tcl` | Non-project Vivado build, including IP generation |
| `scripts/program_zcu106.tcl` | Program a bitstream (default `build_zcu106/zcu106_top.bit`) over JTAG |
| `scripts/sfp_lb_test.py` | Run the loopback tests through the fcapz EIO |
| `scripts/sfp_perf_test.py` | Host throughput test against the demo's iperf2 sink and UDP blast |
| `scripts/sfp_counters.py` | Read or clear the MAC statistics and PCS/PMA event counters over JTAG |
| `rtl/zcu106_10g_top.v` | 10GBASE-R top: clocks, QPLL0, two ports, fcapz EIO, LEDs |
| `rtl/zcu106_10g_port.v` | One SFP port: GT channel, user clocks, reset sequencer, lane, EIO status block |
| `rtl/zcu106_10g_lane.v` | One port short of the GT: PCS, raw XGMII and MAC-mode test paths, CSR access |
| `rtl/gthe4_common_10g.v` | `GTHE4_COMMON` with QPLL0 at 10.3125 GHz from 156.25 MHz |
| `rtl/gthe4_channel_10g.v` | `GTHE4_CHANNEL` in 10.3125 Gb/s raw mode, 64-bit data |
| `rtl/gt10g_reset.v` | GT reset sequencer (QPLL0, TX, RX) |
| `rtl/xgmii_test_gen.v` | 64-bit XGMII test frame generator |
| `rtl/xgmii_test_chk.v` | Checker for those frames: good / bad / sequence gaps / bad words |
| `rtl/axis_test_gen64.v` | 64-bit AXIS Ethernet test frame source for the 10G MAC: test frames or IPv4 / UDP datagrams (length sweep, error inject) |
| `rtl/axis_test_chk64.v` | Checker for those frames after the RX MAC: every byte, length, sequence, tuser; IPv4 / UDP headers and checksum |
| `rtl/axil_cmd_master.v` | One AXI4-Lite access per toggle of a request bit, for CSRs reached from the EIO |
| `constraints/zcu106_10g.xdc` | Pins, GT placement (SFP0, SFP1) and clocks of the 10G design |
| `scripts/build_zcu106_10g.tcl` | Non-project Vivado build of the 10G design (no IP) |
| `scripts/sfp10g_test.py` | Status, loopback and SFP0 <-> SFP1 tests of the 10G design over the fcapz EIO |

The ARP responder and TX arbiter are reused from `fpga/arty_a7/rtl/`.
The I2C sequence is simulated by `ZCU106-I2C-INIT` in `build_and_test.py`.
