#!/usr/bin/env python3
"""Compare two tb_snes_window traces: print 'SAME n' or the first divergence.

usage: cmp_trace.py ref.txt run.txt
The MCLK column is compared too: a late read that changes the program flow
shows up as a different access, a stale byte as a different data column.
"""
import sys

def main(a, b):
    n = 0
    with open(a) as fa, open(b) as fb:
        for la, lb in zip(fa, fb):
            n += 1
            if la != lb:
                print(f"DIFF at event {n}: ref '{la.strip()}' run '{lb.strip()}'")
                return 1
        ra, rb = fa.readline(), fb.readline()
        if ra or rb:
            print(f"DIFF length after {n} events")
            return 1
    print(f"SAME {n}")
    return 0

if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
