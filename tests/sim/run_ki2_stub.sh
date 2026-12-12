#!/bin/sh
# KI2_ACCEL system bench: bridge + ki2_bg_accel on a KI2 v1.4 RAM capture.
#
#   tests/sim/run_ki2_stub.sh CAPTURE.ram [k0_hex k1_dec]
#
# CAPTURE.ram: 8 MiB main RAM (0x8800_0000..) then 512 KiB VRAM, as dumped by
# the KI2 capture core. Needs Verilator 5 and python3.
set -eu
VERILATOR=${VERILATOR:-verilator}
here=$(cd "$(dirname "$0")/../.." && pwd)
cd "$here"
CAP=$1; K0=${2:-80057d80}; K1=${3:-539}
OUT=build/sim/obj_ki2_stub
mkdir -p "$OUT" build/sim/ki2
python3 tests/sim/ki2_compare.py prep "$CAP" build/sim/ki2
"$VERILATOR" --binary --timing -Wno-fatal --top-module tb_ki2_stub \
    -DKI_FB_OFFCHIP -DKI2_ACCEL -Mdir "$OUT" -o tb_ki2_stub \
    upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_board_pkg.sv \
    src/fpga/pocket_rtl/ki2_access.sv src/fpga/pocket_rtl/ki2_bg_accel.sv \
    src/fpga/pocket_rtl/ki_memory_bridge_pocket.sv \
    tests/sim/tb_ki2_stub.sv >/dev/null
"$OUT/tb_ki2_stub" +k0=$K0 +k1=$(printf '%x' "$K1")
python3 tests/sim/ki2_compare.py check "$CAP" build/sim/ki2 "$K0" "$K1"
