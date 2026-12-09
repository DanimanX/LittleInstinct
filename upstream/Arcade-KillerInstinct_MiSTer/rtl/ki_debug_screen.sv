// SPDX-License-Identifier: GPL-3.0-only
`default_nettype none

module ki_debug_screen #(
  parameter bit ENABLE_EXTRA_PAGES = 1'b0
) (
  input  wire         clk,
  input  wire         game_ki2,     // Pocket: live game selector, shown as K1/K2 on row 0
  input  wire         frame_start,
  input  wire   [9:0] h_count,
  input  wire   [9:0] v_count,
  input  wire         display_enable,

  input  wire         cpu_reset,
  input  wire         boot_loaded,
  input  wire         pll_locked,
  input  wire         image_present,
  input  wire   [5:0] cpu_errors,
  input  wire  [31:0] cpu_pc,
  input  wire  [31:0] cpu_retired,
  input  wire  [31:0] cpu_irq_count,
  // Sticky first-failure read ownership scoreboard. RT packs mismatch causes,
  // expected/actual class and sequence tags; RA/RE are returned/expected
  // physical addresses. All remain zero when every response owns its request.
  input  wire  [31:0] cpu_response_status,
  input  wire  [31:0] reset_info,
  input  wire  [31:0] reset_first,
  // BR (row 9 under V:0): the memory side of a CPU stall, one word. Built in
  // ki_core_pocket.sv from the bridge's debug_cpu_wait_info and the data
  // cache's FSM state:
  //
  //   [31:27] bridge FSM, per the state_t enum in
  //           ki_memory_bridge_pocket.sv (see row 9's comment for the table)
  //   [26:24] D-cache FSM bits [2:0] - 0 IDLE, 2 FILL, 3 READWAIT, ...
  //   [23:16] times the bridge's starvation guard put the CPU first
  //   [15:0]  worst CPU request age in clk_core cycles since reset
  input  wire  [31:0] bridge_info,
  // BQ (row 5, once BOOT:1): the bridge's own view of its adapter link.
  //   [31:24] sdram_read bursts issued     [23:16] beats in SDRAM_READ_WAIT
  //   [15:8]  sdram_done pulses (any state)
  //   [7] done_owed  [6] a done was seen during THIS read
  //   [5] sdram_ready live  [4:0] read_words_remaining live
  input  wire  [31:0] bridge_counts,
  // AD (row 12): the same link from the adapter's side.
  //   [31:24] cycles with a primary request high
  //   [23:16] primary launches (FSM left IDLE for owner=0)
  //   [15:8]  request_done pulses     [7:0] data beats handed over
  // A healthy 16-word line fill is 1 launch, 8 beats, 1 done.
  input  wire  [31:0] adapter_counts,
  // V184 stack-slot probe. S0 (row 10, columns 12-19) is the value the game's
  // `lw t6,0x30(sp)` at 0x8802EC44 delivered. S1 (row 12, columns 12-19) is
  // the D-cache evidence for that load:
  //   [31:12] physical line of the most recent REFILL of the slot's index
  //   [11] hit  [10] miss  [9] loaded != stored  [8] the store was captured
  //   [7:0]  interrupts + exception entries taken between store and load
  input  wire  [31:0] stack_probe0,
  input  wire  [31:0] stack_probe1,
  // V185, same watched store->load pair: S2 = the value stored, S3 = the
  // slot's physical address, S4 = the word the refill delivered at the slot's
  // qword, and a flag byte:
  //   [7] a refill of the slot's index happened between store and load
  //   [6] ... and it asked for the slot's OWN line
  //   [5] the write-through store was issued to the bridge
  //   [4] ... carrying the stored value (0x0F byte mask)
  //   [3:0] other stores to the same line in between
  input  wire  [31:0] stack_probe2,
  input  wire  [31:0] stack_probe3,
  input  wire  [31:0] stack_probe4,
  input  wire  [11:0] stack_flags,
  // V186: the array watchpoint. `array_addr`/`array_data` are the last store
  // that landed inside the caller's 3-entry pointer array, and the flags gain
  // three bits ([11] armed, [10] a store hit the array, [9] its value differs
  // from the setup value, [8] odd).
  input  wire  [31:0] array_addr,
  input  wire  [31:0] array_data,
  // V187: PC of the intruding store into F_E4B0's frame (row 9 tail);
  // 0 while no intruder was seen.
  input  wire  [31:0] array_pc,
  input  wire  [31:0] cpu_prev_op,
  // Flags for the EE/EX/ET group on the status page:
  //   31:16  eret count, saturating
  //   3      Status.ERL at the eret - 1 means the target came from ErrorEPC
  //   2      EXL   1  BEV   0  IE
  input  wire  [31:0] cpu_eret_flags,
  input  wire  [31:0] cpu_ret_prev,
  input  wire  [31:0] cpu_ret_count,
  input  wire  [31:0] cpu_ret_pc,
  // AU/AF: PCM FIFO health. See ki_dcs_audio.sv and the row 11/14 renderers.
  input  wire  [31:0] pcm_health,
  input  wire  [31:0] pcm_level,
  input  wire  [31:0] ata_info,
  input  wire  [31:0] cpu_t2_reload_count,
  input  wire   [9:0] video_max_v_count,
  input  wire         video_vblank_seen,
  input  wire         cpu_vblank_seen,
  input  wire  [31:0] vblank_count,
  input  wire   [2:0] ata_state,
  input  wire   [7:0] ata_status,
  input  wire   [7:0] ata_error,
  input  wire  [31:0] disk_debug_info,
  // 32-bit BVA field (Pocket port). Carries the CPU's latched COP0 BadVAddr
  // while a departure capture is valid, so row 9 reads BVA instead of RF.
  input  wire  [31:0] badvaddr,

  // ---------------------------------------------------------------------
  // Page 1: the frozen pre-event execution trace.
  //
  // Selected by the OSD, and deliberately a SEPARATE page rather than more
  // rows. There are only fifteen 20-column rows on a 320x240 screen and the
  // status page already fills them; the trace needs eight of its own before
  // any of the COP0 or store fields, so the two cannot coexist.
  //
  // trace_bus is passed whole and sliced by row rather than unpacked into
  // sixteen named ports. That is one 8:1 mux over 64 bits instead of sixteen
  // hex renderers, and it makes the row order structural: row 1 is always the
  // oldest decode and row 8 always the landing.
  //
  // trace_valid is the clk_core side saying it has latched a frozen capture.
  // Zero means the trace never froze, which is itself the answer if a restart
  // ever happens WITHOUT a RAM -> boot ROM transition.
  // 0 status, 1 trace, 2 performance census.
  input  wire   [1:0] page,
  // Per-game-frame stall census from ki_cpu_core, page flip to page flip;
  // fourteen 16-bit fields. See debug_perf_bus there for the field order.
  input  wire [223:0] perf,
  // The slowest game frame since the last clear, same fourteen fields.
  // Gameplay slowdowns are occasional, so the live row usually shows a good
  // frame.
  input  wire [223:0] perf_worst,
  // V241 (Pocket): KI1 background accelerator census for the LIVE game
  // frame, {WB, BN, BM, BB} 16 bits each. Shown on Perf rows 10-11 in place
  // of the slowest frame's UW/UF/MD/LM. Leave at 0 where there is no
  // accelerator.
  input  wire  [63:0] bg_perf,
  input  wire [335:0] perf_prof,
  // Which coarse bucket F0..F7 cover. Latched with perf_prof in the CPU, so
  // the header digit always describes the frame the numbers came from.
  input  wire   [2:0] prof_fine_base,
  input  wire [895:0] trace_bus,
  input  wire         trace_valid,

  // Physical SDRAM self-test result. Kept in its own snapshot vector because
  // the main one has hardcoded bit indices elsewhere in this file.
  input  wire         bist_done,
  input  wire         bist_pass,
  input  wire  [15:0] bist_error_count,
  input  wire  [15:0] bist_first_bad_expected,
  input  wire  [15:0] bist_first_bad_actual,

  // Boot/loader status, shown on row 1 in place of the video counters: on a
  // core that is not booting, "is SDRAM out of reset and where is the loader"
  // is the first question, and the video counters say nothing about it.
  input  wire   [2:0]  boot_state,
  input  wire          sdram_ready,

  output logic  [7:0] red,
  output logic  [7:0] green,
  output logic  [7:0] blue
);
  localparam int SNAPSHOT_BITS = $bits({
        cpu_reset,
        boot_loaded,
        pll_locked,
        image_present,
        cpu_errors,
        cpu_pc,
        cpu_retired,
        cpu_irq_count,
        cpu_response_status,
        reset_info,
        reset_first,
        bridge_info,
        bridge_counts,
        adapter_counts,
        stack_probe0,
        stack_probe1,
        stack_probe2,
        stack_probe3,
        stack_probe4,
        stack_flags,
        array_addr,
        array_data,
        array_pc,
        cpu_prev_op,
        cpu_ret_prev,
        cpu_eret_flags,
        cpu_ret_count,
        cpu_ret_pc,
        pcm_health,
        pcm_level,
        ata_info,
        cpu_t2_reload_count,
        video_max_v_count,
        video_vblank_seen,
        cpu_vblank_seen,
        vblank_count,
        ata_state,
        ata_status,
        ata_error,
        disk_debug_info,
        badvaddr,
        boot_state,
        sdram_ready
  });
  logic [SNAPSHOT_BITS-1:0] diagnostic_snapshot = '0;
  logic [54:0] bist_snapshot = 55'd0;
  logic [5:0] errors_snapshot = 6'd0;

  always_ff @(posedge clk) begin
    if (frame_start)
      diagnostic_snapshot <= {
        cpu_reset,
        boot_loaded,
        pll_locked,
        image_present,
        cpu_errors,
        cpu_pc,
        cpu_retired,
        cpu_irq_count,
        cpu_response_status,
        reset_info,
        reset_first,
        bridge_info,
        bridge_counts,
        adapter_counts,
        stack_probe0,
        stack_probe1,
        stack_probe2,
        stack_probe3,
        stack_probe4,
        stack_flags,
        array_addr,
        array_data,
        array_pc,
        cpu_prev_op,
        cpu_ret_prev,
        cpu_eret_flags,
        cpu_ret_count,
        cpu_ret_pc,
        pcm_health,
        pcm_level,
        ata_info,
        cpu_t2_reload_count,
        video_max_v_count,
        video_vblank_seen,
        cpu_vblank_seen,
        vblank_count,
        ata_state,
        ata_status,
        ata_error,
        disk_debug_info,
        badvaddr,
        boot_state,
        sdram_ready
      };
      errors_snapshot <= cpu_errors;
      bist_snapshot <= {
        5'd0, bist_done, bist_pass, bist_error_count,
        bist_first_bad_expected,
        bist_first_bad_actual
      };
  end

  function automatic [7:0] hex_ascii(input logic [3:0] value);
    hex_ascii = (value < 10) ? (8'h30 + {4'd0, value})
                             : (8'h41 + {4'd0, value} - 8'd10);
  endfunction

  function automatic [7:0] hex32_ascii(
    input logic [31:0] value,
    input logic  [3:0] digit
  );
    logic [31:0] shifted;
    begin
      shifted = value >> ((7 - digit) * 4);
      hex32_ascii = hex_ascii(shifted[3:0]);
    end
  endfunction

  // "XX:hhhh" at a fixed column, so the perf page reads as two columns of
  // labelled counters rather than a wall of hex.
  function automatic [7:0] perf_field(
    input logic  [4:0] column,
    input logic  [4:0] base,
    input logic  [7:0] c0,
    input logic  [7:0] c1,
    input logic [15:0] value
  );
    logic [15:0] shifted;
    begin
      perf_field = " ";
      if (column == base) begin
        perf_field = c0;
      end else if (column == base + 5'd1) begin
        perf_field = c1;
      end else if (column == base + 5'd2) begin
        perf_field = ":";
      end else if (column >= base + 5'd3 && column <= base + 5'd6) begin
        shifted = value >> ((base + 5'd6 - column) * 4);
        perf_field = hex_ascii(shifted[3:0]);
      end
    end
  endfunction

  // WHERE the frame's instructions retired - the profile page.
  //
  // Every other counter in this core says how much time went somewhere. This
  // one says which CODE ran. Nothing on the other pages could show that,
  // because spinning RETIRES instructions and so reads as healthy work.
  //
  // TWO maps of the same frame. B0..B7/OT are eight 32 KB buckets over
  // 0x88000000 plus one for everything else; F0..F7 are eight 4 KB buckets
  // inside the hottest coarse bucket, because 32 KB is too wide to name a
  // loop.
  //
  // This is the SAME frame as the Perf page's second block - the slowest game
  // frame since the last Clear - so SUM(B)/CY is a real check. It is the
  // slowest frame of ANY scene since Clear, so Clear during the scene you
  // want.
  //
  // Rows 12 and 13 split that frame's LM by where the misses went: FM and
  // DF, misses to the framebuffer pages and the cached stall of accesses to
  // them; SM and DS, the same for the rest of the low 512 KiB, the board's
  // SRAM region. FM + SM = LM; DC - DF - DS is main RAM's stall, and any
  // CACHE command's.
  function automatic [7:0] prof_char(
    input logic  [3:0] row,
    input logic  [4:0] column,
    input logic [335:0] p,
    input logic   [2:0] fb
  );
    logic [15:0] f [0:20];
    integer i;
    begin
      for (i = 0; i < 21; i = i + 1)
        f[i] = p[i*16 +: 16];
      prof_char = " ";
      case (row)
        0: case (column)
          0: prof_char="K"; 1: prof_char="I"; 3: prof_char="P";
          4: prof_char="R"; 5: prof_char="O"; 6: prof_char="F";
          default: prof_char=" ";
        endcase
        1: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "B", "0", f[0])
                                       : perf_field(column, 5'd8, "B", "1", f[1]);
        2: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "B", "2", f[2])
                                       : perf_field(column, 5'd8, "B", "3", f[3]);
        3: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "B", "4", f[4])
                                       : perf_field(column, 5'd8, "B", "5", f[5]);
        4: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "B", "6", f[6])
                                       : perf_field(column, 5'd8, "B", "7", f[7]);
        5: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "O", "T", f[8])
                                       : " ";
        // The fine map, 4 KB a bucket, of whichever coarse bucket was hottest
        // in the frame these counts came from.
        6: case (column)
          0: prof_char="B"; 1: prof_char=hex_ascii({1'b0, fb});
          3: prof_char="4"; 4: prof_char="K";
          default: prof_char=" ";
        endcase
        7: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "F", "0", f[9])
                                       : perf_field(column, 5'd8, "F", "1", f[10]);
        8: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "F", "2", f[11])
                                       : perf_field(column, 5'd8, "F", "3", f[12]);
        9: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "F", "4", f[13])
                                       : perf_field(column, 5'd8, "F", "5", f[14]);
        10: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "F", "6", f[15])
                                        : perf_field(column, 5'd8, "F", "7", f[16]);
        // The low-memory split, after a blank row.
        12: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "F", "M", f[17])
                                        : perf_field(column, 5'd8, "D", "F", f[18]);
        13: prof_char = (column < 5'd8) ? perf_field(column, 5'd0, "S", "M", f[19])
                                        : perf_field(column, 5'd8, "D", "S", f[20]);
        default: prof_char = " ";
      endcase
    end
  endfunction

  // Where the CPU's cycles went in the game frame just finished, from one page
  // flip to the next. Effective speed is clock x IPC, and this is the IPC
  // half. CY is the frame length, so every other field is read against it -
  // one vblank at 100 MHz is about 19DE hex units of 256 cycles, a game frame
  // at 30 fps twice that, and CY FFFF is a window that closed with no flip.
  function automatic [7:0] perf_char(
    input logic  [3:0] row,
    input logic  [4:0] column,
    input logic [223:0] p,
    input logic [223:0] w,
    input logic  [63:0] b
  );
    logic [15:0] f [0:13];
    logic  [3:0] r;
    integer i;
    begin
      // Rows 8-13 repeat the same six rows for the slowest frame, so one
      // renderer serves both blocks and they cannot drift apart.
      r = (row >= 4'd8) ? (row - 4'd7) : row;
      for (i = 0; i < 14; i = i + 1)
        f[i] = (row >= 4'd8) ? w[i*16 +: 16] : p[i*16 +: 16];
      perf_char = " ";
      case (r)
        0: case (column)
          0: perf_char="K"; 1: perf_char="I"; 3: perf_char="P";
          4: perf_char="E"; 5: perf_char="R"; 6: perf_char="F";
          default: perf_char=" ";
        endcase
        // Frame length and instructions retired: CY/RT is IPC in 256-cycle
        // units, and the single number that says whether the clock is even
        // the limit.
        1: perf_char = (column < 5'd8) ? perf_field(column, 5'd0, "C", "Y", f[0])
                                       : perf_field(column, 5'd8, "R", "T", f[1]);
        // THE LOST-CYCLE CENSUS: every cycle retires (RT) or is lost to one
        // cause, so CY - RT = S4 + MD + S3 + S1 + LB, give or take
        // rounding. S4 is stage 4 waiting on memory; DC is its cached part.
        2: perf_char = (column < 5'd8) ? perf_field(column, 5'd0, "S", "4", f[4])
                                       : perf_field(column, 5'd8, "D", "C", f[7]);
        // UW is a store the full write FIFO will not take yet. UF is an
        // uncached load from the framebuffer pages. UO (row 6) is the rest:
        // S4 = DC + UW + UF + UO.
        3: perf_char = (column < 5'd8)
                       ? perf_field(column, 5'd0, "U", "W", f[3])
                       : perf_field(column, 5'd8, "U", "F", f[5]);
        // Stage 3 frozen on a multiply or divide (MD).
        //
        // LM: of MC's misses, the ones that landed BELOW 0x0008_0000 - the
        // 512 KiB the board builds from 20ns SRAM, which this core serves
        // from SDRAM like everything else. MC - LM is the DRAM region's
        // share. A count, not cycles, like MC.
        //
        // S3 has no field here; row 14 shows it for both frames. It is still
        // a term of the CY - RT identity.
        4: perf_char = (column < 5'd8) ? perf_field(column, 5'd0, "M", "D", f[8])
                                       : perf_field(column, 5'd8, "L", "M", f[12]);
        // S1: stage 1 waiting for an instruction (an instruction cache miss).
        // LB: a load's stage-3 hold, and the empty slot it leaves.
        5: perf_char = (column < 5'd8) ? perf_field(column, 5'd0, "S", "1", f[10])
                                       : perf_field(column, 5'd8, "L", "B", f[11]);
        // UO: every other uncached load - I/O (the disk's data port), boot
        // ROM, RAM through KSEG1.
        //
        // MC: a COUNT of D-cache misses, not a cycle count. MC and LM are the
        // two fields on the page NOT scaled by 256 - they carry the count
        // itself, because scaling by 256 would round a light frame to zero;
        // DI, on row 7, is cycles and IS scaled. Every other field here is
        // units of 256 cycles.
        //
        // DC / MC is CYCLES A MISS, which nothing else on any page could give:
        // the two self-checks below are about where cycles GO, and cannot say
        // whether a frame is bound by the number of misses or by the cost of
        // each.
        6: perf_char = (column < 5'd8) ? perf_field(column, 5'd0, "U", "O", f[6])
                                       : perf_field(column, 5'd8, "M", "C", f[2]);
        default: perf_char = " ";
      endcase
      // Row 7 labels the second block; row 0 keeps the page title.
      // Columns 0-7 of row 7 are the only free field on a page whose every
      // other row is full (rows 1-6 and 8-13 carry two fields each, row 14
      // carries S3, and there is no third column because H_VISIBLE 320 shows
      // only columns 0-19). The field goes at the LEFT so it lines up with the
      // live block's own first column directly above it, and the header sits
      // to its right rather than the field sitting under the word SLOWEST and
      // being read as part of it.
      //
      // DI - the LIVE frame's recoverable load bubbles, in units of 256 cycles
      // like LB beside it, so DI/LB is the share of the load bubble that an
      // interlock paying only on a real dependency would give back. The real
      // R4600 does exactly that: 1.03 cycles for an independent cached load,
      // 2.01 in a dependent chain, measured on the board; LOAD_INTERLOCK
      // (cpu.vhd) gives this core the same behavior. DI counts only a bubble
      // taken that need not have been, and should read about zero. It is the
      // LIVE frame on purpose: the slowest frame can be an outlier (a video,
      // a pause), and the question is what a TYPICAL fight frame would gain.
      // DI <= LB always.
      if (row == 4'd7) begin
        if (column < 5'd8) begin
          perf_char = perf_field(column, 5'd0, "D", "I", f[13]);
        end else begin
          case (column)
            8: perf_char="S"; 9: perf_char="L"; 10: perf_char="O";
            11: perf_char="W"; 12: perf_char="E"; 13: perf_char="S";
            14: perf_char="T";
            default: perf_char=" ";
          endcase
        end
      end
      // Row 14 - v_count 224-239, the LAST row inside V_VISIBLE 240. There is
      // no row 15 and no third column (H_VISIBLE 320 shows columns 0-19), so
      // this is the only slot left on the page.
      //
      // S3 is stage 3 frozen on something other than a multiply or divide:
      // the FPU, a TLB probe. It is a term of the CY - RT = S4 + MD + S3 + S1
      // + LB identity.
      //
      // It is FRAME-DEPENDENT: do not conclude anything here from a single
      // frame.
      //
      // It shows BOTH frames rather than following the block layout, because
      // the comparison against the live frame is the point. 3L is live, 3W
      // the slowest frame.
      // It is the one row reading p and w at once, hence the direct indexing
      // instead of f[].
      // V233/V236: 3L and 3W both read ~0000 on the Pocket, so row 14 carries
      // ID (the live frame's idle cycles, see ki_cpu_core's field 9) beside
      // FP (game frames per 5.37 s window).
      // V241: rows 10-11 (the slowest frame's UW UF / MD LM, little used
      // since the accelerator) carry the LIVE frame's accelerator census:
      // BB busy and BM waiting on SDRAM (x256 cycles, read against CY on
      // row 1), BN starts and WB CPU line write-backs (counts).
      if (row == 4'd10)
        perf_char = (column < 5'd8) ? perf_field(column, 5'd0, "B", "B", b[15:0])
                                    : perf_field(column, 5'd8, "B", "M", b[31:16]);
      if (row == 4'd11)
        perf_char = (column < 5'd8) ? perf_field(column, 5'd0, "B", "N", b[47:32])
                                    : perf_field(column, 5'd8, "W", "B", b[63:48]);
      if (row == 4'd14) begin
        perf_char = (column < 5'd8)
                  ? perf_field(column, 5'd0, "I", "D", p[9*16 +: 16])
                  : perf_field(column, 5'd8, "F", "P", w[9*16 +: 16]);
      end
    end
  endfunction

  // Registered copy of the game selector for the title row (V238+).
  logic game_ki2_r = 1'b0;
  always_ff @(posedge clk) game_ki2_r <= game_ki2;

  function automatic [7:0] screen_char(
    input logic [3:0] row,
    input logic [4:0] column,
    input logic [SNAPSHOT_BITS-1:0] data,
    input logic [54:0] bist
  );
    logic        d_bist_done;
    logic        d_bist_pass;
    logic [15:0] d_bist_error_count;
    logic [15:0] d_bist_first_bad_expected;
    logic [15:0] d_bist_first_bad_actual;
    logic  [4:0] d_bist_unused;
    logic        d_cpu_reset;
    logic        d_boot_loaded;
    logic        d_pll_locked;
    logic        d_image_present;
    logic  [5:0] d_cpu_errors;
    logic [31:0] d_cpu_pc;
    logic [31:0] d_cpu_retired;
    logic [31:0] d_cpu_irq_count;
    logic [31:0] d_cpu_response_status;
    logic [31:0] d_reset_info;
    logic [31:0] d_reset_first;
    logic [31:0] d_bridge_info;
    logic [31:0] d_bridge_counts;
    logic [31:0] d_adapter_counts;
    logic [31:0] d_stack_probe0;
    logic [31:0] d_stack_probe1;
    logic [31:0] d_stack_probe2;
    logic [31:0] d_stack_probe3;
    logic [31:0] d_stack_probe4;
    logic [11:0] d_stack_flags;
    logic [31:0] d_array_addr;
    logic [31:0] d_array_data;
    logic [31:0] d_array_pc;
    logic [31:0] d_cpu_prev_op;
    logic [31:0] d_cpu_ret_prev;
    logic [31:0] d_cpu_eret_flags;
    logic [31:0] d_cpu_ret_count;
    logic [31:0] d_cpu_ret_pc;
    logic [31:0] d_pcm_health;
    logic [31:0] d_pcm_level;
    logic [31:0] d_ata_info;
    logic [31:0] d_cpu_t2_reload_count;
    logic  [9:0] d_video_max_v_count;
    logic        d_video_vblank_seen;
    logic        d_cpu_vblank_seen;
    logic [31:0] d_vblank_count;
    logic  [2:0] d_ata_state;
    logic  [7:0] d_ata_status;
    logic  [7:0] d_ata_error;
    logic [31:0] d_disk_debug;
    logic [31:0] d_badvaddr;
    logic  [2:0] d_boot_state;
    logic        d_sdram_ready;
    begin
      {
        d_cpu_reset,
        d_boot_loaded,
        d_pll_locked,
        d_image_present,
        d_cpu_errors,
        d_cpu_pc,
        d_cpu_retired,
        d_cpu_irq_count,
        d_cpu_response_status,
        d_reset_info,
        d_reset_first,
        d_bridge_info,
        d_bridge_counts,
        d_adapter_counts,
        d_stack_probe0,
        d_stack_probe1,
        d_stack_probe2,
        d_stack_probe3,
        d_stack_probe4,
        d_stack_flags,
        d_array_addr,
        d_array_data,
        d_array_pc,
        d_cpu_prev_op,
        d_cpu_ret_prev,
        d_cpu_eret_flags,
        d_cpu_ret_count,
        d_cpu_ret_pc,
        d_pcm_health,
        d_pcm_level,
        d_ata_info,
        d_cpu_t2_reload_count,
        d_video_max_v_count,
        d_video_vblank_seen,
        d_cpu_vblank_seen,
        d_vblank_count,
        d_ata_state,
        d_ata_status,
        d_ata_error,
        d_disk_debug,
        d_badvaddr,
        d_boot_state,
        d_sdram_ready
      } = data;
      {
        d_bist_unused, d_bist_done, d_bist_pass, d_bist_error_count,
        d_bist_first_bad_expected,
        d_bist_first_bad_actual
      } = bist;
      screen_char = " ";
      case (row)
        0: case (column)
          0: screen_char="K"; 1: screen_char="I"; 3: screen_char="D";
          4: screen_char="E"; 5: screen_char="B"; 6: screen_char="U";
          7: screen_char="G"; 9: screen_char="V";
          10: screen_char="2"; 11: screen_char="3"; 12: screen_char="9";
          14: screen_char="K"; 15: screen_char=game_ki2_r ? "2" : "1";
          default: screen_char=" ";
        endcase
        1: case (column)
          0: screen_char="R"; 1: screen_char="S"; 2: screen_char="T";
          3: screen_char=":"; 4: screen_char=8'h30+d_cpu_reset;
          6: screen_char="B"; 7: screen_char="O"; 8: screen_char="O";
          9: screen_char="T"; 10: screen_char=":";
          11: screen_char=8'h30+d_boot_loaded;
          13: screen_char="S"; 14: screen_char="D"; 15: screen_char=":";
          16: screen_char=8'h30+d_sdram_ready;
          18: screen_char="L"; 19: screen_char=hex_ascii({1'b0, d_boot_state});
          default: screen_char=" ";
        endcase
        2: case (column)
          0: screen_char="P"; 1: screen_char="L"; 2: screen_char="L";
          3: screen_char=":"; 4: screen_char=8'h30+d_pll_locked;
          6: screen_char="H"; 7: screen_char="D"; 8: screen_char="D";
          9: screen_char=":"; 10: screen_char=8'h30+d_image_present;
          12: screen_char="V"; 13: screen_char="B"; 14: screen_char=":";
          default: begin
            if (column >= 15 && column <= 19)
              screen_char=hex32_ascii(d_vblank_count, column-12);
          end
        endcase
        3: case (column)
          0: screen_char="E"; 1: screen_char="R"; 2: screen_char="R";
          3: screen_char=":"; 4: screen_char=hex_ascii({2'b00,d_cpu_errors[5:4]});
          5: screen_char=hex_ascii(d_cpu_errors[3:0]);
          7: screen_char="I"; 8: screen_char=":";
          default: begin
            if (column >= 9 && column <= 16)
              screen_char=hex32_ascii(d_cpu_irq_count, column-9);
            else if (column == 17)
              screen_char="V";
            else if (column == 18)
              screen_char=":";
            else if (column == 19)
              screen_char=8'h30+d_cpu_vblank_seen;
          end
        endcase
        4: begin
          if (column == 0) screen_char="P";
          else if (column == 1) screen_char="C";
          else if (column == 2) screen_char=":";
          else if (column >= 3 && column <= 10)
            screen_char=hex32_ascii(d_cpu_pc, column-3);
          // TR counts decodes of 9FC00728, the top of a pass. Frozen while
          // PC sits in the pass body means the loop is not being re-entered.
          else if (column == 12) screen_char="T";
          else if (column == 13) screen_char="R";
          else if (column == 14) screen_char=":";
          else if (column >= 15 && column <= 19)
            screen_char=hex32_ascii(d_cpu_t2_reload_count, column-12);
        end
        5: begin
          // RX: bytes handed to the ROM loader (pk_io's wr_addr). 0x480000 is
          // a complete image; anything less when BOOT is still 0 is the size
          // the loader actually received. Once BOOT:1 the loader is done with
          // the row, so from v181 it becomes BQ: the bridge's half of the
          // adapter link - the field that explains a bridge parked in
          // SDRAM_READ_WAIT. DK, the disk word, is unchanged either way.
          //
          // Reading BQ beside AD (row 12): compare BQ[31:24] against AD[31:24]
          // for the request crossing, BQ[23:16] against AD[7:0] for the beats,
          // and BQ[15:8] against AD[15:8] for the completion. The first pair
          // that disagrees is the link that lost the traffic. BQ[7] set with
          // BQ[6] clear is the specific disease where every done is being
          // swallowed as an already-owed one.
          if (column == 0) screen_char = d_boot_loaded ? "B" : "R";
          else if (column == 1) screen_char = d_boot_loaded ? "Q" : "X";
          else if (column == 2) screen_char=":";
          else if (column >= 3 && column <= 10)
            screen_char = hex32_ascii(d_boot_loaded ? d_bridge_counts
                                                    : d_cpu_ret_pc, column-3);
          else if (column == 11) screen_char="D";
          else if (column == 12) screen_char="K";
          else if (column == 13) screen_char=":";
          else if (column >= 14 && column <= 19)
            screen_char=hex32_ascii(d_disk_debug, column-14);
        end
        // EP/AC are the BIST stall decode and only mean anything when the
        // self test FAILED. While it passes, this row carries the retired
        // instruction count instead.
        //
        // Columns 16-19 carry the SDRAM verdict in BOTH branches: a failed
        // self test makes every other field on this screen noise, and it must
        // never be possible to read the screen and not notice.
        6: begin
          if (column == 16) screen_char="S";
          else if (column == 17) screen_char="D";
          else if (column == 18) screen_char=":";
          else if (column == 19)
            screen_char = !d_bist_done ? "R" : (d_bist_pass ? "P" : "F");
          else if (!d_bist_pass) begin
            if (column == 0) screen_char="E";
            else if (column == 1) screen_char="P";
            else if (column == 2) screen_char=":";
            else if (column >= 3 && column <= 6)
              screen_char=hex32_ascii({16'd0, d_bist_first_bad_expected},
                                      column+1);
            else if (column == 8) screen_char="A";
            else if (column == 9) screen_char="C";
            else if (column == 10) screen_char=":";
            else if (column >= 11 && column <= 14)
              screen_char=hex32_ascii({16'd0, d_bist_first_bad_actual},
                                      column-7);
          end else if (d_boot_loaded) begin
            // V185: once the ROM is in, the BIST row is long finished and the
            // retired count is on row 10. S2 and S4 of the watched store->load
            // pair go here: S2:aaaaaaaabbbbbbbb - the value STORED (S2) and the
            // word the refill delivered at the slot's qword (S4). If they agree
            // and S0 (row 10) does not, the load itself is at fault; if S2 and
            // S4 disagree, the write-through store did not reach SDRAM before
            // the refill read it back.
            if (column == 0) screen_char="S";
            else if (column == 1) screen_char="2";
            else if (column == 2) screen_char=":";
            else if (column >= 3 && column <= 10)
              screen_char=hex32_ascii(d_stack_probe2, column-3);
            // V187: the DATA the `lw a0,44(a0)` in F_E4B0's jal delay slot
            // (8802E528 / 8802E5D4) returned. Equal to S2 = F_EC24 received
            // what was loaded; different = the a0 got lost on the way in.
            else if (column >= 12 && column <= 19)
              screen_char=hex32_ascii(d_array_data, column-12);
          end else begin
            if (column == 0) screen_char="N";
            else if (column == 1) screen_char=":";
            else if (column >= 2 && column <= 9)
              screen_char=hex32_ascii(d_cpu_retired, column-2);
            else if (column == 11) screen_char="E";
            else if (column == 12) screen_char="C";
            else if (column == 13) screen_char=":";
            // error_count is {burst_errors, single_errors}, and the burst half
            // is the one that goes non-zero first when the path is marginal: a
            // marginal phase fails the burst read first, and showing only the
            // single byte would display that as a clean PASS. Burst reads are
            // the scanout-shaped access the low-RAM sweep exists to ask about.
            // Only two columns are free - 16-19 are taken by SD:P earlier in
            // this chain and 19 is the last visible column - so encode
            // PRESENCE of each half, which fits and keeps both:
            //
            //   00 clean   10 burst only   01 single only   11 both
            //
            // first_bad_address still names the region and the exact word.
            else if (column == 14)
              screen_char = (|d_bist_error_count[15:8]) ? "1" : "0";
            else if (column == 15)
              screen_char = (|d_bist_error_count[7:0]) ? "1" : "0";
          end
        end
        7: begin
          // SB: the DCS sound board's host status latch (adsp2105
          // latch_control). This row carried the eret flags on MiSTer, where
          // the CPU exported them; the Pocket build does not, and this is the
          // first thing to read when the game hangs after its memory test,
          // because the game polls bit 11 as the sound board's ready line and
          // will wait for it forever.
          //
          //   bit 11  sound board ready (the line the game polls)
          //   bits 10:0 the rest of the latch-control word
          if (column == 0) screen_char="S";
          else if (column == 1) screen_char="B";
          else if (column == 2) screen_char=":";
          else if (column >= 3 && column <= 10)
            screen_char=hex32_ascii(d_cpu_eret_flags, column-3);
          else if (column == 13) screen_char="R";
          else if (column == 14) screen_char="D";
          else if (column == 15) screen_char="Y";
          else if (column == 16) screen_char=":";
          else if (column == 17)
            screen_char=8'h30+{7'd0, d_cpu_eret_flags[11]};
        end
        // EX: with a departure captured (V:1) this is the COP0 Cause latched
        // with DP/DO; with none (V:0) it is the LIVE interrupt decision set.
        // V tells the two apart, and they do not share a format:
        //
        //   V:1  EX:000000xx  ExcCode of the departure, bits 6:2
        //                     (4 AdEL, 5 AdES, 8 Sys, A RI, 0 Int)
        //   V:0  EX:IEMM00PP  digit 0 = {irq_ata, irq_vblank, SR.IE, SR.EXL}
        //                     digit 1 = SR.IM[3:0] (bit 3 ATA, bit 2 vblank)
        //                     digits 4-5 = Cause.IP[7:0] (bit 3 ATA, bit 2 vblank)
        //
        // Read V:0 as a decision, in this order:
        //   IP set and IE=0        the CPU is not allowed to take it yet
        //   IP set, IE=1, IM bit 0 the source is masked by SR.IM
        //   IP set, IE=1, IM bit 1 that source is enabled and NOT being taken,
        //                          which is a fault in the interrupt path, not
        //                          in the game
        //
        // Before v1.0.26 only the IP half was on screen, which made "masked"
        // and "stuck" indistinguishable - the two readings that matter.
        8: begin
          if (column == 0) screen_char="E";
          else if (column == 1) screen_char="X";
          else if (column == 2) screen_char=":";
          else if (column >= 3 && column <= 10)
            screen_char=hex32_ascii(d_reset_info, column-3);
          // V187: the ADDRESS of that delay-slot load, sp'+44+4*index. The
          // healthy values are 08087238 / 0808723C; anything else means the
          // index (or sp) was wrong.
          else if (column >= 12 && column <= 19)
            screen_char=hex32_ascii(d_array_addr, column-12);
        end
        // DP: the last address executed in RAM before control left it.
        // DO: the opcode at THAT address (same decode, see cpu_pocket.vhd).
        //
        // DO names that instruction: a jr/jalr/j is the game leaving on
        // purpose; a load/store with a bad address, or a word that is not a
        // legal MIPS III instruction, is a fault - and EX (row 8) says which.
        //
        // BR replaces the old RF row under V:0, as of V180. RF showed the
        // first reset the operator did NOT cause (cause mask, PLL unlock
        // count, late resets, ROM downloads); it is no longer on the page,
        // because the question this row now has to answer is the one that
        // stopped the first v1.1.0 board: WHICH SIDE of the CPU-to-SDRAM
        // handshake is stuck. RF said a reset had happened; it could not say
        // where the machine was when it stopped.
        //
        // BR:SSDCAAAA - eight hex digits, most significant first:
        //
        //   digit 7 (bits 31:28)  bridge FSM, states 0-15
        //   digit 6 (bits 27:24)  {bridge state[4], D-cache state[2:0]}: bit 3
        //                         of the digit is bridge state bit 4, so a
        //                         digit 6 of 0-7 means the bridge is below 16
        //                         and 8-F means it is at 16 or above (the
        //                         download, ROM-line, ROM-access, DCS and video
        //                         states). The low three bits are the cache.
        //   digits 5-4 (23:16)    how many times the bridge's starvation guard
        //                         put the CPU ahead of video/DCS
        //   digits 3-0 (15:0)     the WORST age a CPU request reached since
        //                         reset, in clk_core cycles (50 MHz). This is a
        //                         maximum, not the live age, so the number
        //                         survives the thing it describes.
        //
        // The D-cache state is its own FSM (cpu_datacache.vhd's tState'pos):
        //   0 IDLE        1 CLEARCACHE   2 FILL        3 READWAIT
        //   4 WAITSLOW    5 WRITEBACK1ADDR 6 WRITEBACK1READ 7 WRITEBACK1WRITE
        // Only 0, 2 and 3 matter here. Bits [4:3] of it are dropped: the row
        // has no fourth free nibble.
        //
        // The bridge state is state_t in ki_memory_bridge_pocket.sv, 26 states:
        //
        //    0 IDLE                   13 FB_READ_WAIT
        //    1 BOOT_CACHE_READ_WAIT   14 FB_WRITE
        //    2 BOOT_CACHE_READ_RETURN 15 FB_LINE_WRITE
        //    3 SDRAM_READ_ISSUE       16 DOWNLOAD_SDRAM_WRITE_ISSUE
        //    4 SDRAM_READ_WAIT        17 DOWNLOAD_SDRAM_WRITE_WAIT
        //    5 SDRAM_WRITE_ISSUE      18 ROM_LINE_FILL_ISSUE
        //    6 SDRAM_WRITE_WAIT       19 ROM_LINE_FILL_WAIT
        //    7 SDRAM_WRITE_RMW_WAIT   20 ROM_LINE_RETURN
        //    8 SDRAM_WRITE_RMW_ISSUE  21 BOOT_ROM_ACCESS_WAIT
        //    9 SDRAM_WB_FLUSH_ISSUE   22 DCS_ROM_READ_ISSUE
        //   10 SDRAM_WB_FLUSH_WAIT    23 DCS_ROM_READ_WAIT
        //   11 IO_WAIT                24 VID_ISSUE
        //   12 FB_READ_ISSUE          25 VID_WAIT
        //
        // Reading a hang, cache first:
        //   cache 2 (FILL), bridge 4  the fill is out and the bridge is waiting
        //                             for SDRAM beats: the memory path, not the
        //                             handshake. Check AS (row 10) and SD (row 1).
        //   cache 2 (FILL), bridge 0  the cache is in FILL and the bridge is
        //                             idle: the request never reached it, or its
        //                             answer never came back. The age digits say
        //                             how long; the guard count says whether
        //                             arbitration was ever the reason.
        //   cache 0 (IDLE), bridge 0  the CPU is stalled somewhere that is not
        //                             the data cache - read RS/BOOT/SD instead.
        //   cache 2 (FILL), bridge 22/23 or 24/25 with a large age
        //                             video or the sound board held the port: the
        //                             exact case the starvation guard exists for.
        //                             If the guard count is 0, the guard never
        //                             ran and the build predates V180.
        //
        // A clean boot reads BR:?0 00 00xx: the bridge idles or works the boot
        // ROM, the guard may never have fired, and the worst age is the latency
        // of one SDRAM line fill in cycles.
        9: begin
          // BVA: COP0 BadVAddr latched by the SAME CPU statement that latches
          // EX and DP/DO, so with V:1 (row 14) the four rows read as one
          // event: DP/DO = the instruction, EX = its ExcCode, BVA = the
          // address it faulted on. Bit 31 is the kseg validity of that
          // address (1 = a real 0x8xxxxxxx-style kernel address), so
          // BVA:00000000 under EX:...0C04 (AdEL) means the fault address was
          // captured as zero, not that 0 is a valid code address.
          //
          // With V:0 there is no departure and this row is RF again: the
          // first spontaneous reset, which BVA cannot describe.
          if (column == 0) screen_char = "B";
          else if (column == 1) screen_char = d_pcm_level[8] ? "V" : "R";
          else if (column == 2) screen_char = ":";
          else if (column >= 3 && column <= 10)
            screen_char = hex32_ascii(d_pcm_level[8] ? d_badvaddr
                                                     : d_bridge_info,
                                      column-3);
          // V187: the PC of the store that landed in F_E4B0's frame from
          // outside F_E4B0 (FL bit 10 set). V189: with no such store, the
          // tail is CCCCBBBB - sectors checked (F_EC24 entries) and checksum
          // mismatches (8802EC54), live and saturating.
          else if (column >= 12 && column <= 19)
            screen_char = hex32_ascii(d_array_pc, column-12);
        end
        10: begin
          // DO: the opcode ONE DECODE BEFORE the last PC in the program, which
          // for a jump is the branch itself. Read it with DP (row 14):
          //
          //   DO = a jr/jalr (000000xx) or a j (02xxxxxx), and DP = DO's delay
          //   slot: the program jumped out on purpose. For a restart that is
          //   the game deciding to go back to the boot ROM, which is what an
          //   error path or a watchdog path looks like in software.
          //
          //   Anything else is the instruction preceding the faulting one, so
          //   read DP as the last instruction that got to run.
          //
          // With NO departure captured (V:0) this row is not an opcode at all:
          // it is the SDRAM adapter's live status, {15'd0, packed_ready_seen,
          // adapter_status[15:0]}, and its label changes to AS for that reason.
          // See the adapter's debug_status for the bit legend; the two bits
          // worth knowing here are startup_done (bit 13 of the low half) and the
          // 2-bit FSM state (bits 15:14).
          if (column == 0) screen_char = d_pcm_level[8] ? "D" : "A";
          else if (column == 1) screen_char = d_pcm_level[8] ? "O" : "S";
          else if (column == 2) screen_char=":";
          else if (column >= 3 && column <= 10)
            screen_char=hex32_ascii(d_cpu_prev_op, column-3);
          // V184 S0: the value `lw t6,0x30(sp)` at 0x8802EC44 delivered. On the
          // V183 board this was a garbage pointer and the next instruction took
          // an AdEL; a sane value here means the stack slot was read correctly
          // and the fault is downstream.
          else if (column >= 12 && column <= 19)
            screen_char=hex32_ascii(d_stack_probe0, column-12);
        end
        // The Pocket port repurposes this row: ET carried the eret target on
        // MiSTer, but the Pocket build has no eret capture wired, so BF shows
        // the boot supervisor instead. AU/AF stay as audio health.
        11: begin
          // BF: boot supervisor flags.
          //   bit 0  clk_sdram_ctl has toggled (SDRAM clock alive)
          //   bit 1  reference PLL locked (ki_pll)
          //   bit 2  Start+Select chord held (diagnostic)
          //   bit 3  ioctl_download still asserted
          //   bit 4  core PLL locked
          //   bit 5  boot_loaded (ROM fully in SDRAM)
          //   bit 6  sdram_ready
          //   bit 7  loader FIFO overflow
          //   bit 8  APF end marker (0x008F) seen
          //   bit 9  short image (end marker before 0x480000)
          //   bit 10 loader aborted (timeout fallback)
          //   bit 11 loader_abort requested
          //   bit 12 watchdog timed out
          //   bits 15-13 boot_state (0 wait PLL, 1 wait SDRAM, 2 loading,
          //              3 ready, 4 timeout)
          // V185: after boot the BF word is history, so this row shows S3 -
          // the watched slot's physical address - and FL, the flag byte above.
          // S3:08087B30   FL:2C reads: the slot is 0x08087B30 (KSEG0
          // 0x88087B30); flags 0x2C = 0010_1100: a refill of its index
          // happened (bit7=0? no - bit5 and bit3 and bit2), see the port
          // comment for the bit list.
          if (d_boot_loaded) begin
            if (column == 0) screen_char="S";
            else if (column == 1) screen_char="3";
            else if (column == 2) screen_char=":";
            else if (column >= 3 && column <= 10)
              screen_char=hex32_ascii(d_stack_probe3, column-3);
            else if (column == 14) screen_char="F";
            else if (column == 15) screen_char="L";
            else if (column == 16) screen_char=":";
            else if (column == 17) screen_char=hex_ascii({4'b0000, d_stack_flags[11:8]});
            else if (column == 18) screen_char=hex_ascii({4'b0000, d_stack_flags[7:4]});
            else if (column == 19) screen_char=hex_ascii({4'b0000, d_stack_flags[3:0]});
          end else begin
          if (column == 0) screen_char="B";
          else if (column == 1) screen_char="F";
          else if (column == 2) screen_char=":";
          else if (column >= 3 && column <= 10)
            screen_char=hex32_ascii(d_cpu_ret_prev, column-3);
          else if (column == 11) screen_char=" ";
          else if (column == 12) screen_char="A";
          else if (column == 13) screen_char="U";
          else if (column == 14) screen_char=":";
          else if (column >= 15 && column <= 19)
            screen_char=hex32_ascii(d_pcm_health, column-12);
          end
        end
        // RC carries BOTH restart shapes, because they are mutually
        // exclusive explanations of the same symptom:
        //
        //   digits 0-1  executions of 0x88000000, the address the boot ROM
        //               hands control to. Boot is exactly 1; 2 or more is the
        //               game restarting ITSELF, which leaves no reset and no
        //               boot-ROM transition.
        //   digits 2-3  ATA INITIALIZE DEVICE PARAMETERS commands. Only the
        //               disk-init routine issues one and only startup calls
        //               it, so this is the same question asked a second way -
        //               and it does not depend on guessing an address.
        //   digits 4-7  RAM -> boot ROM transitions, the departure count.
        //
        // With RS and RF that is a complete decision table for a restart:
        // reset, jump to ROM, software re-entry, or none of the three.
        // AD replaces RC as of v181. RC carried both restart shapes; the
        // memory link is now the open question, and RC's two halves are still
        // visible where they always were - the departure count on the ET/BF
        // row and the re-entry count in the boot summary.
        //
        // AD is the adapter's four link counters, cumulative and wrapping:
        //
        //   AD:XXXXYYYY - digits 7-4 request cycles, 3-0 beats handed over
        // Actually eight hex digits, high field first:
        //   digits 7-6  [31:24] cycles with a primary request asserted
        //   digits 5-4  [23:16] primary launches (the FSM left IDLE for the
        //                       bridge, whether directly or from its queue)
        //   digits 3-2  [15:8]  request_done pulses
        //   digits 1-0  [7:0]   data beats handed to the bridge
        //
        // One 16-word line fill = 1 launch, 8 beats, 1 done, and the bridge
        // holds request_read high for one cycle, so a healthy 12-fill boot
        // reads AD:0C 0C 0C 60. A fill that hangs with the adapter idle and
        // nothing owed shows which of the four stopped first: request cycles
        // without launches means the FSM did not take it; launches without
        // dones means the controller never completed it; dones without beats
        // means the controller returned no data.
        12: begin
          if (column == 0) screen_char="A";
          else if (column == 1) screen_char="D";
          else if (column == 2) screen_char=":";
          else if (column >= 3 && column <= 10)
            screen_char=hex32_ascii(d_adapter_counts, column-3);
          // V184 S1, the D-cache evidence for the S0 load:
          //   digits 7-3 (31:12) physical line of the last refill of the
          //                      slot's index. 0802E is the stack's own line.
          //   digit  2   (11:8)  {hit, miss, loaded!=stored, store captured}
          //                      so 4 = hit and matching, 8 = miss, C = miss
          //                      and the value differed, 0 = never captured.
          //   digits 1-0 (7:0)   interrupts + exception entries in between.
          else if (column >= 12 && column <= 19)
            screen_char=hex32_ascii(d_stack_probe1, column-12);
        end
        // The disk.
        //
        // AT is the ATA state machine, SR the status register, ER the error
        // register - note ER reads 01 out of RESET (ki_ata.sv:287), so 01 is
        // the idle value and not a fault.
        13: case (column)
          0: screen_char="A"; 1: screen_char="T"; 2: screen_char=":";
          3: screen_char=hex_ascii({1'b0, d_ata_state});
          5: screen_char="S"; 6: screen_char="R"; 7: screen_char=":";
          8: screen_char=hex_ascii(d_ata_status[7:4]);
          9: screen_char=hex_ascii(d_ata_status[3:0]);
          11: screen_char="E"; 12: screen_char="R"; 13: screen_char=":";
          14: screen_char=hex_ascii(d_ata_error[7:4]);
          15: screen_char=hex_ascii(d_ata_error[3:0]);
          // Columns 16-19 were free, and with a departure captured (V:1) rows 10
          // and 14 stop showing the ATA at all - they hold DP/DO instead. The
          // live word arrives on cpu_response_status, which used to be a tied-off
          // constant:
          //
          //   column 16      bits 23:20 = {irq, irq_pending, nIEN, unused}
          //   columns 17-18  data_index, 8 bits, progress through the sector
          //
          // The nibble is the whole point of the field. It is NOT four
          // independent bits: ki_ata.sv:174 drives `irq = irq_pending &&
          // !nIEN`, so bit 23 can never be set while bit 21 is. That leaves
          // exactly four reachable values, and reading them as hex:
          //
          //   0  = 0000  nothing pending, nothing masked - idle, the normal value
          //   2  = 0010  nIEN set with nothing pending - interrupts are MASKED
          //              at the drive and there is no reason to raise one
          //   6  = 0110  irq_pending set AND nIEN set - the drive has data
          //              waiting and is holding its own line low. Cause.IP[3]
          //              stays 0, so a poll loop never exits. This is the
          //              masked case, and it is what makes a live drive look dead.
          //   C  = 1100  irq up, irq_pending set, nIEN clear - the CPU can see
          //              it. If the game is still stuck on 6 vs C, the fault is
          //              downstream in the COP0 interrupt path, not here.
          //
          // E (1110) is unreachable and must never be documented as "masked":
          // nIEN high forces irq low, which is 6. An earlier revision of this
          // comment said E, and that was wrong by one bit.
          //
          // An even earlier cut rendered bit 22 alone plus two data_index bits
          // taken from the wrong lanes ([15:12] and [11:8] instead of [19:16]
          // and [15:12]); a reading of "P100" meant irq_pending=1 with
          // data_index not actually shown at all.
          16: screen_char=hex_ascii(d_cpu_response_status[23:20]);
          17: screen_char=hex_ascii(d_cpu_response_status[19:16]);
          18: screen_char=hex_ascii(d_cpu_response_status[15:12]);
          default: screen_char=" ";
        endcase
        // AC packs, left to right:
        //
        //   digits 0-1   the LAST COMMAND byte the game wrote. EC is
        //                IDENTIFY, 20/21/C4 read sectors, 30/31/C5 write.
        //   digit  2     bit 3 irq line now, bit 2 irq_pending, bit 1 nIEN
        //                (interrupts DISABLED when set), bit 0 unused
        //   digits 3-4   the live sector-buffer index
        //   digits 5-7   data-port writes accepted, the write-path counter
        // AF shows the worst output step and the same discontinuity count.
        // DP/V/C: the departure capture, which replaced the reboot capture in
        // v1.0.14.
        //
        //   V   whether a departure was captured at all (read this FIRST)
        //
        //   V:1  DP  the last address executed in the decompressed program
        //            (0x88xxxxxx) before control left it - the delay slot of
        //            the branch in DO, when the exit was a branch
        //        C   01 = control went to the boot ROM, 10 = it dropped
        //            straight back to 0x88000000 with no boot ROM in between
        //        DO  (row 10) the opcode at DP
        //
        //   V:0  AI  NOT an address. The ATA controller's live debug word
        //            {last_command, irq, irq_pending, nIEN, 0, data_index,
        //            data_writes} - last disk command in digits 0-1, a stuck
        //            ATA IRQ in digit 2.
        //        AS  (row 10) the SDRAM adapter's live status.
        //        C   00, always: there was no departure to classify.
        //
        // The labels change with V so that AI/AS cannot be read as an address
        // and an opcode. They were, in a session that recorded "DP:91C00000"
        // as a program counter; 0x91 is a disk command, not code.
        //
        // The old row latched the PC and reset-cause mask on the rising edge of
        // cpu_reset, and two hardware runs read V:0 from it: no reset term ever
        // asserted after boot. A game can restart itself in software, with no
        // reset at all, so the reset capture could not answer the question. The
        // departure capture is armed by the jump itself and can.
        //
        // Two readings to keep straight, because the screen invites both:
        //
        //   V:1 does NOT by itself prove a restart. The game may legitimately
        //   call into the boot ROM and that transition is captured too, so
        //   cross check with RC (row 12), whose high half counts RAM -> boot ROM
        //   transitions, and with PC (row 4).
        //
        //   V:0 with the game stopped means it neither reset nor jumped - it is
        //   HUNG - so the next thing to read is PC (row 4) and the disk
        //   (row 13).
        14: begin
          // The delay-slot relationship between DP and DO, and the validity
          // caveat, are in the block comment above.
          //
          // V is read before the digits, always. With V:0 this row is NOT a
          // program counter: it is the ATA controller's live debug word
          // {last_command, irq, irq_pending, nIEN, 0, data_index, data_writes},
          // which is where the last disk command and a stuck ATA IRQ can be
          // read from. The label says AI instead of DP in that case so the
          // digits cannot be mistaken for an address - they were, once.
          if (column == 0) screen_char = d_pcm_level[8] ? "D" : "A";
          else if (column == 1) screen_char = d_pcm_level[8] ? "P" : "I";
          else if (column == 2) screen_char=":";
          else if (column >= 3 && column <= 10)
            screen_char=hex32_ascii(d_ata_info, column-3);
          // V is the CAPTURE-VALID bit, and it must be read before C. Without
          // it "C:00" is ambiguous: it can mean "no departure" or "the capture
          // never fired and these are reset values". The first hardware report
          // was exactly that ambiguity, caused by a bug in the reset capture.
          else if (column == 12) screen_char="V";
          else if (column == 13) screen_char=":";
          else if (column == 14) screen_char=8'h30 + {7'd0, d_pcm_level[8]};
          else if (column == 16) screen_char="C";
          else if (column == 17) screen_char=":";
          // Two trigger bits, two hex digits, always in the same columns.
          else if (column == 18) screen_char=hex_ascii(d_pcm_level[7:4]);
          else if (column == 19) screen_char=hex_ascii(d_pcm_level[3:0]);
        end
        default: screen_char = " ";
      endcase
    end
  endfunction

  function automatic [7:0] trace_char(
    input logic  [3:0] row,
    input logic  [4:0] column,
    input logic [895:0] trace,
    input logic        valid
  );
    logic [63:0] entry;
    logic  [3:0] source;
    logic  [2:0] entry_index;
    begin
      trace_char = " ";
      // Rows 1 to 8 map to entries 0 to 7. Taking the low three bits keeps the
      // part-selects in range for every row value, including the ones that do
      // not use them, so no row can index past the end of the vector.
      entry_index = row[2:0] - 3'd1;
      entry  = trace[{entry_index, 6'd0} +: 64];
      source = trace[512 + {entry_index, 2'd0} +: 4];
      case (row)
        0: case (column)
          // The Pocket build has no live CPU trace (DEBUG_TRACE is off), so this
          // page carries the departure capture instead: row 8 holds the last PC
          // in the decompressed program and the opcode that left it, row 9 the
          // cause (01 = RAM -> boot ROM, 10 = dropped back to 0x88000000), the
          // capture-valid bit and the trigger id. Everything else on the page
          // reads zero, which is what "no exception context was recorded" looks
          // like. The title stays TRACE because the MiSTer build shares this
          // file and page 1 there really is the CPU trace.
          0: trace_char="K"; 1: trace_char="I";
          3: trace_char="T"; 4: trace_char="R"; 5: trace_char="A";
          6: trace_char="C"; 7: trace_char="E";
          9: trace_char="V"; 10: trace_char="1"; 11: trace_char="7";
          12: trace_char="9";
          default: trace_char=" ";
        endcase
        1, 2, 3, 4, 5, 6, 7, 8: begin
          if (column == 0) trace_char=hex_ascii(source);
          else if (column >= 2 && column <= 9)
            trace_char=hex32_ascii(entry[63:32], column-2);
          else if (column >= 11 && column <= 18)
            trace_char=hex32_ascii(entry[31:0], column-11);
        end
        9: begin
          if (column == 0) trace_char="C";
          else if (column == 1) trace_char="S";
          else if (column == 2) trace_char=":";
          else if (column >= 3 && column <= 10)
            trace_char=hex32_ascii(trace[575:544], column-3);
          else if (column == 12) trace_char="F";
          else if (column == 13) trace_char="R";
          else if (column == 14) trace_char=":";
          else if (column == 15) trace_char=8'h30+{7'd0, valid};
          else if (column == 17) trace_char="T";
          else if (column == 18) trace_char=":";
          else if (column == 19) trace_char=hex_ascii({1'b0, trace[738:736]});
        end
        10: begin
          if (column == 0) trace_char="E";
          else if (column == 1) trace_char="P";
          else if (column == 2) trace_char=":";
          else if (column >= 3 && column <= 10)
            trace_char=hex32_ascii(trace[607:576], column-3);
          else if (column == 13) trace_char="G";
          else if (column == 14) trace_char=":";
          else if (column == 15) trace_char=8'h30+{7'd0, trace[739]};
        end
        11: begin
          if (column == 0) trace_char="B";
          else if (column == 1) trace_char="V";
          else if (column == 2) trace_char=":";
          else if (column >= 3 && column <= 10)
            trace_char=hex32_ascii(trace[799:768], column-3);
        end
        12: begin
          if (column == 0) trace_char="S";
          else if (column == 1) trace_char="1";
          else if (column == 2) trace_char=":";
          else if (column >= 3 && column <= 10)
            trace_char=hex32_ascii(trace[831:800], column-3);
        end
        13: begin
          if (column == 0) trace_char="S";
          else if (column == 1) trace_char="2";
          else if (column == 2) trace_char=":";
          else if (column >= 3 && column <= 10)
            trace_char=hex32_ascii(trace[863:832], column-3);
        end
        // TX: the translation-exception census, so "this was the first TLB
        // exception the game ever took" can be checked rather than assumed.
        //
        //   digits 0-2  data-read TLB exceptions
        //   digits 3-4  data-write
        //   digits 5-6  instruction fetch
        //   digit  7    1 = the first data exception was a refill MISS
        //               (no matching entry) rather than an invalid-entry hit
        //
        // Counts saturate instead of wrapping: a wrapped count would read as a
        // small number and be indistinguishable from a healthy one.
        14: begin
          if (column == 0) trace_char="T";
          else if (column == 1) trace_char="X";
          else if (column == 2) trace_char=":";
          else if (column >= 3 && column <= 10)
            trace_char=hex32_ascii(trace[895:864], column-3);
        end
        // Row 15 is below the visible 240 lines. Anything placed there is
        // invisible on hardware; see the status page's note.
        default: trace_char = " ";
      endcase
    end
  endfunction

  function automatic [34:0] glyph_bits(input logic [7:0] character);
    begin
      case (character)
        "0": glyph_bits={5'b01110,5'b10001,5'b10011,5'b10101,5'b11001,5'b10001,5'b01110};
        "1": glyph_bits={5'b00100,5'b01100,5'b00100,5'b00100,5'b00100,5'b00100,5'b01110};
        "2": glyph_bits={5'b01110,5'b10001,5'b00001,5'b00010,5'b00100,5'b01000,5'b11111};
        "3": glyph_bits={5'b11110,5'b00001,5'b00001,5'b01110,5'b00001,5'b00001,5'b11110};
        "4": glyph_bits={5'b00010,5'b00110,5'b01010,5'b10010,5'b11111,5'b00010,5'b00010};
        "5": glyph_bits={5'b11111,5'b10000,5'b10000,5'b11110,5'b00001,5'b00001,5'b11110};
        "6": glyph_bits={5'b01110,5'b10000,5'b10000,5'b11110,5'b10001,5'b10001,5'b01110};
        "7": glyph_bits={5'b11111,5'b00001,5'b00010,5'b00100,5'b01000,5'b01000,5'b01000};
        "8": glyph_bits={5'b01110,5'b10001,5'b10001,5'b01110,5'b10001,5'b10001,5'b01110};
        "9": glyph_bits={5'b01110,5'b10001,5'b10001,5'b01111,5'b00001,5'b00001,5'b01110};
        "A": glyph_bits={5'b01110,5'b10001,5'b10001,5'b11111,5'b10001,5'b10001,5'b10001};
        "B": glyph_bits={5'b11110,5'b10001,5'b10001,5'b11110,5'b10001,5'b10001,5'b11110};
        "C": glyph_bits={5'b01111,5'b10000,5'b10000,5'b10000,5'b10000,5'b10000,5'b01111};
        "D": glyph_bits={5'b11110,5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b11110};
        "E": glyph_bits={5'b11111,5'b10000,5'b10000,5'b11110,5'b10000,5'b10000,5'b11111};
        "F": glyph_bits={5'b11111,5'b10000,5'b10000,5'b11110,5'b10000,5'b10000,5'b10000};
        "G": glyph_bits={5'b01111,5'b10000,5'b10000,5'b10111,5'b10001,5'b10001,5'b01110};
        "H": glyph_bits={5'b10001,5'b10001,5'b10001,5'b11111,5'b10001,5'b10001,5'b10001};
        "I": glyph_bits={5'b01110,5'b00100,5'b00100,5'b00100,5'b00100,5'b00100,5'b01110};
        "K": glyph_bits={5'b10001,5'b10010,5'b10100,5'b11000,5'b10100,5'b10010,5'b10001};
        "L": glyph_bits={5'b10000,5'b10000,5'b10000,5'b10000,5'b10000,5'b10000,5'b11111};
        "M": glyph_bits={5'b10001,5'b11011,5'b10101,5'b10101,5'b10001,5'b10001,5'b10001};
        "N": glyph_bits={5'b10001,5'b11001,5'b10101,5'b10011,5'b10001,5'b10001,5'b10001};
        "O": glyph_bits={5'b01110,5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b01110};
        "P": glyph_bits={5'b11110,5'b10001,5'b10001,5'b11110,5'b10000,5'b10000,5'b10000};
        "Q": glyph_bits={5'b01110,5'b10001,5'b10001,5'b10001,5'b10101,5'b10010,5'b01101};
        "R": glyph_bits={5'b11110,5'b10001,5'b10001,5'b11110,5'b10100,5'b10010,5'b10001};
        "S": glyph_bits={5'b01111,5'b10000,5'b10000,5'b01110,5'b00001,5'b00001,5'b11110};
        "T": glyph_bits={5'b11111,5'b00100,5'b00100,5'b00100,5'b00100,5'b00100,5'b00100};
        "U": glyph_bits={5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b01110};
        "V": glyph_bits={5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b01010,5'b00100};
        "X": glyph_bits={5'b10001,5'b10001,5'b01010,5'b00100,5'b01010,5'b10001,5'b10001};
        "W": glyph_bits={5'b10001,5'b10001,5'b10001,5'b10101,5'b10101,5'b10101,5'b01010};
        ":": glyph_bits={5'b00000,5'b00100,5'b00100,5'b00000,5'b00100,5'b00100,5'b00000};
        default: glyph_bits=35'd0;
      endcase
    end
  endfunction

  logic [7:0] character;
  logic [34:0] glyph;
  logic [34:0] shifted_glyph;
  logic [4:0] glyph_row;
  logic glyph_pixel;
  logic [2:0] font_x;
  logic [2:0] font_y;

  always_comb begin
    // The trace page is not re-snapshotted at frame_start. Its source freezes
    // once and never changes again, and KillerInstinct.sv latches it on the
    // clk_core side only after that freeze has been observed, so it is already
    // a stable capture rather than a live value being sampled.
    if (ENABLE_EXTRA_PAGES) begin
      case (page)
        2'd1: character = trace_char(v_count[7:4], h_count[8:4],
                                     trace_bus, trace_valid);
        2'd2: character = perf_char(v_count[7:4], h_count[8:4], perf, perf_worst, bg_perf);
        2'd3: character = prof_char(v_count[7:4], h_count[8:4], perf_prof, prof_fine_base);
        default: character = screen_char(v_count[7:4], h_count[8:4],
                                         diagnostic_snapshot, bist_snapshot);
      endcase
    end else begin
      character = screen_char(v_count[7:4], h_count[8:4],
                              diagnostic_snapshot, bist_snapshot);
    end
    glyph = glyph_bits(character);
    font_x = h_count[3:1];
    font_y = v_count[3:1];
    shifted_glyph = glyph >> ((6-font_y)*5);
    glyph_row = (font_y < 7) ? shifted_glyph[4:0] : 5'd0;
    glyph_pixel = (font_x < 5) ? glyph_row[4-font_x] : 1'b0;

    red = 8'h08;
    green = 8'h0c;
    blue = 8'h14;
    if (!display_enable) begin
      red = 8'h00;
      green = 8'h00;
      blue = 8'h00;
    end else if (glyph_pixel) begin
      if (v_count[7:4] == 0) begin
        red = 8'h40;
        green = 8'he0;
        blue = 8'hff;
      // Row 3 is the CPU error row on the status page only. On the trace page
      // it is an ordinary decode, and colouring it red would read as a fault
      // marker on whichever instruction happened to land there.
      end else if ((page == 2'd0) && (v_count[7:4] == 3) && (errors_snapshot != 0)) begin
        red = 8'hff;
        green = 8'h40;
        blue = 8'h40;
      end else begin
        red = 8'he8;
        green = 8'he8;
        blue = 8'he8;
      end
    end
  end
endmodule

`default_nettype wire
