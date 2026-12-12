#!/usr/bin/env python3
"""Inputs and checks for tests/sim/run_ki2_stub.sh.

  prep  CAPTURE OUTDIR          write vram.hex / ram.hex (16-bit words) for $readmemh
  check CAPTURE OUTDIR K0 K1    run the reference model (ki2_model.py) on the
                                capture and compare with the bench's memory
"""
import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from ki2_model import Mem, Renderer

def words(b):
    return '\n'.join(f'{b[i] | b[i + 1] << 8:04x}' for i in range(0, len(b), 2)) + '\n'

def readhex(p, n):
    out = bytearray()
    for line in open(p):
        line = line.strip()
        if not line or line.startswith('//'):
            continue
        v = int(line, 16)
        out += bytes((v & 0xFF, v >> 8))
    assert len(out) == n, (p, len(out), n)
    return out

cmd, cap, d = sys.argv[1], sys.argv[2], sys.argv[3]
data = open(cap, 'rb').read()
ram, vram = data[:0x800000], data[0x800000:0x880000]
if cmd == 'prep':
    open(f'{d}/vram.hex', 'w').write(words(vram))
    open(f'{d}/ram.hex', 'w').write(words(ram))
    sys.exit(0)
k0, k1 = int(sys.argv[4], 16), int(sys.argv[5])
m = Mem(ram); m.vram[:] = vram
Renderer(m).render(k0, k1)
hv = readhex(f'{d}/vram_out.hex', 0x80000)
hr = readhex(f'{d}/ram_out.hex', 0x800000)
vd = [i for i in range(0x80000) if hv[i] != m.vram[i]]
rd = [i for i in range(0x800000) if hr[i] != m.ram[i]]
print('VRAM differing offsets:', [hex(x) for x in vd[:16]]) if 0 < len(vd) <= 16 else None
print(f'VRAM bytes differing: {len(vd)}' + (f' (first 0x{vd[0]:05x})' if vd else ''))
print(f'RAM bytes differing:  {len(rd)}' + (f' (first 0x{0x08000000 + rd[0]:08x})' if rd else ''))
print('MATCH' if not vd and not rd else 'MISMATCH')
sys.exit(0 if not vd and not rd else 1)
