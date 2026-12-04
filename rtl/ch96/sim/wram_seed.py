#!/usr/bin/env python3
"""WRAM content at the start of a stimulus window cut from a longer run
(tb_snes_window STIM_FROM > 0): the fill pattern of SNES.sv, overwritten by the
expected byte of every WRAM read that comes before any write to that address.

usage: wram_seed.py stim.txt out.bin
"""
import sys

mem = bytearray(0x66 if ((i >> 8) & 1) != ((i >> 2) & 1) else 0x99 for i in range(1 << 17))
written = bytearray(1 << 17)
with open(sys.argv[1]) as f:
    for line in f:
        c = line.split()
        if len(c) < 11:
            break
        a1 = int(c[3], 16)
        if c[5] == '1':                    # wr1: posted WRAM write
            written[a1] = 1
        if c[9] == '1' and not written[a1]:  # c1: CPU samples WRAM, q1 expected
            mem[a1] = int(c[10], 16)
            written[a1] = 1
open(sys.argv[2], 'wb').write(mem)
