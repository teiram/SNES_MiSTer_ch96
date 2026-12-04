# SNES on the Chameleon96

Build: `SNES_ch96.qpf` (Quartus 17.1, `quartus_sh --flow compile SNES_ch96.qpf`), result
`output_files/SNES_ch96.rbf`. One revision, SuperFX included. Every change outside `rtl/ch96/` sits under
`` `ifdef MISTER_CHAMELEON96 `` or is a parameter/generic with a stock default
(`main.v` `EARLY_ROM`, `DSP_LHRomMap` / `SufamiMap` `EARLY_ROM`), so the DE10 build
(`SNES.qpf`) is unchanged. `files_ch96.qip` lists the core sources itself (files.qip
names the DE10 `SNES.sdc`): keep it in step with `files.qip`.

## Scope

| supported | not supported (v1) |
|---|---|
| LoROM, HiROM, ExHiROM, DSP-1..4, ST010/011, OBC-1, S-RTC, Sufami Turbo | SA-1: left out (`USE_SA1 = 0`); such a cart holds the core in reset, shows "SA-1: not supported" and blinks the disk LED |
| SuperFX/GSU (read-ahead + ROM wait, below) | |
| | Cx4, SDD-1, SPC7110, BS-X: built, but their ROM fetches still use the stock strobes; not yet simulated against the PSRAM (see below) |
| | CPU turbo (option hidden: a 4-MCLK ROM cycle is shorter than a PSRAM read) |
| | MSU-1 (still at the stock DDR3 address beyond the board) |
| | PAL master clock: PAL runs at the NTSC 21.477 MHz (0.9 % fast), `pll_cfg` is left out |
| | savestates are kept in DDR3 at 0x1BC00000 but not written to SD (Main accepts `SS` bases only in its `fpga_mem` window) |

## Memory

The Chameleon96 has no SDRAM. `rtl/ch96/snes_psram.sv` replaces the stock `sdram` and
serves its two channels from the two APS6404L PSRAMs through the shared stack in
`template/sys/psram` (`psram.sv`, `psram_cal3.sv`, `psram_dps.sv`, 2-chip calibration
plus the retry FSM).

| chip | content | access |
|---|---|---|
| 1 | cartridge ROM (byte/word reads), ROM download (16-bit words, posted, `ioctl_wait`), BS-X ROM writes, savestate handler (`$FF:xxxx` aliases to 0x7F0000) | read starts on a new address while `ROM_OE_N` is low |
| 2 | WRAM 128 KB, the WRAM fill after a load (one write every 4 MCLK) | read starts on a new address while `WRAM_CE_N` is low; writes posted (8-deep FIFO) and forwarded to a read of the same byte |

The calibration scratch is at 0x7EFF00 on both chips, above every commercial ROM (6 MB
max) and below the savestate handler. BSRAM, VRAM and ARAM stay in BRAM as on the DE10.

### Why the early strobe

The 65C816 has no wait line. The stock maps latch `ROM_ADDR` on `SYSCLKR_CE` (count 3 of
the CPU cycle) and the CPU samples at the end of the cycle: 3 MCLK = 18 clk_ram for a
FastROM read, where a PSRAM read takes ~20. With `EARLY_ROM = 1` the map also latches the
address one MCLK after `SYSCLKF_CE`, when the CPU/DMA address is already stable, so the
read starts 2 MCLK earlier. The bus traces of the core with and without it are identical
(rtl/ch96/sim, `tb_snes_window`), only the strobe moves. WRAM needs no core change: the
bridge starts the read from `WRAM_CE_N`/`WRAM_ADDR`, which are valid at the same point.

Measured windows (clk_ram from the bridge's sample of the strobe to the CPU's sampling
edge, `tb_snes_window`):

| read | stock strobe | early strobe |
|---|---|---|
| ROM, FastROM (6 MCLK) | 16 | 28 |
| ROM, SlowROM / DMA (8 MCLK) | 22 | 40 |
| WRAM via $2180 (6 MCLK) | 16 | 34 |
| WRAM (8 MCLK) | 22 | 46 |

### SuperFX

The GSU runs code from ROM (cache fills, `GETB`/`ROM` loads) one byte per 5 MCLK at
consecutive addresses, but shows each address only 16-24 clk_ram before it takes the
byte, and its `ROM_RD_N` pulses every 2 MCLK whatever `ROM_A` holds. Three changes:

* **Real accesses only.** `GSU` exports `ROM_ACC` (`main` `ROM_SEQ`): bit 0 = the GSU
  owns the ROM bus, bit 1 = its address is a cache / load / fetch access. While bit 0 is
  set the bridge reads on bit 1 instead of `ROM_OE_N` (never on PBR:R15 between accesses).
  The CPU path of the GSU map gets the same `EARLY_ROM` strobe as `DSP_LHRomMap`.
* **Read-ahead** in `snes_psram` (`RA = 1`, only while `seq0`): after each GSU demand the
  bridge keeps the words with the next two bytes in a 16-word direct-mapped buffer (word
  reads while chip 1 is idle). A hit is answered 2 clk_ram after the sample point; the
  lookup is registered (timing: the CPU address mux sits in front of the sample).
* **ROM wait.** `rd0_busy` (`main` `ROM_WAIT`) holds the GSU at the last count of a
  ROM access while the byte is not in `dout0`; it changes only on the clk_ram after the
  sample point, so a late byte costs whole MCLKs. The stock map ties `ROM_WAIT` to 0.

Replay (`snes_psram_tb`, a Yoshi's Island boot-to-intro window cut from a GHDL run,
`+wram=` from `wram_seed.py`, `+skip=`): 8,145 GSU reads, 0 wrong bytes, 172 stalls
(2 %), worst ready margin 7 clk_ram; CPU ROM margin 20. Board (Dec 4 2026): SuperFX
games and non-SuperFX games play correctly on this build. Not cycle-exact while the
GSU stalls. (Tested as a separate `SNES_ch96_gsu` revision, then folded into
`SNES_ch96`: the GSU cache clock is in `SNES_ch96.sdc`.)

### Clocks

`rtl/ch96/pll_ch96.v` (ip-generate 17.1, compensation DIRECT set in `files_ch96.qip`):
one PLL, VCO 1288.64 MHz. C0 `clk_sys` 21.477 MHz, C1 `clk_ram` 128.86 MHz = 6 x C0,
C2 `clk_cap` (same frequency, DPS, start 1164 ps, S = 40), C3 `clk_mem` 85.9 MHz
(DDR3, as stock), C4 `CLK_VIDEO` 42.95 MHz. The bridge samples core signals on the 2nd
C1 edge after a C0 edge (`SNES_ch96.sdc`: multicycle 2/1). Its read results are C1
registers read by the core in the same MCLK (`set_max_delay 23`, 3 clk_ram: the bridge
updates them at least 8 clk_ram before the CPU samples).

## Simulation (`rtl/ch96/sim`)

1. `ghdl_prep.sh <dir>`: compiles altera_mf (Quartus 17.1 sim_lib) and copies of the
   core VHDL for GHDL (`label : work.x` and an incomplete case fixed by sed in the copies).
2. `tb_snes_window.vhd`: the real `SNES` + `DSP_LHRomMap` against a memory model with a
   programmable read latency, a bus-trace file, per-class window statistics and a
   per-MCLK stimulus file. `run_window.sh` sweeps the latency against a LAT=2
   reference (`cmp_trace.py`); the first failing latency equals the measured window.
   `gen_testrom.py` builds a 64 KB LoROM that exercises FastROM/SlowROM reads, WRAM,
   DMA to $2180/VRAM and B-bus WRAM reads.
3. `snes_psram_tb.sv` (`run_snes_psram.sh`, Verilator): calibrates the real bridge
   against two `aps6404l_model`s, downloads the ROM through ch0 paced on `busy0`, then
   replays the stimulus and checks every ROM/WRAM byte at the CPU's sampling edge.

SuperFX replays add the stimulus columns 12/13 (`seq0`, real access) and count
GSU bytes separately: a byte that is not ready is a stall (`rd0_busy`), not an error.

Results (Dec 2026): synthetic ROM 800k MCLK, 96 k ROM and 5.3 k WRAM checks, no bad or
late byte, minimum margin ROM 8 / WRAM 14 clk_ram; a 1 MB commercial LoROM, 800k MCLK
of boot and attract mode, 22 k ROM / 67 k WRAM checks, margin ROM 20 / WRAM 26.

## Open items

* Cx4 / SDD-1 / SPC7110 / BS-X: early strobe for their CPU path, and a window
  simulation of their own ROM fetches (Cx4 cache fill strobes every 2 MCLK while busy;
  SDD-1 decompressor reads on every R/F pulse; SDD-1 also uses 16-bit ROM reads).
* SA-1 (ROM every 2 MCLK, CPU-like random access) is not attempted.
* clk_ram setup slack is +0.008 ns (Dec 4 2026 build; worst paths inside the bridge,
  address -> `dout0`): check it after every rebuild.
* Board (Dec 4 2026): Castlevania, Super Mario and Tales of Phantasia (6 MB ExHiROM) play
  correctly. Still to check: repeated cold power-on, OSD reset, a DSP-1 game, SRAM saves.
