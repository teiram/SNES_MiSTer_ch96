#!/bin/sh
# snes_psram (Chameleon96 PSRAM bridge) + two APS6404L models, replaying the SNES
# core's bus activity recorded by tb_snes_window (STIM_FILE). Verilator --timing.
#   run_snes_psram.sh +stim=<file> +rom=<file> +romsize=<n> [+preload] [+n=<MCLK>]
set -e
cd "$(dirname "$0")"
PS=../../../template/sys/psram
OUT=${OUT:-${TMPDIR:-/tmp}/snes_psram_tb.$(id -u)}
mkdir -p "$OUT"
verilator --binary --timing -Wno-fatal -Wno-lint -Wno-style -O2 $DEFS \
    --top-module snes_psram_tb -Mdir "$OUT" \
    $PS/psram.sv $PS/psram_cal3.sv $PS/psram_dps.sv $PS/sim/aps6404l_model.sv \
    ../snes_psram.sv snes_psram_tb.sv > "$OUT/build.log" 2>&1 \
    || { cat "$OUT/build.log"; exit 1; }
"$OUT/Vsnes_psram_tb" "$@" | grep -vE "^\s*$"
