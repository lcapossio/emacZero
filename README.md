# emacZero

[![sim](https://github.com/lcapossio/emacZero/actions/workflows/sim.yml/badge.svg?branch=main)](https://github.com/lcapossio/emacZero/actions/workflows/sim.yml?query=branch%3Amain)
[![parity](https://github.com/lcapossio/emacZero/actions/workflows/parity.yml/badge.svg?branch=main)](https://github.com/lcapossio/emacZero/actions/workflows/parity.yml?query=branch%3Amain)

Open-source Ethernet MACs in Verilog 2001 with VHDL ports. `eth_mac_sys`
supports 10/100/1000 Mb/s over MII, GMII or RGMII. `eth_mac_sys_10g`
uses XGMII and pairs with `pcs10gbr` for 10GBASE-R. Both have AXI4-Stream
data and AXI4-Lite control. See the [Verilog/VHDL verification status](docs/vhdl_port.md).

## Index

- [Features](#features)
- [Architecture](#architecture)
- [Usage](#usage)
- [Software](#software)
- [Hardware](#hardware)
- [Testing](#testing)
- [Resource Usage](#resource-usage)
- [Security and CRA Readiness](#security-and-cra-readiness)
- [License](#license)
- [Author](#author)

## Features

- **AXI4-Stream TX/RX** with buffered RX back-pressure and **AXI4-Lite** control and statistics.
- **Optional checksum offload** per direction for IPv4 headers, TCP, UDP, ICMP
  and ICMPv6. TX inserts checksums and RX verifies them.
- **802.3x PAUSE** generation and reception, with automatic PAUSE based on RX occupancy.
- **CRC-32 FCS**, minimum-frame padding, interframe gap handling and MAC address filtering.

## Architecture

### 10/100/1000 Mb/s MAC

`eth_mac_sys` has 8-bit AXI4-Stream ports. Select MII for 10/100 Mb/s, GMII
for 1 Gb/s, or RGMII for 10/100/1000 Mb/s with run-time speed selection.
`RGMII_SPEEDS` can omit unused rates. GMII and RGMII support frames up to
9018 bytes with `MAX_FRAME`. The core provides 32-bit saturating counters,
Clause 22/45 MDIO, TX/RX/MDIO interrupts, and optional multicast hash filtering.
The RTL uses portable async FIFOs and includes DDR I/O wrappers for Xilinx
7-series and UltraScale+. See the [integration guide](docs/integration.md)
and [register map](docs/registers.md).

[![eth_mac_sys datapaths, clock crossings and PHY interfaces](docs/eth_mac_sys_architecture.svg)](docs/eth_mac_sys_architecture.svg)

The Arty A7 reference design uses MII and demonstrates the optional L3 helpers
in `rtl/net/`, including IPv4 parsing, ICMP and UDP echo, UDP traffic generation,
and an iperf2 UDP sink. See the [Arty A7 demo](fpga/arty_a7/README.md).

[![Arty A7 demo with MII PHY, packet sources and RX services](docs/architecture.svg)](docs/architecture.svg)

### 10 Gb/s MAC and 10GBASE-R PCS

`eth_mac_sys_10g` has 64-bit AXI4-Stream ports and separate TX and RX XGMII
clock domains. Async frame FIFOs cross between those domains and the application
clock. The MAC includes the reconciliation sublayer (RS). `pcs10gbr` handles
64b/66b coding, scrambling and the gearbox between XGMII and the raw GT
datapath. The ZCU106 reference design instantiates one MAC and PCS per SFP+
port. See the [ZCU106 10GBASE-R design](fpga/zcu106/README.md#10gbase-r-bring-up-work-in-progress).

The PCS drives `xgmii_tx_ready` to advance MAC TX for 32 of every 33 cycles.
On RX, the MAC consumes XGMII words when the PCS asserts `xgmii_rx_valid`.

[![One ZCU106 10GBASE-R lane with the 10G MAC, PCS and GTH transceiver](docs/eth_mac_sys_10g_architecture.svg)](docs/eth_mac_sys_10g_architecture.svg)

### 100 Gb/s MAC and 100GBASE-R PCS (simulated only)

`eth_mac_100g_tx` and `eth_mac_100g_rx` take 512-bit segmented frames (8
segments of 8 bytes), so every frame length runs at line rate. They have the
64b/66b encoder and decoder built in. `pcs100g_tx` and `pcs100g_rx` are a
clause 82 PCS (20 PCS lanes, alignment markers, BIP3, deskew) over four
CAUI-4 lanes, carried by GTYE4 transceivers in async gearbox mode. Everything
runs at 195.3125 MHz with no block RAM. The MAC has no AXI4-Lite port, PAUSE
or RS-FEC. The KCU116 loopback design has not been built yet. See the
[KCU116 100GBASE-R design](fpga/kcu116/README_100G.md) (file list:
[rtl/pcs100g.f](rtl/pcs100g.f)).

## Usage

### 10/100/1000 Mb/s integration

**FuseSoC**: see [emaczero.core](emaczero.core).

| Target | Top | Filesets |
|--------|-----|----------|
| `default` | `eth_mac_sys` | MAC IP only |
| `with_l3` | `eth_mac_sys` | + ICMP echo / IP RX parser |
| `vhdl` | `eth_mac_sys` | MAC IP, VHDL port |
| `arty_a7` | `arty_a7_top` | full demo + XDC |

```bash
fusesoc run --target=default bard0:eth:emaczero
```

**Filelist**: [rtl/eth_mac_sys.f](rtl/eth_mac_sys.f) is the MAC IP and
[rtl/eth_mac_sys_l3.f](rtl/eth_mac_sys_l3.f) adds the L3 helpers. `-I rtl` is
needed for `version.vh`.

```bash
iverilog -g2001 -I rtl -f rtl/eth_mac_sys.f your_top.v
```

For synthesis, define the DDR cell target: `XILINX_7SERIES` or
`XILINX_ULTRASCALE_PLUS`. The `SIM` models are for simulation only.

**VHDL**: [rtl/eth_mac_sys_vhdl.f](rtl/eth_mac_sys_vhdl.f). The first file picks
the vendor target. Entity, generic and port names match the Verilog
([docs/vhdl_port.md](docs/vhdl_port.md)).

**LiteX**: `litex_emaczero/emaczero.py` wraps `eth_mac_sys` as a
`LiteXModule` with LiteX AXI-Lite and AXI-Stream interfaces:

```python
from litex_emaczero import EmacZero, add_sources
add_sources(platform)
self.submodules.mac = mac = EmacZero(platform, platform.request("eth"),
                                     phy_interface="MII")
```

**Main parameters**

| Parameter | Default | Meaning |
|-----------|---------|---------|
| `PHY_INTERFACE` | `"MII"` | `"MII"`, `"GMII"` or `"RGMII"` |
| `CLK_FREQ_HZ` | 100000000 | `clk` frequency; at least 125 MHz for a 1G-capable build |
| `MAX_FRAME` | 1518 | Largest frame in bytes; up to 9018 on GMII / RGMII |
| `RGMII_SPEEDS` | `"ALL"` | `"ALL"`, `"1G_ONLY"` or `"10_100"` |
| `MCAST_HASH_FILTER` | 0 | 1 = 64-bit multicast hash filter |
| `TX_CSUM_OFFLOAD` / `RX_CSUM_OFFLOAD` | 0 | 1 = build the checksum inserter / checker |
| `TXRX_EN_AT_RESET` | 0 | 1 = TX and RX enabled at reset, for designs with no CPU |

With the defaults, CTRL resets to `0x20`, with TX and RX off. Software writes
the MAC address, then sets `tx_en` and `rx_en` (`emz_init` in `sw/emaczero/`
does both). The full register map is in [docs/registers.md](docs/registers.md).

[examples/eth_mac_sys_minimal/](examples/eth_mac_sys_minimal/) is a
copy-paste wrapper that exposes every port with no demo logic.

### 10 Gb/s integration

Use the [Verilog file list](rtl/eth_mac_sys_10g.f) or the
[VHDL file list](rtl/eth_mac_sys_10g_vhdl.f) for `eth_mac_sys_10g` and
`pcs10gbr`. See the [10G VHDL simulation and formal proof status](docs/vhdl_port.md#10g-modules).

Build the ZCU106 dual-SFP+ Verilog design with Vivado from the repository root.

```bash
git submodule update --init -- fcapz
vivado -mode batch -source fpga/zcu106/scripts/build_zcu106_10g.tcl
```

## Software

The drivers below target `eth_mac_sys`.

- **Bare metal**: C99 driver in [sw/emaczero/](sw/emaczero/), two files, no
  malloc, no OS calls ([sw/README.md](sw/README.md)).
- **Linux**: out-of-tree netdev driver in [sw/linux/](sw/linux/) for Linux
  6.12 or later, over a dmaengine provider, with NAPI, BQL, phylink and the
  MAC counters in `ethtool -S`. Work in progress: on a ZCU106 (AXI DMA,
  1000BASE-X) against a PC it ran TCP at 941 Mb/s received and 933 Mb/s sent
  ([sw/linux/README.md](sw/linux/README.md)).

## Hardware

- **Arty A7-100T**: MII with the on-board DP83848J PHY, an ARP/ICMP/UDP demo
  and iperf tests. At 100 Mb/s full duplex with 1472-byte UDP payloads, a 60 s
  bidirectional test ran 95.68 Mb/s to the PC and 95.78 Mb/s from it,
  with no gaps (2026-09-23).
  See [fpga/arty_a7/README.md](fpga/arty_a7/README.md).
- **ZCU106 at 1 Gb/s**: GMII behind the AMD 1G/2.5G PCS/PMA configured for
  1000BASE-X on SFP0. Through a 1000BASE-T copper SFP to a PC it ran 10 minutes
  full duplex with zero lost frames, sending 957 Mb/s of UDP payload (100% of
  line rate) and receiving 955 Mb/s.
  See [fpga/zcu106/README.md](fpga/zcu106/README.md).
- **ZCU106 at 10 Gb/s**: a 5 s direct SFP0-to-SFP1 fibre test on the derived-clock
  build reached 99.99% of wire rate in both directions simultaneously.
  See the [derived-clock build results](fpga/zcu106/README.md#vivado-clock-and-cdc-review).

- **KCU116 at 100 Gb/s**: a CAUI-4 loopback design over the four SFP28
  cages. It is simulated, including the GTY transceivers, but has not been
  built or run.
  See [fpga/kcu116/README_100G.md](fpga/kcu116/README_100G.md).

2.5 Gb/s Ethernet has no validated board build in this repository.

## Testing

```bash
python build_and_test.py
```

This runs:
- Icarus and Verilator lint;
- the directed Icarus testbenches;
- the cocotb suites on the Verilog and, under GHDL, on the VHDL port.

The Vivado phases (DDR cell models, xsim on the VHDL port) run when Vivado is
on `PATH`. The formal Verilog/VHDL equivalence proofs run separately, in
[sim/parity/](sim/parity/). CI (`sim.yml`, `parity.yml`) runs both on every
push and PR to `main`.

Tools, phases and the bench list: [sim/README.md](sim/README.md). cocotb
suites: [sim/cocotb/README.md](sim/cocotb/README.md).

## Resource Usage

The routed Arty A7-100T reference build: Vivado 2025.2, `xc7a100tcsg324-1`,
`PHY_INTERFACE="MII"`, `MAX_FRAME=1518`, `TX_CSUM_OFFLOAD=0`, full demo logic,
measured 2026-06-14. Timing met at 100 MHz `clk` with WNS 0.349 ns.

| Scope | LUTs | FFs | RAMB36 | RAMB18 | DSP | Notes |
|-------|-----:|----:|-------:|-------:|----:|-------|
| Full `arty_a7_top` | 9,959 | 19,254 | 4 | 1 | 0 | MAC + ARP/ICMP/UDP demo + UART/sequencer |
| `u_mac_sys` hierarchy | 1,858 | 1,801 | 4 | 1 | 0 | CSR, stats, MAC, MII, MDIO, pause |
| `gen_mii.u_mii_if` | 344 | 708 | 3 | 1 | 0 | MII CDC FIFOs |
| `u_mac_rx` | 200 | 212 | 1 | 0 | 0 | RX AXIS FIFO (2048 B) |
| `u_mac_tx` | 229 | 111 | 0 | 0 | 0 | TX preamble/FCS/IFG path |

These are hierarchy figures from one design, not a standalone IP
characterization. A jumbo build (`MAX_FRAME=9018`) has a larger RX buffer.

## Security and CRA Readiness

- [SECURITY.md](SECURITY.md): vulnerability reporting and hardening guidance
- [docs/security_model.md](docs/security_model.md): intended use, trust boundaries, residual risks
- [docs/cra-readiness.md](docs/cra-readiness.md): EU Cyber Resilience Act evidence map
- [docs/sbom.md](docs/sbom.md): component inventory for an SBOM

Releases are tagged on GitHub with the regression log of their commit. The
latest release is the supported version; [CHANGELOG.md](CHANGELOG.md) lists
the changes. Versioning and contribution rules are in
[CONTRIBUTING.md](CONTRIBUTING.md).

## License

Apache-2.0. See [LICENSE](LICENSE) for details.

## Author

Leonardo Capossio - [bard0 design](https://www.bard0.com) - hello@bard0.com
