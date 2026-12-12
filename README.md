# LittleInstinct

<p align="center">
  <img src="docs/assets/banner.png" alt="LittleInstinct - Killer Instinct openFPGA Core" width="640">
</p>

An openFPGA port of the **Midway Killer Instinct arcade hardware** (R4600 MIPS III, DCS audio, ATA hard disk) for the **Analogue Pocket**, based on [`MiSTer-devel/Arcade-KillerInstinct_MiSTer`](https://github.com/MiSTer-devel/Arcade-KillerInstinct_MiSTer).

> **Status: v1.2.7 — Killer Instinct (v1.5d) runs on the Analogue Pocket at full speed (up to 60 fps) with hardware-accelerated backgrounds, 3D floor/textured polygons, edge anti-aliasing, RLE/fill layers, and additive glow blits.** Timing is closed at all four corners on a single PLL and the Verilator test suite (`tests/sim/run_bg_stub.sh`) passes.

## Supported games

| Game | Set | ROM file | HDD image | Status |
|---|---|---|---|---|
| Killer Instinct (1994) | `kinst` (v1.5d) | `kinst.rom` | `kinst.img` | Verified on Pocket |
| Killer Instinct 2 (1996) | `kinst2` (v1.4) | `kinst2.rom` | `kinst2.img` | Untested in v1.2.7 |

## How it fits on the Pocket

```mermaid
flowchart LR
    SD["SD card<br/>.rom + .img"] --> PKIO["pk_io<br/>loader + ATA + pads"]
    PKIO --> BRIDGE["ki_memory_bridge"]
    CPU["R4600 MIPS III<br/>50 MHz + radix-4 FPU"] <--> BRIDGE
    ACCEL["ki_bg_accel<br/>13-mode HW blitter & rasterizer"] <--> BRIDGE
    BRIDGE <--> SDRAM[("SDRAM 64 MB<br/>100 MHz<br/>RAM, ROM, FB, DCS")]
    BRIDGE --> VID["Video scanout<br/>320x240 RGB555"]
    SDRAM --> DCS["ADSP-2105 DCS<br/>lean DSP"] --> I2S["48 kHz I2S"]
    PLL["Single PLL<br/>900 MHz VCO"] -.-> CPU
```

- **Clocking:** Single Cyclone V PLL (900 MHz VCO) generating 50 MHz core/CPU, 100 MHz SDRAM, and pixel clocks with all timing corners closed.
- **Audio DSP:** Cycle-accurate rewritten `adsp2105_lean` (~4,000 ALMs, down from ~7,900 ALMs), verified in lockstep against upstream.
- **Hardware accelerator (`ki_bg_accel`):** Offloads Killer Instinct's heaviest software rendering routines to SDRAM bursts — compressed/uncompressed depth-map backgrounds, panorama sky layers, Gouraud & 64×64 textured floor polygons, vertical & horizontal edge anti-aliasing, Orchid's TV screen, multi-row RLE decompression, solid fills, repeat-row copies, and RGB555 saturated additive glow blits.

See [`docs/POCKET_PORT.md`](docs/POCKET_PORT.md), [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md), and [`docs/STATUS.md`](docs/STATUS.md) for architecture notes, profiling methodology, and full porting history.

## Installing

1. Download `LittleInstinct_Pocket_v1.2.7.zip` from [Releases](https://github.com/DanimanX/LittleInstinct/releases) and extract it to the root of your Analogue Pocket SD card.
2. Copy your game files (`kinst.rom` and `kinst.img`) into `Assets/killerinstinct/common/`.

## Preparing ROMs & HDD image

```bash
# Build the combined ROM image from your MAME kinst.zip
python3 tools/build_rom.py /path/to/kinst.zip kinst.rom

# Extract the raw HDD image from your MAME kinst.chd
chdman extracthd -i /path/to/kinst.chd -o kinst.img
```

## Building from source

```bash
tests/sim/run_bg_stub.sh         # Verilator accelerator & stub testbench
tools/build_pocket.sh            # Quartus Prime 25.1 compile + timing/PLL gate
python3 tools/package_pocket.py  # Generates Release/sd_card/ and versioned ZIP
```

## License & Credits

- Analogue Pocket port and hardware acceleration by **DanimanX**.
- Killer Instinct 2 background accelerator (`KI2_ACCEL` build, [docs/KI2_ACCEL.md](docs/KI2_ACCEL.md)) by **EmDav**.
- Original MiSTer core by **MiSTer-devel** ([Arcade-KillerInstinct_MiSTer](https://github.com/MiSTer-devel/Arcade-KillerInstinct_MiSTer)), vendored under `upstream/`.
- openFPGA APF framework by **Analogue**.
- Licensed under the **GNU General Public License v3.0 (GPL-3.0)**.

Game ROMs and CHD hard disk images are copyrighted and not included.
