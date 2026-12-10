#!/usr/bin/env python3
"""V250: the code that stands in for KI1's floor span routines.

0x8801C740 (left to right) and 0x8801C820 (right to left) draw one triangle
of the floor each call (see ki_bg_accel.sv, "V250 triangles"). The bridge
serves the first line of each patched, once it has seen the game's own code
there (ki_memory_bridge_pocket.sv, floor_sig_*): two instructions jump to the
stub with the direction in t5, the other six are the game's. The stub itself
lives at 0x8FFFF000, an address the game never uses, and is served there
always: a line of it cached before a disarm still finds the rest.

The stub queues the triangle on ki_bg_accel and returns at once, leaving
every register the callers read after the call (a0, a2, a1, a3, v1, s3) as
the routine's loop would: the callers draw a triangle's second half with the
first half's a0 and s3. It clobbers at, t5, t6, s4, s5, s6, as the routine
does (it uses at, t5, t6, s4..s7).

    tools/gen_floor_stub.py          # prints the SystemVerilog case items

Needs llvm-mc and llvm-objcopy (MIPS III, little endian).
"""
import subprocess
import sys
import tempfile

STUB_VA = 0x8FFFF000

# The game's words of the two entry lines from the third on (v1.5D, the same
# in both routines): bne at,zero,+2 / sw ra,0(sp) / addiu a3,zero,239 /
# addiu a3,a3,1 / slt at,a1,a3 / beq at,zero,...
ENTRY_TAIL = [0x14200002, 0xAFBF0000, 0x240700EF, 0x24E70001, 0x00A7082A, 0x1020002C]

STUB = r"""
    .set noreorder
    .set noat
    # t5 = direction (0: C740, 1: C820). The routine's own clamp first.
    slti  $at, $a3, 240
    bne   $at, $zero, 1f
    nop
    addiu $a3, $zero, 239
1:  addiu $a3, $a3, 1
    subu  $t6, $a3, $a1          # rows
    blez  $t6, 2f
    nop
    # The ramp to SDRAM: ki_bg_accel reads gp - 64 .. gp + 191.
    cache 0x19, -64($gp)
    cache 0x19, -32($gp)
    cache 0x19, 0($gp)
    cache 0x19, 32($gp)
    cache 0x19, 64($gp)
    cache 0x19, 96($gp)
    cache 0x19, 128($gp)
    cache 0x19, 160($gp)
    # Every framebuffer line out of the data cache (cpu_datacache FB_SWEEP).
    cache 0x1d, 0($zero)
    lui   $s4, 0xb000
    mult  $t0, $t6
    sw    $a0, 0x240($s4)
    sw    $a2, 0x244($s4)
    sw    $t0, 0x248($s4)
    sw    $t1, 0x24c($s4)
    sw    $s1, 0x250($s4)
    sw    $s2, 0x254($s4)
    sw    $s3, 0x258($s4)
    sw    $gp, 0x25c($s4)
    sw    $v1, 0x260($s4)
    sw    $a1, 0x264($s4)
    sw    $t6, 0x268($s4)
    sw    $t5, 0x27c($s4)        # queued
    # The registers as the loop leaves them, n = rows.
    mflo  $s5
    sll   $s6, $t6, 9
    addu  $a0, $a0, $s5          # a0 += t0 * n
    mult  $t1, $t6
    addu  $v1, $v1, $s6
    sll   $s6, $t6, 7
    addu  $v1, $v1, $s6          # v1 += 640 * n
    mflo  $s5
    or    $a1, $a3, $zero        # a1 = a3
    addu  $a2, $a2, $s5          # a2 += t1 * n
    mult  $s1, $t6
    nop
    nop
    mflo  $s5
    addu  $s3, $s3, $s5          # s3 += s1 * n
2:  jr    $ra
    nop
"""


def assemble(src):
    """Assembles to an object, so local branches are resolved, and returns
    .text as little-endian words."""
    with tempfile.TemporaryDirectory() as d:
        with open(f"{d}/s.s", "w") as f:
            f.write(src)
        subprocess.run(["llvm-mc", "-triple=mipsel", "-mcpu=mips3", "-filetype=obj",
                        "-o", f"{d}/s.o", f"{d}/s.s"], check=True)
        subprocess.run(["llvm-objcopy", "-O", "binary", "--only-section=.text",
                        f"{d}/s.o", f"{d}/s.bin"], check=True)
        data = open(f"{d}/s.bin", "rb").read()
    return [int.from_bytes(data[i:i + 4], "little") for i in range(0, len(data), 4)]


def j_to(target):
    return 0x08000000 | ((target >> 2) & 0x03FFFFFF)


def entry_line(direction):
    ori_t5 = 0x340D0000 | direction    # ori t5, zero, direction
    return [j_to(STUB_VA), ori_t5] + ENTRY_TAIL


def qwords(words):
    words = words + [0] * (-len(words) % 8)
    return [(words[i + 1] << 32) | words[i] for i in range(0, len(words), 2)]


def main():
    stub = assemble(STUB)
    lines = (len(stub) + 7) // 8
    print(f"// tools/gen_floor_stub.py: {len(stub)} instructions, {lines} lines at "
          f"{STUB_VA:#010x}")
    print("  function automatic logic [63:0] floor_entry_qword(input logic dir, input logic [1:0] beat);")
    print("    case ({dir, beat})")
    for d in (0, 1):
        for i, q in enumerate(qwords(entry_line(d))):
            print(f"      3'd{d * 4 + i}: floor_entry_qword = 64'h{q >> 32:08x}_{q & 0xffffffff:08x};")
    print("      default: floor_entry_qword = 64'd0;")
    print("    endcase")
    print("  endfunction")
    print("  function automatic logic [63:0] floor_stub_qword(input logic [4:0] idx);")
    print("    case (idx)")
    for i, q in enumerate(qwords(stub)):
        print(f"      5'd{i}: floor_stub_qword = 64'h{q >> 32:08x}_{q & 0xffffffff:08x};")
    print("      default: floor_stub_qword = 64'd0;")
    print("    endcase")
    print("  endfunction")
    if lines > 8:
        sys.exit("stub longer than 8 lines")


if __name__ == "__main__":
    main()
