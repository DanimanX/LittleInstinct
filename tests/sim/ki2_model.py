"""KI2 v1.4 background renderer - behavioural model.

A readable re-statement of the routine at 0x8802D4C0 (and its helpers
0x8802DB44, 0x8802DB68, 0x8802DBB4, 0x8802DCB8). It is the specification for
a hardware implementation: given the same memory, it must leave memory
byte-for-byte as the game's own code does (stack scratch excepted).

Memory is accessed through the same Mem object the interpreter uses, at
32-bit virtual addresses. Pixels are 16-bit RGB555 (bit 15 is carried along).

Per frame, for 240 output rows:
  1. (optional) overlay row: an RLE row of 16 solid colours, or a blank row.
  2. decode: a command stream builds a 320-pixel "staging" row at k0 by
     copying runs from two source layers (adjacent depth planes, each a list
     of row records), an animated special layer, or by skipping within them.
  3. deferred seam fixes for runs that asked for them.
  4. compose: the staging row is copied into the row above it in
     displacement runs; each run is shifted right by 0..N pixels taken from a
     16-entry table scaled by the sub-step scroll (k1 & 7), optionally
     averaging each pixel with its right neighbour. Columns 312..319 of the
     output row are then cleared.
  Command and displacement streams are re-used for two consecutive rows
  (vertical 2x), while the layer records advance every row.
"""
M32_ = 0xFFFFFFFF
class Mem:
    VRAM = 0x80000
    RAM_BASE, RAM_SIZE = 0x08000000, 0x800000

    def __init__(self, ram_image=None):
        self.vram = bytearray(self.VRAM)
        self.ram = bytearray(ram_image) if ram_image is not None else bytearray(self.RAM_SIZE)
        assert len(self.ram) == self.RAM_SIZE
        self.writes = 0

    def _loc(self, vaddr, n):
        vaddr &= M32_
        p = vaddr & 0x1FFFFFFF if vaddr >= 0x80000000 else vaddr
        if p + n <= self.VRAM:
            return self.vram, p
        if self.RAM_BASE <= p and p + n <= self.RAM_BASE + self.RAM_SIZE:
            return self.ram, p - self.RAM_BASE
        raise MemoryError(f'access {n} bytes at {vaddr:08x}')

    def read(self, a, n):
        buf, o = self._loc(a, n)
        return int.from_bytes(buf[o:o + n], 'little')

    def write(self, a, n, v):
        buf, o = self._loc(a, n)
        buf[o:o + n] = (v & ((1 << (8 * n)) - 1)).to_bytes(n, 'little')
        self.writes += 1

    # 32-bit virtual helpers for test setup
    def w32(self, a, v): self.write(a, 4, v)
    def r32(self, a): return self.read(a, 4)



G = lambda off: 0x88800000 + off
LAYER_TAB = 0x88618400
SPECIAL_BASE = 0x88618420
CMD_TAB, DISP_TAB = 0x88618000, 0x88618200
THRESH = 0x8803D170
FB_GLOBAL = 0x88037D18
ROW = 0x280          # bytes per row (320 px)
ROWS_BYTES = 0x25800  # 240 rows
M32 = 0xFFFFFFFF


def s8(v): return v - 0x100 if v & 0x80 else v
def s16(v): return v - 0x10000 if v & 0x8000 else v
def s32(v):
    v &= M32
    return v - (1 << 32) if v & 0x80000000 else v


# The game reaches its colour table at virtual 0x0, which its TLB maps to RAM
# physical 0x0809_0000 (KSEG0 0x8809_0000), not to VRAM.
COLTAB = 0x88090000

class Bus:
    """Typed access helpers over Mem (all addresses 32-bit virtual)."""
    def __init__(self, m: Mem):
        self.m = m
    def u8(self, a): return self.m.read(a & M32, 1)
    def s8(self, a): return s8(self.u8(a))
    def u16(self, a): return self.m.read(a & M32, 2)
    def s16(self, a): return s16(self.u16(a))
    def u32(self, a): return self.m.read(a & M32, 4)
    def s32(self, a): return s32(self.u32(a))
    def q(self, a): return self.m.read(a & M32, 8)          # any alignment
    def w8(self, a, v): self.m.write(a & M32, 1, v)
    def w16(self, a, v): self.m.write(a & M32, 2, v)
    def w32(self, a, v): self.m.write(a & M32, 4, v)
    def wq(self, a, v): self.m.write(a & M32, 8, v)          # any alignment

    def qcopy(self, dst, src, dst_end):
        """Copy 8 bytes at a time, in order, until dst reaches dst_end.
        (The game's LDL/LDR + SDL/SDR loops; may write past the run end.)"""
        while dst != dst_end:
            self.wq(dst, self.q(src))
            dst = (dst + 8) & M32
            src = (src + 8) & M32

    def qfill0(self, start, end):
        while start != end:
            self.wq(start, 0)
            start = (start + 8) & M32


def chunk_end(start, nbytes):
    """End address of the 8-byte copy loop for a run of nbytes."""
    return (start + (nbytes & ~7) + 8) & M32


def avg2(p0, p1):
    """Seam blend used by 0x8802DB44: floor-average, low bit of each channel lost."""
    return (((p0 >> 1) & 0x3DEF) + ((p1 >> 1) & 0x3DEF)) & 0xFFFF


def avg_q(a, b):
    """Compositor blend of four pixels with their right neighbours: rounded
    per-channel average, done as ONE 64-bit add exactly as the game does
    (DADDU). Note the quirk: if a pixel has bit 15 set, its +0x0421 rounding
    carries into bit 0 of the next pixel before masking."""
    M64 = (1 << 64) - 1
    r = (((a + 0x0421042104210421) & M64) & 0x7BDE7BDE7BDE7BDE) + (b & 0x7BDE7BDE7BDE7BDE)
    return (r & M64) >> 1


class Renderer:
    def __init__(self, m: Mem):
        self.b = Bus(m)

    # ---- globals -------------------------------------------------------
    @property
    def flagA(self): return self.b.u8(G(-0xA30))     # half-width special layer
    @property
    def flagB(self): return self.b.u8(G(-0xA2F))     # vertical-offset stage variant
    @property
    def mode(self): return self.b.u8(G(-0xA40))      # overlay mode (0 none, 1, 2)

    def render(self, k0, k1):
        b = self.b
        k0 &= M32
        k1 = s32(k1)
        if k1 >= 0x310:
            k1 = 0x310
        b.w32(G(-0xA3C), b.u32(G(-0xA3C)) + 1)          # frame counter
        b.w32(G(-0xA38), 0)                              # row counter B (+ pad)
        b.w32(G(-0xA34), 0)                              # row counter A (+ pad)
        if self.flagA:
            b.w32(G(-0xA3C), 0)
        step = k1 >> 3

        # depth layer pair from the scroll position
        i = 0
        while not (step < b.u8(THRESH + i)):
            i += 1
        lay = (LAYER_TAB + 4 * (i - 1)) & M32
        rec0, rec1 = b.u32(lay), b.u32(lay + 4)
        special = (b.u32(SPECIAL_BASE) + 8) & M32
        cmd = b.u32(CMD_TAB + 4 * step)
        disp = b.u32(DISP_TAB + 4 * step)

        if self.flagB or self.mode:
            self.overlay_setup()
        if self.flagB:
            v = -b.s8(0x887F56F4)
            b.w16(G(-0xA38), v)
            if v > 0:
                special = (special + ROW * v) & M32

        # displacement table: shift (bytes, bit0 = blend) for each of 16 depths
        sub = k1 & 7
        for a in range(16):
            t = max(a * sub - 2, 0) >> 2
            b.w8(G(-0xA28) + a, t)

        k0 = (k0 + ROW) & M32
        end = (k0 + ROWS_BYTES) & M32
        b.w32(G(-0xA14), cmd)
        b.w32(G(-0xA10), disp)
        x = 0
        while True:
            # ---- per-row ---------------------------------------------------
            b.w32(G(-0x9E8), G(-0xA08))           # empty deferred-seam list
            if (self.flagB and b.s16(G(-0xA38)) >= 0x7A) or self.mode:
                if b.s16(rec0) == 2 and b.s16(rec1) == 2:
                    self.overlay_row(k0, 0)
                    b.w8(G(-0x9E4), 1)
                else:
                    self.overlay_row(k0, 0x500)
                    b.w8(G(-0x9E4), 0)

            src0, src1 = (rec0 + 2) & M32, (rec1 + 2) & M32
            rec0 = (rec0 + b.s16(rec0)) & M32
            rec1 = (rec1 + b.s16(rec1)) & M32
            # decode the staging row at k0
            while True:
                op = b.s8(cmd); cmd += 1
                n = 4
                if op & 0x40:
                    n = b.s8(cmd); cmd += 1
                    if n < 0:
                        if op >= 0:
                            n = ((op & 3) << 7) | (n & 0x7F)
                            x, k0, src0, src1 = self.special_run(op, n, x, k0, src0, src1, special)
                            if x != 320:
                                continue
                            break
                        amt = ((op & 0xF) << 7) | (n & 0x7F)
                        if op & 0x10:
                            amt = -amt
                        if op & 0x20:
                            src1 = (src1 + 2 * amt) & M32
                        else:
                            src0 = (src0 + 2 * amt) & M32
                        continue
                nb = 2 * n
                if n:
                    x += n
                    if op >= 0:
                        src = src0 + 2 * (op & 0x3F)
                    else:
                        src = src1 + 2 * ((op & 0x3F) - 0x40)
                    b.qcopy(k0, src & M32, chunk_end(k0, nb))
                k0 = (k0 + nb) & M32
                src0 = (src0 + nb) & M32
                src1 = (src1 + nb) & M32
                if x == 320:
                    break
            self.deferred_seams()
            disp = self.compose(k0, disp)

            # ---- row end ---------------------------------------------------
            saved = b.u32(G(-0xA14))
            if saved:
                cmd, disp = saved, b.u32(G(-0xA10))
                b.w32(G(-0xA14), 0)
            else:
                b.w32(G(-0xA14), cmd)
                b.w32(G(-0xA10), disp)
            b.w16(G(-0xA34), (b.u16(G(-0xA34)) + 1) & 0xFFFF)
            rb = s16((b.u16(G(-0xA38)) + 1) & 0xFFFF)
            b.w16(G(-0xA38), rb)
            if rb > 0:
                special = (special + (0x140 if self.flagA else ROW)) & M32
            x = 0
            b.wq(k0 - 0x288, 0)      # output row columns 316..319
            b.wq(k0 - 0x290, 0)      # output row columns 312..315
            if not (s32(k0) < s32(end)):
                break
        # clear the last two rows of the frame buffer named by the global
        fe = (b.u32(FB_GLOBAL) + ROWS_BYTES) & M32
        b.qfill0((fe - 0x500) & M32, fe)

    # ---- special (animated) layer run: 0x8802D9B0 --------------------------
    def special_run(self, op, n, x, k0, src0, src1, special):
        b = self.b
        src = special + 2 * x
        x += n
        nb = 2 * n
        frame = s32(b.u32(G(-0xA3C)))
        rb = b.s16(G(-0xA38))
        if self.flagB and rb >= 0x66:
            off = 0
        else:
            # horizontal drift: (frame*16 / (row+110)) mod 320, C-style signed
            num, den = s32((frame << 4) & M32), rb + 0x6E
            q = abs(num) // abs(den)
            if (num < 0) != (den < 0):
                q = -q
            q = s32(q)
            r = abs(q) % 320
            off = -r if q < 0 else r
        src = (src + 2 * off) & M32
        start = k0
        if (self.flagB and b.s16(G(-0xA38)) >= 0x7A) or b.s8(G(-0xA40)):
            src = (start + 0x500) & M32           # copy from two rows below
        if not b.u8(G(-0x9E4)):
            b.qcopy(start, src, chunk_end(start, nb))
        run_end = (start + nb) & M32
        mask = 2 if b.u16(G(-0xA34)) & 1 else 1    # odd/even row selects flag bit
        p = start
        if (op >> 2) & mask:                       # extend run one pixel left
            v = b.u16(p)
            p -= 2
            b.w16(p, v)
        if (op >> 4) & mask:                       # blend its right edge later
            lst = b.u32(G(-0x9E8))
            b.w32(lst, run_end)
            b.w32(G(-0x9E8), lst + 4)
        p -= 2                                     # blend the left seam
        b.w16(p, avg2(b.u16(p), b.u16(p + 2)))
        k0 = (k0 + nb) & M32
        return x, k0, (src0 + nb) & M32, (src1 + nb) & M32

    # ---- 0x8802DB68 ----------------------------------------------------------
    def deferred_seams(self):
        b = self.b
        e = G(-0xA08)
        end = b.u32(G(-0x9E8))          # read once, as the game does
        while e != end:
            t = b.u32(e)
            v = b.u16(t - 2)
            b.w16(t, v)
            b.w16(t - 2, avg2(b.u16(t - 2), b.u16(t)))
            e += 4

    # ---- 0x8802D8DC ----------------------------------------------------------
    def compose(self, k0, disp):
        b = self.b
        src = (k0 - ROW) & M32     # staging row just decoded
        dst = (k0 - 2 * ROW) & M32  # output row above it
        left = 312
        while left > 0:
            depth, n = b.u8(disp), b.u8(disp + 1)
            disp += 2
            left -= n
            nb = 2 * n
            sh = b.u8(G(-0xA28) + depth)
            s = (src + (sh & ~1)) & M32
            s_end = (src + (nb & ~7) + 8 + (sh & ~1)) & M32
            d = dst
            if sh & 1:
                while s != s_end:
                    b.wq(d, avg_q(b.q(s), b.q(s + 2)))
                    s = (s + 8) & M32
                    d = (d + 8) & M32
            else:
                while s != s_end:
                    b.wq(d, b.q(s))
                    s = (s + 8) & M32
                    d = (d + 8) & M32
            dst = (dst + nb) & M32
            src = (src + nb) & M32
        return disp

    # ---- 0x8802DCB8 ----------------------------------------------------------
    def overlay_setup(self):
        b = self.b
        wrap = 0x62 if self.mode == 2 else 0x64
        sh = 1
        if self.flagB:
            wrap, sh = 0xC4, 2
        b.w8(G(-0x9DC), 0xFE)                      # row counter = -2
        anim = b.u8(G(-0x9DB)) + 1
        if anim == wrap:
            anim = 0
        b.w8(G(-0x9DB), anim)
        base = SPECIAL_BASE
        if self.flagB:
            b.w8(G(-0x9DC), 0)
            base += 4
        b.w32(G(-0x9E0), b.u32(base + 4 + 4 * (anim >> sh)))
        pal = b.u32(base)
        for j in range(16):                        # 16 solid colours at 0x00..0xF0
            v = b.u16(pal + 2 * j)
            for k in range(4):
                b.w16(COLTAB + 16 * j + 2 * k, v)

    # ---- 0x8802DBB4 ----------------------------------------------------------
    def overlay_row(self, k0, off):
        b = self.b
        cnt = b.s8(G(-0x9DC))
        row = (k0 + off) & M32
        if self.mode == 2 and cnt >= 0x46:
            b.w8(G(-0x9DC), cnt + 1)
            b.qfill0(row, (row + ROW) & M32)
            return
        if (self.flagB and cnt == 0x28) or cnt == 0x78:
            return
        cnt += 1
        b.w8(G(-0x9DC), cnt)
        if cnt <= 0:
            b.qfill0(row, (row + ROW) & M32)
            return
        p = b.u32(G(-0x9E0))
        x, end = row, (row + ROW) & M32
        while x != end:
            c = b.u8(p); p += 1
            w = 2 * (c & 0xF) + 2
            colour = b.q(COLTAB + (c & 0xF0))      # solid qword at 16*colour
            d, de = x, chunk_end(x, w)
            while d != de:
                b.wq(d, colour)
                d = (d + 8) & M32
            x = (x + w) & M32
        b.w32(G(-0x9E0), p)
