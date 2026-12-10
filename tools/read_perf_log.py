#!/usr/bin/env python3
"""Decode the perf log the core saves to the SD card (V245+).

The core keeps a 64-record ring of the Perf overlay's numbers, one record
every 1.34 s (src/fpga/pocket_rtl/ki_perf_log.sv), and APF writes it to the
"Perf log" data slot's .sav file in Saves/ when the core is exited.

    tools/read_perf_log.py /run/media/$USER/<card>/Saves/killerinstinct/...sav
    tools/read_perf_log.py <sav> --prof 20-45     # PC profile of seq 20..45

V247+ files also hold 256 PC samples per record (one every 2^18 clocks, the
last instruction retired) at offset 0x10000; --prof histograms the samples of
the records named, in 64-byte bins, with the vblank wait loop shown apart.
"""
import collections
import struct
import sys

PC_BASE = 0x10000
IDLE = range(0x88001400, 0x88001440)

VBLANK = 0x0CEF  # one vblank at 50 MHz in units of 256 cycles


def records(data):
    out = []
    for off in range(0, min(len(data), 0x800) - 31, 32):
        w = struct.unpack_from("<8I", data, off)
        seq, fp = w[0] >> 16, w[0] & 0xFFFF
        if seq == 0 or w == (0xFFFFFFFF,) * 8:
            continue
        out.append(dict(
            slot=off // 32, seq=seq, fp=fp,
            cy=w[1] >> 16, bb=w[1] & 0xFFFF,
            bw=w[2] >> 16, bm=w[2] & 0xFFFF,
            bn=w[3] >> 16, wb=w[3] & 0xFFFF,
            ds=w[4] & 0xFFFFFF, arlo=w[4] >> 24, md=w[5],
            ky=w[6] >> 24, ar=w[6] & 0xFFFFFF,
            sg=w[7]))
    return sorted(out, key=lambda r: r["seq"])


def profile(data, recs, lo, hi, top=40):
    if len(data) < PC_BASE + 0x10000:
        print("no PC samples in this file (pre-V247 core)")
        return
    hist = collections.Counter()
    n = 0
    for r in recs:
        if not lo <= r["seq"] <= hi:
            continue
        for i in range(256):
            (pc,) = struct.unpack_from("<I", data, PC_BASE + 4 * (r["slot"] * 256 + i))
            hist[pc & 0xFFFFFFC0] += 1
            n += 1
    if not n:
        print("no records in that range")
        return
    idle = sum(v for k, v in hist.items() if k in IDLE)
    print(f"{n} samples, seq {lo}..{hi}: busy {100 * (n - idle) / n:.1f}%, "
          f"vblank wait {100 * idle / n:.1f}%")
    for k, v in hist.most_common(top):
        if k in IDLE:
            continue
        print(f"  {k:08X}  {100 * v / n:5.1f}%")


def main():
    data = open(sys.argv[1], "rb").read()
    recs = records(data)
    if len(sys.argv) > 3 and sys.argv[2] == "--prof":
        lo, _, hi = sys.argv[3].partition("-")
        profile(data, recs, int(lo), int(hi or lo))
        return
    if not recs:
        print("no records (was the core exited after a run?)")
        return
    print(" seq    fps  CY/vbl  BB%  BW%  BM/BB  BN    WB  mode  k y  "
          "DS      armed  fill0B80 fill0BA0 stub disarm  sky  flr  SG")
    for r in recs:
        cy = r["cy"] or 1
        ky, ar = r["ky"], r["ar"]
        print(f"{r['seq']:4d} {r['fp'] * 60 / 316:6.1f}  {r['cy'] / VBLANK:5.2f}"
              f"  {100 * r['bb'] / cy:3.0f}  {100 * r['bw'] / cy:3.0f}"
              f"  {(r['bm'] / r['bb'] if r['bb'] else 0):5.2f}"
              f"  {r['bn']:2d} {r['wb']:5d}"
              f"  {'unc ' if r['md'] >> 31 else 'comp'}"
              f"  {ky & 15} {(ky >> 4) & 7}"
              f"  {r['ds']:06X}  {'yes' if ky & 0x80 else 'NO '}"
              f"    {(ar >> 16) & 0xFF:5d} {(ar >> 8) & 0xFF:8d} {ar & 0xFF:4d}"
              f" {r['arlo'] >> 4:6d}  {'sky' if r['arlo'] & 4 else '   '}"
              f" {'flr' if r['arlo'] & 8 else '   '}"
              f"  {r['sg']:08X}")


if __name__ == "__main__":
    main()
