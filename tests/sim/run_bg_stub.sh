#!/bin/sh
# Instruction-cache fill path for the ki_bg_accel stub (v1.2.1 regression).
#
#   tests/sim/run_bg_stub.sh
#
# Needs Verilator 5 (this repo's other benches use Icarus; this one is
# Verilator because it exercises the bridge's SystemVerilog without the whole
# core, and Verilator elaborates ki_memory_bridge_pocket.sv as-is).
#
# What it guards: ki_bg_accel replaces 128 bytes of KI1's background routine at
# 0x0803_0BA0 with a stub the bridge serves instead of SDRAM. The stub arrives
# as an I-cache fill, so the bridge owes it cpu_grant like any other fill.
# v1.2.1 did not raise it: cpu_instrcache still started the fill on fill_grant
# and still wrote the tag valid at ram_done, so the line was marked valid
# without its four qwords and the CPU executed stale RAM - the blue screen in
# the stage's parallax. This bench fails on that build and passes on the fix.
set -eu
VERILATOR=${VERILATOR:-verilator}
here=$(cd "$(dirname "$0")/../.." && pwd)
cd "$here"
OUT=build/sim/obj_bg_stub
mkdir -p "$OUT"
python3 tests/sim/gen_floor_ref.py tests/sim/data/floor_calls.txt "$OUT"
"$VERILATOR" --binary --timing -Wno-fatal --top-module tb_bg_stub \
    -DKI_FB_OFFCHIP -Mdir "$OUT" -o tb_bg_stub \
    upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_board_pkg.sv \
    src/fpga/pocket_rtl/ki_bg_accel.sv \
    src/fpga/pocket_rtl/ki_memory_bridge_pocket.sv \
    tests/sim/tb_bg_stub.sv >/dev/null
"$OUT/tb_bg_stub"
