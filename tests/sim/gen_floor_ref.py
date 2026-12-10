#!/usr/bin/env python3
"""V250: test data for the triangle engine (tb_bg_stub, floor section).

Reads the floor calls of one frame as MAME logged them (lines
`C pc a0 a1 a2 a3 t0 t1 v1 s1 s2 s3 gp ra`, one frame after each `F`), runs
KI1's own routines 0x8801C740 / 0x8801C820 on them instruction for
instruction, and writes:
into the directory given:
  floor_cmds.hex  12 words a call, as the stub queues them (a0 a2 t0 t1 s1
                  s2 s3 gp v1 a1 rows dir); calls with no rows are left out
  floor_fb.hex    both framebuffer pages afterwards, a 16-bit word a line,
                  from byte 0x30000 to 0x7D7FF
It also checks the stub's exit registers against the routine's.

The memory the bench starts from: every SDRAM word 0xDEAD, except the ramp
regions below, which hold ramp_word(w) for SDRAM word w.

    tests/sim/gen_floor_ref.py tests/sim/data/floor_calls.txt OUTDIR [frame]

floor_calls.txt is frame 0 of such a log (Orchid's rooftop, KI1 v1.5D).
"""
import os
import sys

M = 0xFFFFFFFF
RAMPS = [(0x0860F000, 0x08610000), (0x08035000, 0x08036000)]
FB_LO, FB_HI = 0x30000, 0x7D800


def s32(x):
    x &= M
    return x - (1 << 32) if x & 0x80000000 else x


def word_of(pa):
    if pa < 0x0800_0000:
        return pa >> 1
    return (0x0010_0000 + (pa - 0x0800_0000)) >> 1


def ramp_word(w):
    return ((w * 40503) >> 5) & 0xFFFF


def lh(pa):
    for lo, hi in RAMPS:
        if lo <= pa < hi:
            return ramp_word(word_of(pa))
    return 0xDEAD


def run(r, fb, c820):
    """The routine, as disassembled. r: dict of 32-bit registers."""
    a0, a1, a2, a3 = r['a0'], s32(r['a1']), r['a2'], s32(r['a3'])
    t0, t1, v1, s1, s2, s3, gp = (r[k] for k in ('t0', 't1', 'v1', 's1', 's2', 's3', 'gp'))
    if not a3 < 240:
        a3 = 239
    a3 += 1
    if a1 < a3:
        while True:
            if a1 >= 0:
                if not c820:
                    t5 = s32(a0) >> 16 << 1
                    t6 = s32(a2) >> 16 << 1
                    s4 = s3
                    ok = t5 < 639 and t6 >= 0
                    if ok:
                        if t5 < 0:
                            s4 = (s4 + s32((-t5 >> 1) * s32(s2))) & M
                            t5 = 0
                        if not t6 < 639:
                            t6 = 638
                        t6 += 2
                        assert t5 <= t6, "routine would run away"
                        while t5 != t6:
                            idx = s32(s4) >> 20
                            col = lh(((gp + 2 * idx) & M) & 0x1FFFFFFF)
                            t5 += 2
                            s4 = (s4 + s2) & M
                            fb[(v1 & 0x1FFFFFFF) + t5 - 2] = col
                else:
                    t6 = s32(a2) >> 16 << 1
                    t5 = s32(a0) >> 16 << 1
                    s4 = s3
                    ok = t6 < 639 and t5 >= 0
                    if ok:
                        if t6 < 0:
                            t6 = 0
                        if not t5 < 639:
                            s4 = (s4 + s32(((t5 - 638) >> 1) * s32(s2))) & M
                            t5 = 638
                        t6 -= 2
                        if t6 < t5:
                            while True:
                                idx = s32(s4) >> 20
                                col = lh(((gp + 2 * idx) & M) & 0x1FFFFFFF)
                                t5 -= 2
                                s4 = (s4 + s2) & M
                                fb[(v1 & 0x1FFFFFFF) + t5 + 2] = col
                                if t5 == t6:
                                    break
            a1 += 1
            s3 = (s3 + s1) & M
            v1 = (v1 + 640) & M
            a0 = (a0 + t0) & M
            if a1 == a3:
                a2 = (a2 + t1) & M
                break
            a2 = (a2 + t1) & M
    return dict(a0=a0, a1=a1 & M, a2=a2, a3=a3 & M, v1=v1, s3=s3)


def stub(r):
    """What the stub queues and returns (tools/gen_floor_stub.py)."""
    a1, a3 = s32(r['a1']), s32(r['a3'])
    if not a3 < 240:
        a3 = 239
    a3 += 1
    n = a3 - a1
    out = dict(r, a3=a3 & M)
    if n <= 0:
        return None, out
    cmd = [r['a0'], r['a2'], r['t0'], r['t1'], r['s1'], r['s2'], r['s3'], r['gp'],
           r['v1'], r['a1'], n]
    out.update(a0=(r['a0'] + r['t0'] * n) & M, a2=(r['a2'] + r['t1'] * n) & M,
               s3=(r['s3'] + r['s1'] * n) & M, v1=(r['v1'] + 640 * n) & M, a1=a3 & M)
    return cmd, out


def main():
    log, outdir = sys.argv[1], sys.argv[2]
    frame = int(sys.argv[3]) if len(sys.argv) > 3 else 0
    frames, cur = [], None
    for line in open(log):
        if line.startswith('F'):
            cur = []
            frames.append(cur)
        elif line.startswith('C ') and cur is not None:
            f = [int(x, 16) & M for x in line.split()[1:]]
            cur.append(f)
    calls = frames[frame]
    fb = {}
    cmds = []
    for f in calls:
        pc, a0, a1, a2, a3, t0, t1, v1, s1, s2, s3, gp, ra = f
        r = dict(a0=a0, a1=a1, a2=a2, a3=a3, t0=t0, t1=t1, v1=v1, s1=s1, s2=s2, s3=s3, gp=gp)
        c820 = pc == 0x8801C820
        want = run(r, fb, c820)
        cmd, got = stub(r)
        for k in want:
            assert want[k] == got[k], (k, hex(want[k]), hex(got[k]))
        if cmd:
            cmds.append(cmd + [1 if c820 else 0])
    with open(os.path.join(outdir, 'floor_cmds.hex'), 'w') as fh:
        for c in cmds:
            for w in c:
                fh.write(f"{w & M:08x}\n")
    with open(os.path.join(outdir, 'floor_fb.hex'), 'w') as fh:
        for a in range(FB_LO, FB_HI, 2):
            fh.write(f"{fb.get(a, 0xDEAD):04x}\n")
    px = len(fb)
    print(f"{len(calls)} calls, {len(cmds)} queued, {px} pixels written", file=sys.stderr)


if __name__ == '__main__':
    main()
