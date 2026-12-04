#!/bin/sh
# Compile the SNES core VHDL (CPU, PPU, SMP, DSP, LoROM/HiROM and GSU maps) with GHDL.
# Quartus accepts a few constructs GHDL rejects; they are fixed in copies under
# $B/src, the core sources stay untouched.
#   usage: ghdl_prep.sh <build dir>     (also imports this folder's tb_*.vhd)
set -e
B=${1:?build dir}
HERE=$(cd "$(dirname "$0")" && pwd)
R=$(cd "$HERE/../.." && pwd)
Q=${QUARTUS_ROOTDIR:-/home/mteira/apps/quartus-17.1/quartus}/eda/sim_lib
O="--std=08 -frelaxed -fsynopsys -P$B/altera_mf --workdir=$B/work"
mkdir -p "$B/altera_mf" "$B/work" "$B/src"
if [ ! -f "$B/altera_mf/altera_mf-obj08.cf" ]; then
  ghdl -a --std=08 -frelaxed -fsynopsys --work=altera_mf --workdir="$B/altera_mf" \
    "$Q/altera_mf_components.vhd" "$Q/altera_mf.vhd" 2>/dev/null
fi
FILES="65C816/*.vhd SPC700/*.vhd bram.vhd mlab.vhd CEGen.vhd SWRAM.vhd SMP.vhd PPU_PKG.vhd PPU.vhd CPU.vhd DSP_PKG.vhd DSP.vhd SNES.vhd chip/DSP/*.vhd chip/SRTC.vhd chip/GSU/*.vhd"
rm -f "$B/src/"*.vhd
for f in $FILES; do for g in $R/$f; do
  d="$B/src/$(echo "${g#$R/}" | tr / _)"
  # "label : work.ent" -> "label : entity work.ent"; incomplete std_logic case -> others;
  # init file " " (no file for Quartus) -> "UNUSED" (the altera_mf VHDL model opens " ")
  sed -E -e 's/(mem_init_file[[:space:]]*:[[:space:]]*string[[:space:]]*:=[[:space:]]*)" "/\1"UNUSED"/' -e 's/^([[:space:]]*[A-Za-z0-9_]+[[:space:]]*:[[:space:]]*)work\./\1entity work./' \
         -e 's/^([[:space:]]*when "11" => IRQ_TIME := H_TIME and V_TIME;.*)$/\1\n\t\t\t\twhen others => IRQ_TIME := '"'"'0'"'"';/' \
         "$g" > "$d"
done; done
ghdl -i $O "$B/src/"*.vhd "$HERE"/codes_stub.vhd "$HERE"/tb_*.vhd
