# KCU116 100GBASE-R (CAUI-4 loopback)

`kcu116_100g_top` runs a 100 Gb/s Ethernet link over the four SFP28 cages of
the AMD KCU116 (XCKU5P-FFVB676-2-E) as one CAUI-4 port: four GTY lanes at
25.78125 Gb/s. It uses no AMD IP and no CMAC hard block:

- `rtl/pcs100g_tx.v`, `rtl/pcs100g_rx.v`: a clean-room 100GBASE-R PCS
  (IEEE 802.3 clause 82): 64b/66b scrambling, 20 PCS lanes, alignment
  markers with BIP3, lane deskew and reorder, CAUI-4 bit multiplexing
  (clause 83) onto four lanes.
- `rtl/eth_mac_100g_tx.v`, `rtl/eth_mac_100g_rx.v`: a 512-bit segmented MAC
  (8 segments of 8 bytes) with the 64b/66b encoder and decoder built in.
  It adds and checks the FCS (`rtl/eth100g_crc.v`), and it keeps the average
  inter-packet gap at 12 bytes with a deficit idle count.
- `GTYE4_COMMON` and `GTYE4_CHANNEL` primitives, instantiated directly
  (`fpga/kcu116/rtl/gtye4_*_100g.v`) in the 64B/66B asynchronous gearbox
  mode.

Everything runs on one 195.3125 MHz clock per direction (TXUSRCLK2 and
RXUSRCLK2 of lane 0), 8 blocks per cycle.

**Loopback only, no RS-FEC.** The design talks to itself: put a loopback
on each cage, or set the GT near-end PMA loopback. Clause 91 RS-FEC is not
built. The receiver also has a limit (see Limitations), so it is not yet
expected to link with a third-party 100G port.

## Status

Simulated, not built and not run on the board. Vivado has no Kintex
UltraScale+ device data installed here, so `build_kcu116_100g.tcl` has
not run. Install the device data with Help > Add Design Tools or Devices,
then build.

- `build_kcu116_100g.tcl` stops after synthesis unless the GT clocks are
  in place: `txoutclk` and `rxoutclk` (the clocks Vivado derives on lane
  0's TXOUTCLK / RXOUTCLK, 2.56 ns), one 5.12 ns clock on each of tx_clk
  and rx_clk, and no unclocked register. Otherwise the timing check could
  pass on unconstrained logic.
- It stops if timing is not met.
- It also stops if the four channels, the QPLL0 COMMON and the reference
  clock buffer are not all in one quad (bank 226), with the buffer on
  MGTREFCLK1.
- The hardware tests come after that.

What has run without the device: see Verification and Resources below.

## Data path

```
tx_clk 195.3125 MHz (TXOUTCLK lane 0, BUFG_GT /2)
  eth100g_test_gen --512b segments--> eth_mac_100g_tx --8 x 66b blocks-->
  eth100g_line_inject --> pcs100g_tx --4 x (128b + 6b header)--> GTYE4 x4
rx_clk 195.3125 MHz (RXOUTCLK lane 0, BUFG_GT /2)
  GTYE4 x4 --> pcs100g_rx --8 x 66b blocks--> eth_mac_100g_rx --512b-->
  eth100g_test_chk
```

- **Generator.** `eth100g_test_gen` packs frames back to back at line rate.
  Each frame is 60..65535 bytes, a fixed length or a sweep.
  - Word 0 holds 0xC0DE, the length and a sequence number. Every later
    word is a function of its index.
  - Its inject input flips one payload bit before the MAC. The FCS covers
    that bit, so only the checker's payload compare can catch it.
- **Line injector.** `eth100g_line_inject` flips one bit of a data block
  after the MAC, so the receiving MAC must report an FCS error.
- **Checker.** `eth100g_test_chk` checks every byte, the length and the
  sequence. It counts good and bad frames, MAC errors, sequence gaps,
  interface protocol errors and good bytes.

**Alignment markers.** The PCS inserts them every 16384 blocks per PCS
lane, as the standard says. On the transmit side, `pcs100g_tx` stalls the
MAC for the marker cycles (`in_ready`), so the frame rate is 61 ppm below
the raw line rate. On the receive side, `pcs100g_rx` removes the markers
and leaves gaps in `out_valid`; the RX MAC has no back-pressure.

## Transceivers

- **Clocking.** QPLL0 runs at 12.890625 GHz, from the 156.25 MHz Si570 SFP
  reference clock on MGTREFCLK1 of quad 226. The fractional-N feedback is
  82.5.
  - The COMMON's reference clock pins are named GTREFCLK<refclk><PLL>, so
    QPLL0 takes MGTREFCLK1 on GTREFCLK10 (QPLL0REFCLKSEL 3'b010).
    GTREFCLK01 belongs to QPLL1. With the clock there, the GTYE4 model
    reports QPLL0REFCLKLOST and never locks.
  - Line rate: 25.78125 Gb/s.
  - TXOUTCLK and RXOUTCLK: 390.625 MHz (PROGDIV 16.5).
  - User clocks: BUFG_GT /1 (USRCLK) and /2 (USRCLK2).
- **Shared user clocks.** All four lanes run on lane 0's user clocks.
- **Wizard configuration.** The 182 non-default channel attributes and the
  tied inputs come from a Transceiver Wizard reference configuration
  (25.78125 Gb/s, 64B/66B async gearbox, 128-bit, four lanes on QPLL0). That
  core is not used. It sets TX/RXDLYBYPASS = 1, TX/RXPHDLYPD = 1 and
  TX/RXSYNCMODE = 0: the async gearbox's FIFO absorbs the phase between the
  lanes and the shared user clock, so no buffer-bypass phase alignment
  sequence is needed or run.
- **Power-up hold.** After GTPOWERGOOD rises, each channel wrapper holds the
  serializer powered down for 128 TXOUTCLKPCS cycles, as the wizard does.
- **Resets.** `gt10g_reset` from the ZCU106 10G design sequences them on
  the AND of the four lanes' status.
- **RX alignment.** Block alignment uses RXGEARBOXSLIP, one bit per slip.
- **Line drive.** TXDIFFCTRL 5'h18, main cursor 7'h50, no pre- or
  post-cursor. The RX equalizer is DFE by default; a control bit switches
  it to LPM.

## Hardware setup

- **Loopback.** Each of the four SFP28 cages needs a loopback: an SFP28
  loopback module, or a fibre from the cage's TX to its own RX. A near-end
  PMA loopback (`--loopback pma`) needs no modules. A lane swap between
  cages is fine, since the receiver finds the lane order from the markers.
- **Lasers.** The design drives the four TX_DISABLE_B pins (AB14, AA14,
  AA15, Y15) high, unless the laser-off control bit is set. The SFP TX
  enable jumpers must be in their default position, which leaves the pins
  in control. Check UG1239 for the jumper of each cage.
- **JTAG.** Use the USB-JTAG port. The fcapz EIO is on USER3 (CHAIN 3), 512
  bits in and 64 bits out.

## Build, program and test

From the repository root (the fcapz submodule must be checked out):

```bash
vivado -mode batch -source fpga/kcu116/scripts/build_kcu116_100g.tcl
vivado -mode batch -source fpga/kcu116/scripts/program_kcu116_100g.tcl
python fpga/kcu116/scripts/kcu116_100g_test.py status
python fpga/kcu116/scripts/kcu116_100g_test.py reset
python fpga/kcu116/scripts/kcu116_100g_test.py run --loopback pcs --len 60
python fpga/kcu116/scripts/kcu116_100g_test.py run --loopback pma --len 60 --seconds 10
python fpga/kcu116/scripts/kcu116_100g_test.py run --loopback pma --len 1514
python fpga/kcu116/scripts/kcu116_100g_test.py run --loopback pma --sweep --len 9000
python fpga/kcu116/scripts/kcu116_100g_test.py run --loopback pma --len 512 --inject 3 --line-inject 2
python fpga/kcu116/scripts/kcu116_100g_test.py run --len 1514 --seconds 10
```

`reset` resets the whole GT quad and waits for QPLL0 lock and TX / RX reset
done. `run` does the following:

1. Sets the loopback and the lane polarity (`--txpol`, `--rxpol`: 4-bit
   masks, bit i for cage i), and restarts the RX path.
2. Waits for the PCS to align.
3. Clears the counters, runs the generator, stops it and lets the link
   drain.

It passes when all of these hold:

- the link stayed aligned, with no alignment loss, high BER, BIP error or
  deskew error;
- every frame sent came back good and in sequence;
- the bad frames and the FCS errors are exactly the ones injected;
- with no injection, the frame rate is at least 98% of the 100 Gb/s line
  rate for that length.

The EIO bit maps are at the end of `fpga/kcu116/rtl/kcu116_100g_top.v`.
The status word reads 0x100E0001. The frequency meters read about 13.1 M (156.25 MHz)
for the reference and 16.4 M (195.3125 MHz) for the user clocks per
83.9 ms window.

## Bring-up checklist

Work down the list; each step assumes the ones before it passed. The
internal loopbacks (steps 3 and 4) need no modules and were simulated to
pass with the GTYE4 models, so a failure there points at the build or the
board, not the cabling.

1. **LEDs after programming.** LED 7 blinks (heartbeat), LED 0 (QPLL0
   lock), 1 and 2 (TX and RX reset done) are on.
   - LED 7 dark: the 50 MHz control clock (SYSCLK_300 / 6) is not running.
     The EIO runs on JTAG TCK, so `status` still answers, but the clock
     meters and the GT resets, which run on the 50 MHz clock, are stuck.
2. **`status`.** The status word is 0x100E0001; anything else is refused
   as the wrong bitstream, or the wrong JTAG target (`--tap`).
   - refclk 156.250 MHz. Zero or another value: the Si570 is not at its
     156.25 MHz power-up default or does not reach MGTREFCLK1 of quad 226.
     QPLL0 cannot make 25.78125 Gb/s without it.
   - QPLL0 lock 0 with a good refclk: check the build log's reference
     clock line (it must show GTREFCLK10), then `reset`.
   - tx_clk and rx_clk 195.3125 MHz with TX and RX done: both GT sides
     are up. The reset sequencer retries each step every 20 ms, so a done
     bit that stays low is a persistent fault; `reset` starts over.
3. **`run --loopback pcs --len 60`.** TX to RX inside each GT's PCS, no
   serializer: checks the fabric, the clocks, the gearbox and the
   MAC/PCS.
4. **`run --loopback pma`**, at 60 and 1514 bytes, with `--sweep`, and
   with `--inject` / `--line-inject`: adds the serializer and the CDR.
5. **External loopback** (modules or fibre): `run --len 1514`. The status
   lines show four bits per field, one per cage (bit i = cage i):
   - CDR lock low on a cage: no signal there. Check the module or fibre,
     the TX enable jumper, and that the laser-off bit is clear.
   - CDR locked but block lock low: signal integrity. Try `--lpm`.
   - Block lock on all four cages but AM lock low on one, so no
     alignment: likely a P/N swap on that cage. Retry with that cage's
     bit in `--rxpol` (or `--txpol`). Simulated: with one RX lane
     inverted the PCS never aligns, and `--rxpol` brings it back.
   - BIP errors: bit 5p + i of the BIP lane mask is cage p, block i of
     its superblock (PCS lane p + 4i when no lanes are swapped).
   - Alignment losses or a high BER on a working link: marginal signal.
     Try `--lpm`, a clean fibre or another module.

## LEDs

| LED | Meaning |
|-----|---------|
| 0 | QPLL0 lock |
| 1 | TX reset done (all lanes) |
| 2 | RX reset done (all lanes) |
| 3 | block lock on all four lanes |
| 4 | PCS aligned (blinks with a high BER) |
| 5 | good frame seen (stretched) |
| 6 | bad frame seen (sticky until cleared) |
| 7 | heartbeat |

## Limitations

- **Receiver.** `pcs100g_rx` assumes the 5 PCS lanes on a physical lane
  are block-aligned with each other, in `pcs100g_tx`'s bit order. That is
  true when it faces `pcs100g_tx`, with any cabling and lane swap. It is
  not a general clause 82/83 receiver for PCS lanes with independent skew,
  as a third-party CAUI-4 transmitter may send.
- **Not checked against the standard text**, only against the models in
  `sim/cocotb`, which were written from the same reading:
  - the BIP3 bit map;
  - the alignment-marker layout and values;
  - the full control block type set (only idle, /S/ and /T/ are generated);
  - the CAUI-4 bit-multiplexing order;
  - whether DIC_MAX = 7 stays inside the IPG range clause 81 allows.
  Interoperation would test these.
- **Control blocks.** The RX MAC treats any control block other than idle,
  /S/ and /T/ as an error inside a frame and as idle outside one.
  Ordered sets (link fault signalling) are neither sent nor reported.
- **Runts.** Frames shorter than 64 bytes including the FCS never come out
  clean. The RX MAC drops the ones that cannot meet the one start, one end
  per beat rule and flags the rest with m_err, even when their FCS is good.
  It has no back-pressure.
- **Not built:** PAUSE, statistics registers and an AXI-Lite CSR port.

## Verification

- **cocotb suites** (`sim/cocotb`, `python run.py --suite NAME`):
  - `pcs100g_tx`, `pcs100g_tx_am1`, `pcs100g_loop`, `pcs100g_loop_noperm`:
    PCS TX against a Python model, then TX to RX through a lane model. Covers
    lane skew and swap, bit errors in data blocks and in every marker field
    (BIP: one error per flip, two for a flipped BIP3 field), high BER
    (including the exact threshold at the window edges) and relock.
  - `eth100g_crc`: the FCS against zlib.crc32.
  - `eth_mac_100g_tx`, `eth_mac_100g_tx_dic3`, `eth_mac_100g_rx`: the MACs
    against a Python model (`lib/eth100g_seg.py`).
    - Random segmented traffic of 60 to 1518 bytes, weighted to short
      frames; random gaps, idle beats and back-pressure.
    - Saturated input, the IPG average and the deficit idle count, and
      back-to-back minimum frames.
    - Injected FCS and block errors, runts (also with a good FCS), and a
      link drop.
  - `eth100g_mac_loop`: TX MAC to RX MAC.
  - `eth100g_sys_loop`: TX MAC, PCS TX, a serial lane model, PCS RX, RX
    MAC. Line rate measured 0.985 to 1.009 of the ideal at 60 to 1500
    bytes.
  - `eth100g_gen_chk`, `eth100g_gen_chk_pcs`: the board's generator and
    checker around both loops.
    - 19 lengths from 60 to 9000 bytes, including the segment-boundary
      cases, all run at line rate: 1.00 to 1.09 of the ideal. The checker
      counts frames whole, so short windows overshoot.
    - Also covered: the length sweep, payload and line bit errors, a payload
      error in a frame's first word, and a link drop. Each injected error
      gives exactly one bad frame, with an FCS error for line errors only.
- **GTYE4 simulation.** Vivado xsim with the secure-IP GTYE4 model:
  `gt100g_quad` (the four channels, QPLL0, user clocks and reset
  sequencer) in a serial loopback, with the PCS on top. It reached QPLL0
  lock, then reset done, then block and marker lock on all four lanes. It
  was aligned at 44 us of simulated time and received 8665 good words with
  no bad words and no BIP errors. The same bench on the Transceiver
  Wizard's own core was the reference for the attribute set.
- **Top-level simulation.** The same xsim setup around the whole
  `kcu116_100g_top`, with the four lanes looped back (skewed, two
  swapped), the EIO control vector forced as `kcu116_100g_test.py run`
  drives it, and the script's PASS conditions checked on the EIO probe
  vector. `AM_FRAMES` was shortened to 16 for the run.
  - QPLL0 locked at 4.4 us, the resets finished at 12.7 us and the PCS
    was aligned at 52.8 us.
  - 30 us of 60-byte frames: 4328 sent, 4328 received, 0.97 of line rate
    (marker overhead at `AM_FRAMES` = 16 is 3%).
  - One payload and one line error gave 2 bad frames, 1 MAC error and 1
    FCS error, with no gaps and no BIP, deskew or alignment errors.
  - The clear control zeroed the counters.
  - This run found the reference clock pin bug described under
    Transceivers.
  - With the external loop cut, `--loopback pcs` and `--loopback pma`
    gave the same result (aligned at 55 us, 4327 and 4328 frames sent).
  - With the real parameters (`AM_FRAMES` 8192, the real BER window and
    reset timeouts): aligned at 639 us, then 310 us of 60-byte frames,
    46132 sent, line rate, the same 2 bad frames from the 2 injections.
  - With RX lane 2's P/N swapped: block lock on all four lanes, marker
    lock on three, no alignment; `--rxpol 0x4` brought the link back.
- **Host script dry run.** `python -m pytest tests/test_kcu116_100g_host.py`
  runs `kcu116_100g_test.py` against a model of the board's EIO vector:
  pass cases, the control bits it writes, counter wrap, and each fault the
  script must report (no lock, high BER, alignment loss, BIP, dropped or
  bad frames, low rate, wrong build).
- **Seed sweep.** Beyond the default seed: 20 seeds on the eight fast
  100G suites and 6 on the two PCS loops and the system and PCS
  generator loops. The PCS loop sweep found the marker BIP case above.
- **Lint and elaboration.**
  - Verilator `-Wall` lint of the PCS, MACs, generator, checker, injector
    and `gt100g_quad` (with port stubs of the UNISIM primitives).
  - Vivado synthesis of the whole top (see Resources), which checks the
    GTYE4 attribute values.

## Resources

Synthesis of the whole top on XCZU7EV-2 at 5.12 ns (195.3125 MHz). That
part stands in for the XCKU5P until its device data is installed; both are
UltraScale+ fabric. XCZU7EV has no GTY sites, so it cannot place this
design; timing comes from out-of-context implementation of each block on
the same part (WNS column).

| Block | LUT | FF | of which | WNS (ns) |
|-------|-----|----|----------|----------|
| `eth_mac_100g_tx` | 12,557 | 4,361 | CRC 3,659 LUT, 512 SRL | +0.921 |
| `eth_mac_100g_rx` | 3,534 | 998 | CRC 2,994 LUT, 526 SRL | +1.536 |
| `pcs100g_tx` | 2,284 | 4,740 | scrambler 774 LUT | +1.350 |
| `pcs100g_rx` | 6,315 | 8,334 | descrambler 1,761 LUT, deskew 768 LUTRAM | +1.235 |
| **MAC + PCS** | **24,690** | **18,433** | | |
| test generator + checker | 2,055 | 2,271 | | |
| GT quad (reset sequencer, syncs) | 199 | 167 | | |
| fcapz EIO, meters, LEDs, counters | 435 | 1,575 | | |
| **Whole top** | **27,379** | **22,446** | 0 BRAM, 0 DSP | |

The GT quad uses 4 `GTYE4_CHANNEL`, 1 `GTYE4_COMMON` and 5 `BUFG_GT`.

**GT clock constraints.** The same XCZU7EV synthesis reads
`kcu116_100g.xdc` unchanged. Vivado derives the GT clocks from the
GTYE4 primitives, and the build's clock check passes:

- `txoutclk` and `rxoutclk` at 2.56 ns;
- tx_clk and rx_clk at 5.12 ns;
- no unclocked registers.

With the old GTREFCLK01 wiring, the XDC renames fail (Constraints 18-851)
and the check stops the build: both GT clocks missing, and 23,617
unclocked register pins. Vivado's Timing 38-278 warning, worst-case
divide 1 because TXRATE is not constant, is expected and harmless.
TXRATE is held at 3'b001 for the power-up delay, and TXOUT_DIV is 1 at
this line rate anyway, so the worst case is the real divide. The derived
clocks have the expected periods. These checks run at synthesis only; GT
placement and the GT-to-fabric paths wait for the XCKU5P build.

**Whole-fabric timing.** The whole top was also placed and routed on
XCZU7EV-2 with `gt100g_quad` replaced by a stub: tx_clk and rx_clk come
from pins at 5.12 ns, and the RX data is TX data re-registered, so no
logic is trimmed.

| Clock | WNS (ns) | WHS (ns) |
|-------|----------|----------|
| tx_clk | +0.381 | +0.011 |
| rx_clk | +0.608 | +0.012 |

The 50 MHz control clock, the reference clock meter and TCK meet with
large margins. That run used 25,986 LUTs and 23,356 FFs after
implementation. It predates the generator's word-0 inject change, a
one-bit select.
XCKU5P has 216,960 LUTs and 433,920 FFs: the MAC and PCS take 11.4% of
the LUTs and 4.2% of the FFs, and the whole design 12.6% and 5.2%.

## Files

| File | Purpose |
|------|---------|
| `rtl/kcu116_100g_top.v` | Top: clocks, GT quad, MAC, PCS, test generator and checker, counters, fcapz EIO, LEDs |
| `rtl/gt100g_quad.v` | QPLL0, four channels, shared user clocks (BUFG_GT), reset sequencing |
| `rtl/gtye4_common_100g.v` | `GTYE4_COMMON`: QPLL0 at 12.890625 GHz from 156.25 MHz |
| `rtl/gtye4_channel_100g.v` | `GTYE4_CHANNEL`: 25.78125 Gb/s, 64B/66B async gearbox, 128-bit, power-up hold |
| `rtl/eth100g_test_gen.v` | Line-rate segmented frame generator |
| `rtl/eth100g_test_chk.v` | Frame checker and counters |
| `rtl/eth100g_line_inject.v` | One-bit error injector between MAC and PCS |
| `constraints/kcu116_100g.xdc` | Pins (UG1239), clocks and clock-domain constraints |
| `scripts/build_kcu116_100g.tcl` | Non-project Vivado build with timing and placement checks |
| `scripts/program_kcu116_100g.tcl` | Program the bitstream over JTAG |
| `scripts/kcu116_100g_test.py` | Host test over the fcapz EIO |

The MAC and PCS RTL is in `rtl/` (list: `rtl/pcs100g.f`).
`fpga/zcu106/rtl/gt10g_reset.v` is shared with the ZCU106 10G design.
