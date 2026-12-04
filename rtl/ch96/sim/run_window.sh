#!/bin/sh
# Latency sweep of tb_snes_window: for each LAT, run the core against the bridge
# model and compare its bus trace with a reference run at LAT=2 (stock-like).
#   run_window.sh <build dir> <rom> "<generics>" <lat list> [ROM|WRAM]
# e.g. run_window.sh /tmp/b rom.sfc "-gEARLY=1 -gSAMPLE_N=2 -gNCYC=2000000" "18 24 30" ROM
# Generics: see tb_snes_window.vhd. Build first with ghdl_prep.sh + ghdl -m.
B=${1:?build}; ROM=${2:?rom}; G=$3; LATS=$4; WHAT=${5:-ROM}
HERE=$(cd "$(dirname "$0")" && pwd)
O="--std=08 -frelaxed -fsynopsys -P$B/altera_mf --workdir=$B/work"
tag=$(echo "$G" | tr -d ' -' | tr '=' '_')
cd "$B"
run() { ghdl -r $O tb_snes_window -gROM_FILE="$ROM" $G "$@" --ieee-asserts=disable 2>&1 | grep "report note" | sed 's/.*(report note): //'; }
[ -f "ref_$tag.txt" ] || run -gLAT_ROM=2 -gLAT_WRAM=2 -gTRACE_FILE="ref_$tag.txt" > "ref_$tag.log"
for L in $LATS; do
  ( run -gLAT_$WHAT=$L -gTRACE_FILE="run_${tag}_${WHAT}$L.txt" > "run_${tag}_${WHAT}$L.log"
    echo "$WHAT LAT=$L: $(python3 -I "$HERE/cmp_trace.py" "ref_$tag.txt" "run_${tag}_${WHAT}$L.txt")"
    rm -f "run_${tag}_${WHAT}$L.txt" ) &
done
wait
cat "ref_$tag.log"
