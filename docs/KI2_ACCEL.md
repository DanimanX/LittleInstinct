# KI2_ACCEL: Killer Instinct 2's background renderer in hardware

Contributed by **EmDav**.

A build option that runs Killer Instinct 2 (v1.4) at up to 60 fps on the Pocket.
KI2's background renderer (`0x8802D4C0`, about 40% of a fight frame on the
CPU) is replaced by a hardware engine, `ki2_bg_accel`, that runs beside the CPU.

It is **off by default**. The device cannot hold KI1's `ki_bg_accel` and this
engine together (the KI2 build uses 18,257 of 18,480 ALMs), so it is a
separate, KI2-only build:

```sh
tools/build_pocket.sh --ki2                                  # Linux / Quartus 25.1
powershell -ExecutionPolicy Bypass -File tools\build_ki2.ps1  # Windows / Quartus 23.1 Lite
```

Both add `VERILOG_MACRO "KI2_ACCEL=1"` to `pocket_ki.qsf` for that build only
and put the file back afterwards. Without the macro the bridge, the stub ROM and
KI1's accelerators are exactly as in v1.2.7. KI1 still boots on a KI2 build, but
without its accelerator.

## Results on the Pocket (KI2 v1.4, same stage and fighters)

| Build | Fight frame rate | CPU time on the background |
|---|---|---|
| LittleInstinct v1.2.7 | 30 fps (locked) | 39% (software) |
| KI2_ACCEL, engine only (stub waits) | 52–60 fps | 25% (waiting) |
| KI2_ACCEL, engine beside the CPU (this tree) | 57–60 fps | 0.7%; 34% of each frame idle |

From the perf log (data slot 10), 5.4 s windows, explosion stage, no visual
faults seen. Timing closed (worst slack +0.025 ns, Quartus 23.1 Lite, seed 1).

## How it works

**Arming and stub** (`ki_memory_bridge_pocket.sv`, `tools/gen_ki2_stub.py`).
When KI2's own line `0x0802_D4C0` arrives from SDRAM with its known second word
(`2b610310`), the bridge arms; from then on that line is served as
`j 0x8FFFF000` from the stub ROM. The stub waits for the previous job (a read of
word 9 is held while busy), writes back and invalidates the D-cache, drops the
read-ahead copy (`cache 0x1D`), writes k0 (destination) and k1 (scroll) to the
MMIO window, starts the engine (word 9) and **returns at once**, leaving
k0 = k1 = gp = `[0x88037D18] + 0x25800` as the routine does.
`tools/gen_ki2_stub_wait.py` is the simpler stub that waits for the engine.

**Fence** (bridge, `KI2_ACCEL` branch of `fence_hold`). While the engine runs, a
CPU access waits if it is to a frame row the engine has not written back yet
(`fence_lo..fence_hi`, VRAM line numbers from the engine; rows are released top
to bottom, the last ten at the end because the frame-end clear may touch them),
to the renderer's globals (`0x087F_F580..F67F`) or, on stages with the overlay,
to the colour table (`0x0809_0000`, which VA 0 maps to). The page flip already
waits for `bg_busy` (`fence_flip`). A CPU request that has waited goes before
the engine's next SDRAM transfer.

**Engine** (`ki2_bg_accel.sv`: command decode, compose, overlay and special
layers, frame-end globals; `ki2_access.sv`: memory unit). A rolling 6-row VRAM
window (4 banks of 512×16 M10K) with a flusher that gathers each line before
claiming the port; 27 RAM line slots (8 per depth layer) with read-ahead up to
3 lines past the furthest line read; one 16-word SDRAM transaction at a time on
the bridge's bg port. About 4.9 ms per frame on the real SDRAM path
(memory-bound: ~15 cycles per 32-byte read, ~12 per write).

**D-cache** (`cpu_datacache.vhd`). `cache 0x1D` now drops the read-ahead copy
even when no framebuffer line was seen: the engine writes RAM behind the CPU,
so a staged copy can be stale. KI1's stubs issue the same op; behaviour for
them only changes in that the copy is dropped in more cases.

## Verification

- `tests/sim/run_ki2_stub.sh`, `run_ki2_real.sh <capture.ram> <k0> <k1>`: the
  bridge with the engine on a KI2 RAM capture (no game data in the tree), the
  first with an ideal SDRAM, the second through `ki_sdram_adapter` /
  `ki_sdram_x2` / `ki_sdram_burst` and a chip model. They check the frame
  byte-for-byte against `ki2_model.py`, a restatement of the game routine
  (checked byte-for-byte against KI2's own code, run in a MIPS interpreter,
  while it was written), and the overlap:
  frame lines the CPU reads during the job are already final, its stores into
  released rows survive, globals and colour table wait. Options: `+vid=N
  +dcs=N` (scanout and sound traffic), `+hog=N` (CPU RAM traffic), `+coltab`.
- `tools/check_ki2_drivers.py`: Quartus 23.1 ties an `output logic x = C` that
  nothing assigns to 0 (warning 10034) where Verilator keeps C. That made every
  engine burst 0 words long on hardware; the script catches it.
- `tests/sim/run_bg_stub.sh` (KI1) gives the same results with and without these
  changes (its 21 "fill completed" failures are already there in v1.2.7).

## Known limits

- KI2 only; KI1 runs unaccelerated on this build.
- On some stages the fighters' shadows (`0x88018A24`, `0x88018B68`) read the
  bottom rows right after the background, so the CPU waits for the engine
  there and the gain from running beside it is smaller.
