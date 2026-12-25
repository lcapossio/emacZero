# ZCU106 SFP Demo (1000BASE-X)

For the Opsero Ethernet FMC Max on HPC0, see the [SGMII target](#opsero-ethernet-fmc-max-sgmii).
For the Opsero Ethernet FMC and Robust Ethernet FMC on HPC0, see the
[RGMII target](#opsero-ethernet-fmc-rgmii).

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

## Opsero Ethernet FMC Max (SGMII)

This target connects emacZero to port 0 of the OP080 on the ZCU106 HPC0
connector (J5). The AMD PCS/PMA runs in SGMII MAC mode on GTH channel
`X0Y14`, with a 125 MHz reference from the FMC. The DP83867 handles the
1000BASE-T copper link. The bitstream supports 1 Gb/s full duplex and
advertises only that mode. The other three PHYs are held in reset.
[Opsero OP080 pinout](https://docs.opsero.com/op080/datasheet/pin-configuration/) ·
[AMD ZCU106 guide, Table 3-38](https://docs.amd.com/api/khub/documents/FiJhhOVPF8Ijqstd8bPc6A/content#page=106) ·
[AMD SGMII MAC mode](https://docs.amd.com/r/en-US/pg047-gig-eth-pcs-pma/Using-the-SGMII-MAC-Mode-to-Interface-to-an-External-BASE-T-PHY-with-SGMII-Interface)

### Build and offline verification

From the repository root with Vivado 2025.2:

```bash
git submodule update --init -- fcapz
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_sgmii.tcl
```

The script prints the bitstream path under `build_zcu106_opsero_sgmii/`.
The same directory contains routed timing, clock, bus-skew, CDC and DRC
reports. The SGMII and RGMII builds both require setup, hold, pulse width,
and internal clock coverage checks to pass before generating a bitstream.
Both also check the 8 ns bus-skew limit and complete pointer width for
all 12 fcapz FIFO crossings.
The Vivado 2025.2 offline build on 2026-12-03 generated a
bitstream with +2.291 ns setup slack, +0.010 ns hold slack, zero
unconstrained internal endpoints, and zero DRC errors. The DRC report
lists one warning for unloaded nets. The CDC report flags the combined
asynchronous assertion of the GMII reset, which releases through three
flip-flops, and crossings in the fcapz debug logic. The routed report
retains the debug FIFO timing and skew bounds.

Run the portable checks with Python and Icarus Verilog (`iverilog` and
`vvp`) available on PATH.

```bash
python build_and_test.py --opsero-only
```

The runner executes one simulation at a time. It covers both Opsero PHYs
over Clause 22 MDC/MDIO, MAC loopback and error handling, GMII and RGMII
UDP throughput, and the Python status and throughput tools. The standard
test suite also runs these checks.

### Board preflight and PHY loopback

The on-board loopback and switch results are pending.

1. With the carrier powered off, fit the OP080 to HPC0/J5 and leave P0
   uncabled. After power-on, confirm **VADJ = 1.8 V** using the ZCU106
   system controller before programming. This is the voltage used by the
   bitstream's `LVCMOS18` FMC pins. Both FMC regulator power-good signals
   must assert before the design releases P0 reset. The MDIO sequencer
   also enables DP83867 mirror mode for Rev A compatibility.
   [ZCU106 VADJ control](https://docs.amd.com/api/khub/documents/FiJhhOVPF8Ijqstd8bPc6A/content#page=116) ·
   [OP080 PHY programming](https://docs.opsero.com/op080/guides/programming/)
2. Set the PL user DIP switch 0 high. In Vivado Hardware Manager, match the
   JTAG cable serial to the carrier checked above and copy its full target
   string from `get_hw_targets` into the shell variable `target`. Program
   with that target and a supported JTAG frequency of 10 MHz or less. DIP0
   high selects DP83867 near-end digital loopback with forced 1G SGMII. The
   test sends 1024 alternating 64- and 1518-byte Ethernet frames, verifies
   each returned payload and frame boundary, and fails on FCS errors, missing frames,
   or unexpected data. Use JTAG after the test stops.
   [DP83867 loopback and register map](https://www.ti.com/lit/ds/symlink/dp83867e.pdf)

```bash
vivado -mode batch -source fpga/zcu106/scripts/program_zcu106.tcl -tclargs path/to/zcu106_opsero_sgmii_top.bit "$target" 10000000
python fpga/zcu106/scripts/opsero_sgmii_status.py --expect loop
```

The status command reports PHY ID, power, and MDIO setup on fcapz USER2,
PCS and loopback results on USER3, and MAC counters on USER4. It defaults
to a local `hw_server` on port 3121 and accepts `--host` for a remote
server. The fcapz transport selects by FPGA part name. Use a server that
exposes only the selected ZCU106 and check the 10 MHz JTAG limit when
reconnecting. Read the loopback result before clearing the MAC counters.
Use `--phy-only` if the GMII clock is unavailable.

| PL LED | Signal |
|--------|--------|
| 0 | Both OP080 regulator power-good signals high |
| 1 | PHY configuration readback passed |
| 2 | PHY management error |
| 3 | GMII reset released |
| 4 | Traffic enabled |
| 5 | Loopback test finished |
| 6 | Loopback test failed |
| 7 | Missing PCS clock enable during a frame |

### One-port switch test

Set DIP0 low to reset and reconfigure the PHY and PCS for normal operation.
Connect only P0 to the switch and attach a wired gigabit host to the same
isolated segment. Confirm 1 Gb/s full duplex on the switch and host. Give
the host a static address on `192.168.137.0/24` such as `192.168.137.1`.
The FPGA uses `192.168.137.200`. Ping it and run the mixed-payload UDP echo
check. Then clear the MAC counters and record the pre-test status.

```bash
python fpga/zcu106/scripts/opsero_sgmii_status.py --expect switch
ping 192.168.137.200
python fpga/zcu106/scripts/sfp_perf_test.py --tests echo --count 1024
python fpga/zcu106/scripts/opsero_sgmii_status.py --expect switch --clear-mac
python fpga/zcu106/scripts/sfp_perf_test.py --tests duplex --strict --min-duplex-seconds 60 --count 5040000 --nic <interface>
python fpga/zcu106/scripts/opsero_sgmii_status.py --expect switch --mac
```

The duplex test uses 1472-byte UDP payloads and checks endpoint sequence
bounds, loss, reordering, and traffic and error counts on the selected host
NIC. It requires at least 99% of the theoretical wire rate, approximately
947.5 Mb/s of payload per direction. Host-to-FPGA timing runs until the
FPGA confirms receipt. For FPGA-to-host traffic, the test also uses the
FPGA's packet timestamps and the trigger-to-last-receipt interval after
allowing for the programmed start delay. These checks keep time spent in
the host receive queue from inflating the measured rate or overlap.
The burst is about 62 s at line rate to cover the demo's initial 1 s delay
and still require 60 s of overlap. Check for zero increases in the FPGA
MAC error counters and in SGMII `rx_error_cycles`, which counts GMII RX_ER
while the traffic gate is open. Use the UDP endpoint counters for
throughput because the MAC byte CSRs saturate on a long run. Repeat
the ping and echo check after disconnecting and reconnecting P0.

### Four-port SGMII on HPC0

The OP080 target has a PCS/PMA and an emacZero UDP endpoint for each
1 Gb/s full-duplex port. P0 supplies the shared GT and GMII clocks
from the 125 MHz FMC reference. Board-level reset controls the shared
logic. Each port resets and starts its own MAC and auto-negotiation as
its PHY becomes configured. Four DP83867 controllers share one Clause
22 MDIO master with round-robin grants.

| Port | HPC0 lane | GTHE4 channel | FPGA TX P/N | FPGA RX P/N | PHY address | MAC address | IPv4 address |
| --- | --- | --- | --- | --- | --- | --- | --- |
| P0 | DP0 | X0Y14 | R6 / R5 | R2 / R1 | `0x01` | `02:00:00:00:00:01` | `192.168.137.200` |
| P1 | DP1 | X0Y13 | T4 / T3 | U2 / U1 | `0x03` | `02:00:00:00:00:02` | `192.168.137.201` |
| P2 | DP2 | X0Y15 | N6 / N5 | P4 / P3 | `0x0c` | `02:00:00:00:00:03` | `192.168.137.202` |
| P3 | DP3 | X0Y12 | U6 / U5 | V4 / V3 | `0x0f` | `02:00:00:00:00:04` | `192.168.137.203` |

[OP080 pinout and PHY addresses](https://docs.opsero.com/op080/datasheet/detailed-description/) ·
[Opsero carrier pins](https://github.com/fpgadeveloper/ethernet-fmc-max-ps-gem/blob/main/Vivado/src/constraints/zcu106_hpc0.xdc) ·
[Opsero GT locations](https://github.com/fpgadeveloper/ethernet-fmc-max-ps-gem/blob/main/Vivado/src/bd/gt_locs.tcl)

From the repository root, build or run the portable Opsero tests with
the following commands.

```bash
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_sgmii_4port.tcl
python build_and_test.py --opsero-only
```

The initial four-port Vivado 2025.2 build on the XCZU7EV routed all four GT
channels with zero routing and DRC errors. Its setup, hold, and pulse-width
slack were +2.361 ns, +0.010 ns, and +0.543 ns.

DIP0 selects cable-free PHY loopback on all four ports. P0 uses MII loopback
and keeps its DP83867 running on mode changes because its 25 MHz CLK_OUT
feeds the other three PHYs. P1 through P3 use near-end digital loopback.
LED bits 0 through 3 indicate ready lanes P0 through P3, and bits 4 through
7 indicate the corresponding lane faults. The four-port image provides
read-only JTAG PHY and link snapshots and per-lane UDP statistics.

```bash
python fpga/zcu106/scripts/opsero_sgmii_status.py --fmc-port 0 --expect loop
python fpga/zcu106/scripts/opsero_sgmii_status.py --fmc-port 0 --expect switch
python fpga/zcu106/scripts/sfp_perf_test.py --board 192.168.137.200 --tests echo --count 1024
```

For board bring-up, check the 1024-frame loopback on each port before
changing DIP0 to switch mode. Then verify one port at a time with its
own IP address and a switch link. The final hardware test is simultaneous
bidirectional traffic on all four ports with peer capacity for 4 Gb/s in
each direction. Record loss, payload rate and SGMII errors per port.

### Four-port Layer 2 switch

Build the learning-switch image from the repository root.

```bash
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_sgmii_4port.tcl -tclargs switch
python fpga/zcu106/scripts/opsero_sgmii_status.py --fmc-port 0 --learning-switch --expect switch
```

The image forwards standard-size Ethernet frames between four 1 Gb/s
full-duplex ports in one forwarding domain. It preserves 802.1Q and 802.1ad
tags up to 1522 wire bytes. It learns source MAC addresses,
ages entries after 300 seconds, and floods group traffic and unknown
destinations to eligible ports. Link-local bridge control addresses are
filtered. Each ingress stores validated frames in an 8 KiB byte ring with
32 frame descriptors, so short frames share space with long frames. Egress
arbitration is round-robin over the eligible ingress heads. A congested
egress can delay the other traffic behind that ingress head. If the ingress
queue fills, the switch drops whole incoming frames and increments its
drop counter. Use it in a loop-free topology.

DIP0 still runs the cable-free PHY test, with all four ports excluded from
forwarding in that mode. Loss of the PCS link flushes that lane's MAC FIFOs
while the PCS keeps negotiating. Stop traffic before reading the JTAG diagnostics.
The drop counter counts discarded frames presented to the switching fabric.
The transmit counter exposes the low 23 bits of completed transfers into
that port's MAC.

Vivado 2025.2 routed the switch with setup, hold, and pulse-width slack of
+2.330 ns, +0.011 ns, and +0.537 ns and zero routing or DRC errors. The
Opsero simulation suite checks four-way frame forwarding, sequence and
payload integrity, FCS, interframe gaps, mixed-size traffic, link-loss
recovery, and PHY-loopback isolation.
Board traffic and aggregate throughput measurements are pending.

## Opsero Ethernet FMC (RGMII)

This target implements port 0 of the **OP031-1V8** or **OP041-1V8** on HPC0
(J5). It uses emacZero's native RGMII interface at 1 Gb/s full duplex and
holds the other three PHYs in reset. The Marvell 88E151x at MDIO address 0
advertises 1 Gb/s full duplex in switch mode. The FPGA forwards edge-aligned
125 MHz TXC. The PHY delays its TX sampling clock and supplies centered RXC.
Calibrated FPGA delays on RX data and control compensate for RXC clock
insertion. The MAC waits for calibration before starting. The build
checks both edges of RX and TX against the Marvell timing tables. The
constraints budget 0.2 ns for board clock-to-data skew in each direction.
Opsero lists less than 0.1 inch of clock-to-data trace-length difference
on P0 for both cards.
[OP031 pinout and trace lengths](https://docs.opsero.com/op031/datasheet/pin-configuration/#net-lengths) ·
[OP041 pinout and trace lengths](https://docs.opsero.com/op041/datasheet/pin-configuration/#net-lengths) ·
[Opsero skew guidance](https://docs.opsero.com/op041/guides/rgmii-timing/) ·
[Marvell 88E151x datasheet, §4.10](https://www.marvell.com/content/dam/marvell/en/public-collateral/phys-transceivers/marvell-ethernet-phys-alaska-88e151x-datasheet.pdf#page=148) ·
[AMD SelectIO reset sequence](https://docs.amd.com/r/en-US/ug571-ultrascale-selectio/Component-Mode-Reset-Sequence)

### Build and offline checks

```bash
git submodule update --init -- fcapz
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_rgmii.tcl
```

Vivado prints the bitstream path under `build_zcu106_opsero_rgmii/`.
The same build directory includes separate RGMII RX and TX setup and hold
timing reports, as well as the design timing, CDC and DRC reports. Signoff
checks the minimum and maximum delays on both clock edges for all five
lanes in each direction. If the routed RX interface misses timing, the
build centers the fixed input delays within the supported range and checks
timing again. The 2026-12-03 Vivado 2025.2 build met setup, hold, and
pulse-width timing with zero bitstream DRC errors. Worst RX setup and hold
slack were +0.341 ns and +0.337 ns. Worst TX setup and hold slack were
+0.005 ns and +0.402 ns. All 12 FIFO crossings met the bus-skew limit.

The [portable checks](#build-and-offline-verification) cover PHY page
selection, skew readback, delayed and stuck reset, speed rejection, and
recovery from loopback. The loopback bench also checks frame corruption
and recovery after RXC stops.

The UDP throughput bench runs in switch mode with simulated peer RX
clocks about 90 ppm faster and slower than the FPGA's 125 MHz clock. It
checks MTU and minimum-sized frames, FCS, a 12-byte inter-frame gap,
overlapping TX and RX, and MAC and UDP counters through the RGMII DDR
pins. The peer model applies the PHY's sampling delay to the FPGA's
edge-aligned TX.

### RGMII board test

Switch-mode traffic is validated on hardware. PHY loopback, link
recovery after reconnecting P0, and host-to-FPGA traffic at line rate
are not yet validated.
[Board results](#rgmii-board-results)

With the carrier powered off, fit the
1.8 V card on HPC0 and leave P0 uncabled. After power-on confirm **VADJ =
1.8 V**, set the PL user DIP0 high, and program the RGMII bitstream. Match
the JTAG cable serial to this carrier and set `target` to its full Vivado
target string as in the [SGMII preflight](#board-preflight-and-phy-loopback).
Use JTAG at 10 MHz or less. The sequencer sets and verifies both PHY clock
delays and 1 Gb/s loopback speed, then enables Marvell system-interface loopback.
The test checks 1024 alternating 64- and 1518-byte frames through the FPGA
and PHY. Wait for PL LED 5 before reading the result.
[ZCU106 VADJ control](https://docs.amd.com/api/khub/documents/FiJhhOVPF8Ijqstd8bPc6A/content#page=116)

```bash
vivado -mode batch -source fpga/zcu106/scripts/program_zcu106.tcl -tclargs path/to/zcu106_opsero_rgmii_top.bit "$target" 10000000
python fpga/zcu106/scripts/opsero_sgmii_status.py --interface rgmii --expect loop
```

DIP0 low reruns PHY setup for normal negotiation. Connect only P0 to the
switch and verify that it negotiates 1 Gb/s full duplex. The demo uses
`192.168.137.200`. Run the [one-port switch checks](#one-port-switch-test)
using `--interface rgmii` with each status command. The UDP commands are
the same for both cards. Check for zero increases in the FPGA MAC error
counters. A link drop resets frame state and the MAC counters, so collect
the post-test counters before disconnecting P0.

### RGMII board results

On 2026-12-13 a Vivado 2025.2 build of this branch was tested on a ZCU106
with a 1.8 V Opsero RGMII card on HPC0, programmed over JTAG at 10 MHz
with DIP0 low. Routed signoff reported WNS +0.005 ns, WHS +0.010 ns,
WPWS +0.437 ns, and all 12 bus-skew constraints met. P0 connected to a
managed 2.5G switch port with 802.3x flow control off. The host, a
Windows PC with an Intel I226-V, linked to the switch at 2.5 Gb/s. The
demo IP CSR (0x40) was rewritten over JTAG to put the FPGA on the
switch's existing subnet.

| Check | Result |
|-------|--------|
| PHY ID and link | 88E1512 (0x0141/0x0DD1), 1 Gb/s full duplex, RX delay calibrated, RXC seen |
| `--expect switch` status | Pass |
| Ping | 10/10, under 1 ms |
| UDP echo, 1024 mixed-size payloads | Pass |
| Strict duplex, FPGA to host, 5,040,000 × 1472 B | Pass: 957.0 Mb/s payload (100.00% of line rate), 0 lost, 0 gaps, 0 reordered, 0 host NIC errors |
| Strict duplex, host to FPGA | Not validated (see below) |
| FPGA MAC RX errors (bad, align, overflow, oversize) | 0 in every run |

The host-to-FPGA direction lost 13% of frames unpaced and 4% at
`--tx-mbps 954`. In both runs the FPGA MAC RX frame count matched the
UDP sink count with zero MAC RX errors. The host NIC reported every
frame sent with zero TX errors. The switch therefore dropped the frames:
the 2.5 Gb/s host bursts above 1 Gb/s, and with flow control off the
switch drops the excess at the FPGA port. A valid run needs a host link
limited to 1 Gb/s, such as a direct cable or a gigabit switch, as the
[one-port switch test](#one-port-switch-test) specifies.

| PL LED | Signal |
|--------|--------|
| 0 | Carrier MMCM locked |
| 1 | PHY setup verified |
| 2 | PHY management error |
| 3 | Copper 1 Gb/s full-duplex link |
| 4 | MAC out of reset |
| 5 | Loopback test finished |
| 6 | Loopback test failed |
| 7 | PHY RXC observed since the MAC left reset |

### Four-port RGMII on HPC0

This target uses all four ports of the OP031-1V8 or OP041-1V8 on HPC0.
Each port has its own RGMII bus, MDIO bus and PHY reset. Each 88E151x
sits at MDIO address 0 on its own bus. Every port runs the single-port
PHY sequencer, fixed calibrated I/O delays, and an emacZero MAC at
1 Gb/s full duplex. One grouped IDELAYCTRL is replicated by Vivado
into banks 67 and 68.

| Port | RXC pin | Bank | MAC address | Endpoint IPv4 address |
| --- | --- | --- | --- | --- |
| P0 | F17 (LA00_CC, global clock) | 67 | `02:00:00:00:00:01` | base |
| P1 | H18 (LA01_CC, not global clock) | 67 | `02:00:00:00:00:02` | base + 1 |
| P2 | F11 (LA17_CC, global clock) | 68 | `02:00:00:00:00:03` | base + 2 |
| P3 | D11 (LA18_CC, not global clock) | 68 | `02:00:00:00:00:04` | base + 3 |

[Opsero ZCU106 HPC0 pins](https://github.com/fpgadeveloper/ethernet-fmc-zynq-gem/blob/master/Vivado/src/constraints/zcu106_hpc0.xdc)

On ZCU106, the LA01_CC and LA18_CC clock pins of P1 and P3 are not
global-clock pins, so their RXC reaches the BUFG through fabric routing.
That route takes about 1.2 ns at the slow corner and 0.5 ns at the fast
corner, whatever BUFGCE in the clock region is used. With the PHY's RX
clock delay on, the spread leaves no valid window. P1 and P3 therefore
run with the PHY's RX clock delay off. Their RXC is edge-aligned with
the data, within the RGMII v2.0 skew of ±0.5 ns. The routed RXC
insertion delay places the sampling edge in the data window, and the
data go straight to the IDDRs with no delay cells. The ±0.5 ns figure
comes from the RGMII v2.0 specification. It has not yet been checked
against the 88E1512 datasheet's figure with the RX clock delay off. The
build places the P1 and P3 BUFGs in the I/O bank's clock region, as
Opsero's ZCU106 design does.

After routing, the build balances setup and hold on every port. P1 and
P3 have no RX delay to adjust, so the build tries three clock roots for
each, re-routes its RXC, and keeps the root with the larger worst-case
slack. It moves the RX data delay on P0 and P2 and the TXC delay on every
port. It then checks both clock edges of every RX and TX lane against the
PHY timing.

The delay cells calibrate against the 300 MHz system clock, which
reaches IDELAYCTRL through a BUFG. 300 MHz is the lowest reference that
IDELAYCTRL accepts, so the pulse-width report shows zero slack on its
REFCLK period check. That is the limit itself, not a timing failure.

```bash
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_rgmii_4port.tcl
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_rgmii_4port.tcl -tclargs ip 192.168.1.200
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_opsero_rgmii_4port.tcl -tclargs switch
```

The first command builds four independent UDP endpoints at
`192.168.137.200` to `.203`. The image's JTAG-AXI bridge only reads, so
the address cannot be changed at run time. Instead, `ip A.B.C.D` sets P0's
address at build time, and P1 to P3 take the next three. The last command
builds the [four-port Layer 2 switch](#four-port-layer-2-switch) with the
RGMII lanes. Its forwarding, buffering and flow behavior are the same as in
the SGMII switch. DIP0 selects cable-free PHY loopback on every port, and
the switch excludes every port from forwarding while DIP0 is set. LED bits 0
to 3 show ready ports P0 to P3, and bits 4 to 7 show their faults.

```bash
python fpga/zcu106/scripts/opsero_sgmii_status.py --interface rgmii --fmc-port 1 --expect loop
python fpga/zcu106/scripts/opsero_sgmii_status.py --interface rgmii --fmc-port 1 --learning-switch --expect switch
```

Do not connect two switch ports to the same LAN. That forms a forwarding
loop, and this switch runs no spanning tree.

Both images read each port's MAC counters through an fcapz JTAG-AXI
bridge on USER4 (`rtl/fmc_csr_read_mux.v`). Port N's CSRs sit at
0x100 * N. The bridge only reads, because each lane's address setup owns its
MAC's write channel. A write gets SLVERR, and so does a read of a port whose
MAC is held in reset, for example a port with no cable. The counters cannot
be cleared, so compare two readings.

```bash
python fpga/zcu106/scripts/opsero_sgmii_status.py --interface rgmii --fmc-port 1 --mac
```

In the endpoint image the MAC counts only frames that pass its destination
address filter. Frames that fail it, such as multicast or another host's
unicast flooded by a LAN switch, are counted nowhere, not even as FCS
errors. Switch ports receive every frame. In the switch image, read the
counters with `--learning-switch --mac`.

The `OPSERO-RGMII-4PORT-ENDPOINT` and `OPSERO-RGMII-4PORT-SWITCH`
simulations drive each lane's MDIO bus from its own PHY model, through
the DDR pins. Each peer runs on its own RXC phase. The endpoint test
checks per-port loopback and ARP replies for each port's own address. The
switch test checks loopback isolation, broadcast and unicast forwarding
with sequence and payload checks, VLAN-tagged full-size frames, FCS drop,
and a copper link loss on one port that leaves the other three forwarding.
Both tests read each port's CSRs through the read mux. They check the
per-port MAC address, the RX error count (one FCS error on P0 in the switch
test), and SLVERR for writes, addresses past P3 and a port held in reset.

Routed results (Vivado 2025.2, 300 MHz delay reference). Each cell gives
the worst setup / hold slack over all lanes and both clock edges of the
port, after centering, with the final delay or P1/P3 clock root.

| Port | Endpoint RX | Endpoint TX | Switch RX | Switch TX |
| --- | --- | --- | --- | --- |
| P0 | 0.244 / 0.244 ns, 909 ps | 0.185 / 0.184 ns, TXC 97 ps | 0.341 / 0.337 ns, 585 ps | 0.185 / 0.184 ns, TXC 97 ps |
| P1 | 0.180 / 0.184 ns, root X1Y3 | 0.172 / 0.172 ns, TXC 41 ps | 0.180 / 0.184 ns, root X1Y3 | 0.172 / 0.172 ns, TXC 41 ps |
| P2 | 0.247 / 0.246 ns, 885 ps | 0.194 / 0.192 ns, TXC 55 ps | 0.247 / 0.246 ns, 885 ps | 0.194 / 0.192 ns, TXC 55 ps |
| P3 | 0.170 / 0.186 ns, root X1Y4 | 0.201 / 0.199 ns, TXC 153 ps | 0.170 / 0.186 ns, root X1Y4 | 0.201 / 0.199 ns, TXC 153 ps |

The build picks P1's and P3's roots from trial routes, then routes again.
The endpoint build that produced the board results below, through
2026-12-23, routed P3 at X1Y5 with 0.213 / 0.101 ns, P0 at 0.341 / 0.337 ns
and P2 at 0.222 / 0.222 ns.

Both images meet timing with WNS +0.170 ns and WHS +0.011 ns. These worst
paths are the RGMII input windows, which are fixed by the PHY's timing, not
by logic depth. RGMII at 1 Gb/s fixes the MAC clock at 125 MHz, and the
logic inside that clock domain has +1.863 ns of setup slack in the endpoint
image and +2.549 ns in the switch image.

The endpoint image uses 25,362 LUTs (11%), 23,683 registers (5%) and
56 block RAM tiles. Before `udp_echo` kept its buffer in LUT RAM it used
43,660 LUTs and 74,036 registers. The switch image uses 14,005 LUTs, 14,748
registers and 52 block RAM tiles. The switch's three per-destination copies
of each ingress ring take 24 of those tiles, and the JTAG debug cores take
about 3,700 registers in each image.

Board results (2026-12-20, endpoint image with `ip 192.168.1.210`, built
before the JTAG-AXI bridge was added). Each
port was cabled to a LAN switch, two at a time, with the host on the same
switch over a 2.5 Gb/s link. All four ports link at 1000 Mb/s full duplex.
Every port passes ping with 1472-byte payloads and `sfp_perf_test.py --tests
echo` (2000 payloads on P0 and P2, 20,000 on P1 and P3). The table gives
`sfp_perf_test.py` results with 1,000,000 1472-byte payloads per test.

| Test | P0 | P1 | P2 | P3 |
| --- | --- | --- | --- | --- |
| FPGA -> host | 957.1 Mb/s, 0 lost | 957.1 Mb/s, 0 lost | 957.1 Mb/s, 0 lost | 957.1 Mb/s, 0 lost |
| host -> FPGA, paced to 900 or 940 Mb/s | 0 lost | 0 lost; one run lost 593 in the switch | 0 lost | 0 lost; some runs lost 0.02-0.8% in the switch |
| host -> FPGA, unpaced | 51% lost | 35% lost | 31% lost | 31% lost |

All FPGA -> host runs reached 100% of line rate.

Host-to-FPGA losses happen in the switch: the host sends in bursts above
1 Gb/s and the switch runs without flow control. For each lossy run checked
(P0 duplex, P1 at 900 Mb/s, P3 at 940 Mb/s), the frames the switch sent to
the port matched the FPGA's count apart from a few broadcast frames. For
example, on P3 the switch sent 992,102 frames and the FPGA counted 992,090
test packets. So P1 and P3, with the PHY's RX clock delay off, receive
every frame the switch delivers at line rate. This board result does not
replace a check of the ±0.5 ns skew against the 88E1512 datasheet.

A longer soak sent 50,000,000 host-paced frames to each of P1 and P3. The
switch delivered 48,558,331 frames to P1 and 49,349,521 to P3; the
FPGA counted 48,557,317 and 49,348,707 test packets. The differences (1,014
and 814) include the LAN's broadcast frames, which the FPGA receives but
does not count. So at most about 2 in 100,000 frames could have been lost
in the FPGA. With P1 and P3 transmitting together at line rate, the switch
counted 1,000,001 good frames from each port: the 1,000,000 test frames and
one stats reply.

The image with the bridge (2026-12-23, same address and cabling, built
before the `udp_echo` change) passes
ping and 20,000-payload echo on P1 and P3. A second 50,000,000-frame soak
read the MAC counters before and after each port's run.

| Count | P1 | P3 |
| --- | --- | --- |
| Frames the switch sent to the port | 47,926,286 | 47,935,144 |
| MAC RX frames other than broadcast | 47,925,720 | 47,934,397 |
| Test packets the FPGA counted | 47,925,689 | 47,934,373 |
| Other unicast frames received, and replies sent | 31, 31 | 24, 24 |
| MAC RX bad, alignment, overflow, oversize, drop and checksum errors | 0 | 0 |

P3's after-run read timed out at the JTAG connect, so its row uses the next
reading. Only broadcast frames arrived between the two, so the
non-broadcast count is unaffected. On both ports every non-broadcast frame
the MAC accepted is either a test packet or a request the FPGA answered.

No accepted frame had an error. A bit error that leaves the destination
address intact, which covers more than 99% of a full-size frame, would have
been counted. The remaining gap from the switch's count is consistent with
frames the address filter rejects. With no test traffic for 631 s, the
switch sent 694 frames to P1 and 690 to P3, and the MACs counted 403 and
401, all broadcast. That is 0.46 rejected frames per second on each port,
or about 415 ± 20 over P1's run of just over 900 s, against the 430
observed. A frame whose preamble or SFD was damaged would also be counted
nowhere, so this bounds such losses statistically rather than proving zero.

The switch image ran on the board on 2026-12-23 (same build date). P1 was
cabled to the LAN switch and P3 straight to a KV260 running Linux without
an IPv4 address. P0 and P2 had no cable and stayed out of forwarding, and
their counter reads returned SLVERR. P1 and P3 linked at 1000 Mb/s full
duplex. The host sent 2000 broadcast frames of 1514 bytes through the LAN
switch. Over that interval P1 received 2084 frames and P3 sent 2084: the
test frames plus 84 LAN frames. The host then pinged the KV260's IPv6
link-local address through the FPGA: 250 of 250 replies, 50 with 32-byte
and 200 with 1452-byte payloads. P1 sent all 268 frames that P3 received
from the KV260. P3 sent 565 of the 566 frames P1 received. The frame that
was not forwarded was not identified. Every MAC error counter stayed at
zero on both ports. The status script's `--learning-switch --mac` read
matched these counters. Throughput, and traffic on P0 and P2, have not been
measured.

## Files

| File | Purpose |
|------|---------|
| `rtl/zcu106_top.v` | Board top: clocks, refclk select (`REFCLK_SI5328`), PCS/PMA, LEDs; SFP1 loopback under `ZCU106_SFP1_LB` |
| `rtl/zcu106_eth_demo.v` | emacZero MAC (GMII or RGMII) plus the ARP / ICMP / UDP-echo demo |
| `rtl/zcu106_opsero_rgmii_top.v` | Single-port Opsero RGMII FMC top for HPC0 |
| `rtl/fmc_rgmii_phy.v` | Marvell RGMII PHY configuration and link polling |
| `rtl/zcu106_opsero_rgmii_4port_top.v` | Four-port Opsero RGMII FMC top for HPC0: endpoints or learning switch |
| `rtl/fmc_rgmii_mac_lane.v` | One RGMII port: PHY sequencer, MAC reset, address setup, demo or switch port, probes |
| `rtl/fmc_csr_read_mux.v` | Read-only JTAG-AXI access to the four lanes' MAC CSRs, 0x100 per port |
| `rtl/sfp_lb_tester.v` | Loopback tester: its own MAC, request generator and reply checker |
| `rtl/i2c_init.v` | Power-up I2C register writer with NACK retry |
| `rtl/zcu106_si5328_rom.vh` | I2C write list: mux select and Si5328 registers |
| `constraints/zcu106.xdc` | Pins (from the Vivado ZCU106 board files) and clocks |
| `constraints/refclk_si570.xdc` | Reference clock pins and period, `si570` build |
| `constraints/refclk_si5328.xdc` | Reference clock pins and period, `si5328` build |
| `constraints/sfp1_lb.xdc` | SFP1 pins and the fcapz JTAG clock, `lb` build |
| `constraints/opsero_rgmii_4port.xdc` | Four-port RGMII pins, clocks and calibration properties |
| `constraints/opsero_rgmii_4port_rx_timing.xdc` | Four-port RGMII RX input delays per port and edge |
| `scripts/build_zcu106.tcl` | Non-project Vivado build, including IP generation |
| `scripts/build_zcu106_opsero_rgmii.tcl` | Non-project RGMII build and DDR I/O timing reports |
| `scripts/build_zcu106_opsero_rgmii_4port.tcl` | Four-port RGMII build: delay centering, P1/P3 clock-root selection, RGMII signoff |
| `scripts/program_zcu106.tcl` | Program a bitstream (default `build_zcu106/zcu106_top.bit`) over JTAG |
| `scripts/sfp_lb_test.py` | Run the loopback tests through the fcapz EIO |
| `scripts/sfp_perf_test.py` | Host throughput test against the demo's iperf2 sink and UDP blast |
| `scripts/sfp_counters.py` | Read or clear the MAC statistics and PCS/PMA event counters over JTAG |

The ARP responder and TX arbiter are reused from `fpga/arty_a7/rtl/`.
The I2C sequence is simulated by `ZCU106-I2C-INIT` in `build_and_test.py`.
