#!/usr/bin/env python3
"""Generate a 64 KB LoROM test image for tb_snes_window: memory traffic of every
kind the PSRAM bridge must serve, in a loop.

  * FastROM (MEMSEL = 1): code and data reads in bank $80 (6-MCLK cycles)
  * SlowROM: the same loop from bank $00 (8-MCLK cycles)
  * WRAM long writes and read-back ($7F:0000+), direct page / stack in $7E
  * DMA ROM -> WRAM through $2180, ROM -> VRAM, WRAM -> VRAM ($2118/9)
  * B-bus WRAM reads through $2180 (CPU), WRAM -> WRAM is not allowed on the SNES

The program has no expected output: the testbench compares the bus trace of a
run against a reference run with an ideal memory.

usage: gen_testrom.py out.sfc
"""
import sys


class Asm:
    def __init__(self, org):
        self.org = org
        self.b = bytearray()
        self.labels = {}
        self.fix = []          # (pos, label, kind)

    def pc(self):
        return self.org + len(self.b)

    def label(self, name):
        self.labels[name] = self.pc()

    def db(self, *v):
        for x in v:
            self.b.append(x & 0xFF)

    def dw(self, v):
        self.db(v, v >> 8)

    def dl(self, v):
        self.db(v, v >> 8, v >> 16)

    def bra(self, op, name):   # 8-bit relative
        self.db(op, 0)
        self.fix.append((len(self.b) - 1, name, 'rel'))

    def jml(self, name_or_addr):
        self.db(0x5C)
        if isinstance(name_or_addr, int):
            self.dl(name_or_addr)
        else:
            self.dl(0)
            self.fix.append((len(self.b) - 3, name_or_addr, 'long'))

    def resolve(self, extra=None):
        labels = dict(self.labels)
        if extra:
            labels.update(extra)
        for pos, name, kind in self.fix:
            t = labels[name]
            if kind == 'rel':
                d = (t & 0xFFFF) - ((self.org + pos + 1) & 0xFFFF)
                assert -128 <= d <= 127, (name, d)
                self.b[pos] = d & 0xFF
            else:
                self.b[pos:pos + 3] = bytes([t & 0xFF, (t >> 8) & 0xFF, t >> 16])


def body(a, tag, bank):
    """One test pass; DBR = bank (data reads at that speed)."""
    # DBR = bank
    a.db(0xA9, bank); a.db(0x48); a.db(0xAB)            # LDA #bank; PHA; PLB
    # checksum $9000..$9FFF (16-bit X), write each partial sum to $7F:0000,X
    a.db(0xA2); a.dw(0)                                 # LDX #0
    a.db(0xA9, 0)                                       # LDA #0
    a.label(tag + 'sum')
    a.db(0x18)                                          # CLC
    a.db(0x7D); a.dw(0x9000)                            # ADC $9000,X  (ROM data)
    a.db(0x9F); a.dl(0x7F0000)                          # STA $7F0000,X (WRAM write)
    a.db(0x5D); a.dw(0x9800)                            # EOR $9800,X
    a.db(0xE8)                                          # INX
    a.db(0xE0); a.dw(0x0800)                            # CPX #$0800
    a.bra(0xD0, tag + 'sum')                            # BNE
    # read back from WRAM and fold, store into $7E:0100,Y-ish
    a.db(0xA2); a.dw(0)
    a.label(tag + 'rb')
    a.db(0xBF); a.dl(0x7F0000)                          # LDA $7F0000,X (WRAM read)
    a.db(0x5F); a.dl(0x7F0400)                          # EOR $7F0400,X
    a.db(0x9F); a.dl(0x7E1000)                          # STA $7E1000,X
    a.db(0xE8)
    a.db(0xE0); a.dw(0x0400)
    a.bra(0xD0, tag + 'rb')
    # DMA ch0: ROM (bank:$A000) -> $2180 (WRAM $7F:4000), $0800 bytes
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x2181)          # WMADD = $014000
    a.db(0xA9, 0x40); a.db(0x8D); a.dw(0x2182)
    a.db(0xA9, 0x01); a.db(0x8D); a.dw(0x2183)
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x4300)          # A -> B, 1 register
    a.db(0xA9, 0x80); a.db(0x8D); a.dw(0x4301)          # B = $2180
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x4302)          # A = bank:$A000
    a.db(0xA9, 0xA0); a.db(0x8D); a.dw(0x4303)
    a.db(0xA9, bank); a.db(0x8D); a.dw(0x4304)
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x4305)          # count $0800
    a.db(0xA9, 0x08); a.db(0x8D); a.dw(0x4306)
    # DMA ch1: ROM (bank:$B000) -> $2118/9 (VRAM), $0800 bytes
    a.db(0xA9, 0x80); a.db(0x8D); a.dw(0x2115)          # VMAIN increment on $2119
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x2116)
    a.db(0x8D); a.dw(0x2117)
    a.db(0xA9, 0x01); a.db(0x8D); a.dw(0x4310)          # 2 registers
    a.db(0xA9, 0x18); a.db(0x8D); a.dw(0x4311)
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x4312)
    a.db(0xA9, 0xB0); a.db(0x8D); a.dw(0x4313)
    a.db(0xA9, bank); a.db(0x8D); a.dw(0x4314)
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x4315)
    a.db(0xA9, 0x08); a.db(0x8D); a.dw(0x4316)
    # DMA ch2: WRAM $7F:0000 -> VRAM, $0400 bytes
    a.db(0xA9, 0x01); a.db(0x8D); a.dw(0x4320)
    a.db(0xA9, 0x18); a.db(0x8D); a.dw(0x4321)
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x4322)
    a.db(0x8D); a.dw(0x4323)
    a.db(0xA9, 0x7F); a.db(0x8D); a.dw(0x4324)
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x4325)
    a.db(0xA9, 0x04); a.db(0x8D); a.dw(0x4326)
    a.db(0xA9, 0x07); a.db(0x8D); a.dw(0x420B)          # start ch0..2
    # B-bus WRAM reads: WMADD = $014000, read 256 bytes through $2180 into $7E:2000
    a.db(0xA9, 0x00); a.db(0x8D); a.dw(0x2181)
    a.db(0xA9, 0x40); a.db(0x8D); a.dw(0x2182)
    a.db(0xA9, 0x01); a.db(0x8D); a.dw(0x2183)
    a.db(0xA2); a.dw(0)
    a.label(tag + 'bb')
    a.db(0xAD); a.dw(0x2180)                            # LDA $2180
    a.db(0x9F); a.dl(0x7E2000)                          # STA $7E2000,X
    a.db(0xE8)
    a.db(0xE0); a.dw(0x0100)
    a.bra(0xD0, tag + 'bb')
    # read the DMA'd copy back and compare with ROM (data reads at both speeds)
    a.db(0xA2); a.dw(0)
    a.label(tag + 'cmp')
    a.db(0xBF); a.dl(0x7F4000)                          # LDA $7F4000,X
    a.db(0xDD); a.dw(0xA000)                            # CMP $A000,X (DBR bank)
    a.db(0xF0, 0x04)                                    # BEQ +4
    a.db(0xEE); a.dw(0x0000)                            # INC $0000 (error count, WRAM)
    a.db(0xEA)                                          # NOP
    a.db(0xE8)
    a.db(0xE0); a.dw(0x0800)
    a.bra(0xD0, tag + 'cmp')


def main(out):
    rom = bytearray(0x10000)
    # pseudo-random data in $9000-$BFFF of both banks (LFSR)
    x = 0xACE1
    for i in range(0x1000, 0x4000):
        x = ((x >> 1) ^ (-(x & 1) & 0xB400)) & 0xFFFF
        rom[i] = x & 0xFF
        rom[0x8000 + i] = (x >> 8) & 0xFF
    # code at $8000 (file 0): reset -> native mode, MEMSEL = 1, bank $80 pass, bank $00 pass
    a = Asm(0x008000)
    a.db(0x78, 0x18, 0xFB)                              # SEI; CLC; XCE
    a.db(0xC2, 0x10)                                    # REP #$10 (16-bit X/Y)
    a.db(0xE2, 0x20)                                    # SEP #$20 (8-bit A)
    a.db(0xA2); a.dw(0x1FFF); a.db(0x9A)               # LDX #$1FFF; TXS
    a.db(0xA9, 0x01); a.db(0x8D); a.dw(0x420D)          # MEMSEL = 1 (FastROM)
    a.db(0xA9, 0x80); a.db(0x8D); a.dw(0x2100)          # force blank
    a.label('loop')
    a.jml('fast')                                       # into bank $80
    a.label('fast_ret')
    body(a, 's', 0x00)                                  # slow pass from bank $00
    a.db(0xEE); a.dw(0x0002)                            # INC $0002 (pass counter)
    a.jml(0x008000 + 0)                                 # placeholder, fixed below
    jml_back_pos = len(a.b) - 3
    a.label('fast')
    body(a, 'f', 0x80)
    a.jml('slowcont')
    code = a
    # the fast pass runs at bank $80: its labels are the same offsets + $800000
    extra = {'fast': a.labels['fast'] | 0x800000, 'slowcont': a.labels['fast_ret']}
    code.resolve(extra)
    code.b[jml_back_pos:jml_back_pos + 3] = bytes([a.labels['loop'] & 0xFF, (a.labels['loop'] >> 8) & 0xFF, 0x00])
    assert len(code.b) < 0x1000, len(code.b)
    rom[0:len(code.b)] = code.b
    # header ($7FC0)
    hdr = 0x7FC0
    rom[hdr:hdr + 21] = b'CH96 PSRAM WINDOW    '
    rom[hdr + 0x15] = 0x30            # LoROM, FastROM
    rom[hdr + 0x16] = 0x00
    rom[hdr + 0x17] = 0x06            # 64 KB
    rom[hdr + 0x18] = 0x00
    rom[hdr + 0x3C] = 0x00; rom[hdr + 0x3D] = 0x80   # reset vector $8000
    s = sum(rom) & 0xFFFF
    rom[hdr + 0x1C:hdr + 0x1E] = bytes([(s ^ 0xFFFF) & 0xFF, (s ^ 0xFFFF) >> 8])
    rom[hdr + 0x1E:hdr + 0x20] = bytes([s & 0xFF, s >> 8])
    open(out, 'wb').write(rom)
    print(f"{out}: code {len(code.b)} bytes")


if __name__ == '__main__':
    main(sys.argv[1])
