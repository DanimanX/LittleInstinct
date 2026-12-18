#!/usr/bin/env python3
"""KI2 v1.4 background renderer stub for ki2_bg_accel (KI2_ACCEL builds).

The game's renderer at 0x8802D4C0 is entered with $k0 = destination
framebuffer VA and $k1 = scroll. Its first instruction line is served as
`j 0x8FFFF000`; the stub there flushes the data cache (the engine reads and
writes SDRAM directly), waits for the previous job, drops the read-ahead copy and any framebuffer
lines (cache 0x1D), starts the engine and returns at once (overlap; the
bridge fences what the engine has not finished), and leaves the registers the routine leaves:
k0 = k1 = gp = [0x88037D18] + 0x25800. It uses only t0/t1, which the routine
clobbers too. Prints the stub_rom[] initialisers for ki_memory_bridge_pocket.sv.
"""
R = dict(zero=0, at=1, t0=8, t1=9, k0=26, k1=27, gp=28, sp=29, ra=31)
def lui(rt, imm):        return 0x3C000000 | R[rt] << 16 | (imm & 0xFFFF)
def ori(rt, rs, imm):    return 0x34000000 | R[rs] << 21 | R[rt] << 16 | (imm & 0xFFFF)
def addiu(rt, rs, imm):  return 0x24000000 | R[rs] << 21 | R[rt] << 16 | (imm & 0xFFFF)
def addu(rd, rs, rt):    return R[rs] << 21 | R[rt] << 16 | R[rd] << 11 | 0x21
def sw(rt, off, base):   return 0xAC000000 | R[base] << 21 | R[rt] << 16 | (off & 0xFFFF)
def lw(rt, off, base):   return 0x8C000000 | R[base] << 21 | R[rt] << 16 | (off & 0xFFFF)
def cache(op, off, base):return 0xBC000000 | R[base] << 21 | op << 16 | (off & 0xFFFF)
def bne(rs, rt, off):    return 0x14000000 | R[rs] << 21 | R[rt] << 16 | (off & 0xFFFF)
def jr(rs):              return R[rs] << 21 | 0x08
def j(target):           return 0x08000000 | ((target >> 2) & 0x03FFFFFF)
NOP = 0

STUB_VA = 0x8FFFF000
stub = [
    # Overlap: the stub starts the engine and returns. The bridge holds any CPU
    # access to a framebuffer row the engine has not written back, to the
    # renderer's globals and (overlay stages) to the colour table, until it is
    # safe; the page flip waits for the engine too.
    lui('t0', 0xB000),           # 00 MMIO 0xB000_0200
    lw('t1', 0x224, 't0'),       # 04 word 9: wait for the previous frame's job
    lui('t0', 0x8000),           # 08 whole D-cache: index write back + invalidate
    ori('t1', 'zero', 512),      # 0c   (16 KiB, 2 ways, 512 lines, as KI1's stub)
    cache(0x01, 0, 't0'),        # 10 L:
    addiu('t1', 't1', -1),       # 14
    bne('t1', 'zero', -3),       # 18   -> L
    addiu('t0', 't0', 32),       # 1c   (delay slot)
    cache(0x1D, 0, 'zero'),      # 20 drop framebuffer lines and the read-ahead copy
    lui('t0', 0xB000),           # 24
    sw('k0', 0x200, 't0'),       # 28 word 0: destination
    sw('k1', 0x204, 't0'),       # 2c word 1: scroll (the engine clamps it)
    sw('zero', 0x224, 't0'),     # 30 word 9: GO
    lui('t0', 0x8803),           # 34
    lw('t0', 0x7D18, 't0'),      # 38 [0x88037D18]
    lui('t1', 0x0002),           # 3c
    ori('t1', 't1', 0x5800),     # 40 0x25800
    addu('k0', 't0', 't1'),      # 44 what the routine leaves in k0, k1, gp
    addu('k1', 't0', 't1'),      # 48
    jr('ra'),                    # 4c
    addu('gp', 't0', 't1'),      # 50 (delay slot)
]
assert stub[6] == 0x1520FFFD
assert stub[13] == 0x3C088803 and stub[14] == 0x8D087D18
entry = [j(STUB_VA), NOP] + [NOP] * 6      # 0x8802D4C0: the routine's first line

def lines(words):
    words = words + [NOP] * (-len(words) % 8)
    return [words[i:i + 8] for i in range(0, len(words), 8)]

out = []
all_lines = [('entry 0x0802_D4C0 -> j 0x8FFFF000', entry)] + \
            [(f'stub 0x8FFF_F{32*i:03X}', l) for i, l in enumerate(lines(stub))]
for li, (name, l) in enumerate(all_lines):
    out.append(f'    // line {li}: {name}')
    for q in range(4):
        out.append(f"    stub_rom[{4*li+q}] = 64'h{l[2*q+1]:08x}_{l[2*q]:08x};")
print('\n'.join(out))
