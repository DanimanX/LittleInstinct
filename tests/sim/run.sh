#!/bin/sh
# Regression benches for the Pocket loader, boot sequencer and input chord.
#
# Needs Icarus Verilog 11+ on PATH (or set IVERILOG=/path/to/iverilog).
# These benches use behavioural models for the Altera dcfifo and the SDRAM
# device; they verify the RTL handshakes, not silicon timing.
set -eu
here=$(cd "$(dirname "$0")/../.." && pwd)
cd "$here"
IV=${IVERILOG:-iverilog}
VV=${VVP:-vvp}
OUT=build/sim
mkdir -p "$OUT"

run() {
	name=$1; shift
	echo "== $name"
	$IV -g2012 -DKI_FB_OFFCHIP -o "$OUT/$name.vvp" "$@"
	$VV "$OUT/$name.vvp"
}

run tb_input_chord \
	tests/sim/tb_input_chord.sv src/fpga/pocket_rtl/ki_input_chord.sv

run tb_boot_ctrl \
	tests/sim/tb_boot_ctrl.sv src/fpga/pocket_rtl/ki_boot_ctrl.sv

run tb_pk_io_paths \
	tests/sim/dcfifo_model.sv tests/sim/tb_pk_io_paths.sv \
	src/fpga/pocket_rtl/pk_io.sv

run tb_game_select_ki1 -DW_NONE \
	tests/sim/dcfifo_model.sv tests/sim/tb_game_select.sv \
	src/fpga/pocket_rtl/pk_io.sv

run tb_game_select_ki2_swapped -DWRITE_KI2_SWAP \
	tests/sim/dcfifo_model.sv tests/sim/tb_game_select.sv \
	src/fpga/pocket_rtl/pk_io.sv

run tb_game_select_rom_ki2 -DROM_KI2 \
	tests/sim/dcfifo_model.sv tests/sim/tb_game_select.sv \
	src/fpga/pocket_rtl/pk_io.sv

run tb_game_select_rom_ki1 -DROM_KI1 \
	tests/sim/dcfifo_model.sv tests/sim/tb_game_select.sv \
	src/fpga/pocket_rtl/pk_io.sv

run tb_game_select_ki2 -DWRITE_KI2 \
	tests/sim/dcfifo_model.sv tests/sim/tb_game_select.sv \
	src/fpga/pocket_rtl/pk_io.sv

run tb_disk_batch \
	tests/sim/dcfifo_model.sv tests/sim/tb_disk_batch.sv \
	src/fpga/pocket_rtl/pk_io.sv

# Disk data: the halfwords the CPU drains from the ATA data port must be the
# halfwords in the image. Needs tests/sim/vectors (tools/gen_disk_vectors.py).
if [ -f tests/sim/vectors/disk_sectors.hex ]; then
	run tb_disk_data \
		tests/sim/dcfifo_model.sv tests/sim/tb_disk_data.sv \
		src/fpga/pocket_rtl/pk_io.sv \
		upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_board_pkg.sv \
		upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_ata.sv
else
	echo "== tb_disk_data SKIPPED (no tests/sim/vectors; run tools/gen_disk_vectors.py)"
fi

# Data integrity through the real memory path. -P sweeps the SDRAM model's read
# latency; see tests/sim/README.md for what this bench does and does not prove.
run tb_readback \
	tests/sim/dcfifo_model.sv tests/sim/sdram_model.sv tests/sim/tb_readback.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_board_pkg.sv \
	src/fpga/pocket_rtl/pk_io.sv \
	src/fpga/pocket_rtl/ki_memory_bridge_pocket.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_sdram_adapter.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_sdram_x2.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_sdram_burst.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_fast_fill.sv

run tb_loader_e2e \
	tests/sim/dcfifo_model.sv tests/sim/sdram_model.sv tests/sim/tb_loader_e2e.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_board_pkg.sv \
	src/fpga/pocket_rtl/pk_io.sv \
	src/fpga/pocket_rtl/ki_memory_bridge_pocket.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_sdram_adapter.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_sdram_x2.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_sdram_burst.sv \
	upstream/Arcade-KillerInstinct_MiSTer/rtl/ki_fast_fill.sv
