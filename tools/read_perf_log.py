#!/usr/bin/env python3
"""Decode the perf log the core saves to the SD card (V245+).

The core keeps a 64-record ring of the Perf overlay's numbers, one record
every 1.34 s (src/fpga/pocket_rtl/ki_perf_log.sv), and APF writes it to the
"Perf log" data slot's .sav file in Saves/ when the core is exited.

    tools/read_perf_log.py /run/media/$USER/<card>/Saves/killerinstinct/...sav
"""
import struct
import sys

VBLANK = 0x0CEF  # one vblank at 50 MHz in units of 256 cycles


def records(data):
    out = []
    for off in range(0, len(data) - 31, 32):
        w = struct.unpack_from("<8I", data, off)
        seq, fp = w[0] >> 16, w[0] & 0xFFFF
        if seq == 0 or w == (0xFFFFFFFF,) * 8:
            continue
        out.append(dict(
            seq=seq, fp=fp,
            cy=w[1] >> 16, bb=w[1] & 0xFFFF,
            bw=w[2] >> 16, bm=w[2] & 0xFFFF,
            bn=w[3] >> 16, wb=w[3] & 0xFFFF,
            ds=w[4] & 0xFFFFFF, arlo=w[4] >> 24, md=w[5],
            ky=w[6] >> 24, ar=w[6] & 0xFFFFFF,
            sg=w[7]))
    return sorted(out, key=lambda r: r["seq"])


def main():
    data = open(sys.argv[1], "rb").read()
    recs = records(data)
    if not recs:
        print("no records (was the core exited after a run?)")
        return
    print(" seq    fps  CY/vbl  BB%  BW%  BM/BB  BN    WB  mode  k y  "
          "DS      armed  fill0B80 fill0BA0 stub disarm  SG")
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
              f" {r['arlo'] >> 4:6d}"
              f"  {r['sg']:08X}")


if __name__ == "__main__":
    main()
