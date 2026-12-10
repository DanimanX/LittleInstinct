// SPDX-License-Identifier: GPL-3.0-only
`default_nettype none

module ki_memory_bridge #(
  // A demand read of the framebuffer streams, a qword a cycle; see
  // FB_READ_ISSUE. 0 reads every qword in two cycles, as a read-ahead's.
  parameter bit FB_STREAM = 1'b1,
  // Pocket SDRAM wires DQM, so a CPU line write-back with absent qwords or
  // partial bytes goes out as one 16-word burst with its real byte enables
  // instead of wb_split's per-qword bursts. 0 is bit-identical to the MiSTer
  // split path.
  parameter bit LINE_DQM = 1'b1
) (
  input  wire         clk,
  input  wire         ddr_clk,
  input  wire         reset,

  input  wire         cpu_request,
  // While high, no CPU request is started. One already started finishes, and
  // the next waits in pending_* until this falls, so the CPU stalls on its
  // next miss or I/O access while scanout, the DCS ROM and downloads carry
  // on. Only IDLE consults it, so it never splits a transaction. This is how
  // the core pauses.
  input  wire         cpu_hold,
  input  wire         cpu_rnw,
  input  wire  [31:0] cpu_address,
  input  wire         cpu_req64,
  input  wire   [2:0] cpu_size,
  input  wire   [7:0] cpu_write_mask,
  input  wire  [63:0] cpu_data_write,
  // A whole dirty cache line in ONE request: 32 bytes, valid with cpu_request
  // while cpu_line_write is high, and always 32-byte aligned. It goes out as
  // the same single 16-word burst the write gather below produces, so the two
  // share the holding registers. cpu_write_mask[3:0] says which of its four
  // qwords to write, bit i for offset 8i: all four is one 16-word burst, and
  // anything less is one 4-word burst per qword written - never a burst with
  // masked words in it (see wb_split). See cpu.vhd's mem_line_write.
  input  wire         cpu_line_write,
  input  wire [255:0] cpu_line_data,
  // The line's bytes, bit 8i+j for byte j of qword i, ANDed with the qword
  // mask. Only FB_LINE_WRITE uses them - the framebuffer RAM has real byte
  // enables - and every CPU line into SDRAM has whole qwords. Tie to all ones
  // where nothing drives it.
  input  wire  [31:0] cpu_line_bytes,
  // The read is the data cache's read-ahead fetching a line nothing has
  // asked for yet (cpu.vhd's mem_line_ra), not a demand fill. Tie low where
  // nothing drives it.
  input  wire         cpu_line_ra,
  output logic [63:0] cpu_data_read,
  output logic        cpu_done,
  output logic        cpu_grant,
  output wire  [63:0] cpu_cache_data,
  // One pulse per 64-bit word of a line, in address order. The last comes no
  // later than cpu_done - for a line from SDRAM, on the same clock. Both
  // caches take a beat while their fill is active, which cpu.vhd ends on the
  // edge after cpu_done, so a beat on cpu_done's own clock is still theirs.
  // A qword from SDRAM is not registered here: it goes out on the clock its
  // second half arrives from the adapter.
  output wire         cpu_cache_data_ready,
  // Nothing of the CPU's that touches SDRAM is in flight or held here, and
  // the CPU is not being held: the bridge's half of the direct fill path's
  // ordering rule (cpu.vhd, fast_go). A line written back into the
  // framebuffer, waiting or being written, does not count.
  output wire         fast_ok,

  output logic        io_request,
  output logic        io_write,
  output logic [31:0] io_address,
  output logic [31:0] io_write_data,
  output logic  [3:0] io_byte_enable,
  input  wire  [31:0] io_read_data,
  input  wire         io_done,

  input  wire         ioctl_download,
  input  wire         ioctl_wr,
  input  wire  [15:0] ioctl_index,
  input  wire  [26:0] ioctl_addr,
  input  wire  [15:0] ioctl_dout,
  output logic        ioctl_wait,
  output logic        boot_loaded = 1'b0,

  input  wire         video_request,
  input  wire  [27:0] video_address,
  // 64-bit words this request asks for, 1..4; zero is taken as four. Every
  // request lies inside one of the two framebuffer pages - the only bases
  // ki_board_io can select - and is served from the framebuffer RAM's own
  // port, never from SDRAM.
  input  wire   [2:0] video_words,
  output logic [63:0] video_data,
  // One pulse per assembled 64-bit word, in address order, each strictly
  // before video_done. A single-word requester can ignore it and keep reading
  // video_data at video_done as before.
  output logic        video_data_valid,
  output logic        video_done,

  // DCS sound ROM read port, from KillerInstinct_MiSTer-audio. The ADSP-2105
  // fetches its program and sample data out of the DCS banks the loader put in
  // DDR3 at STORE_DCS, so this is a third requester on the DDR service state
  // machine alongside the CPU's write and read. It crosses to ddr_clk through
  // the same mailbox-and-toggle pattern the CPU read already uses rather than
  // a second mechanism.
  input  wire         dcs_rom_request,
  input  wire  [18:0] dcs_rom_address,
  output logic        dcs_rom_ready,
  output logic [63:0] dcs_rom_data,

  output logic [24:0] sdram_address,
  // Up to four words, low word first, with one byte-enable pair per word.
  // Up to 16 words - one 32-byte cache line. A dirty line is gathered here
  // and written as a single burst; see the gather block below.
  output logic [255:0] sdram_write_data,
  output logic  [31:0] sdram_byte_enable,
  // Words to transfer: reads 1..SDRAM_MAX_BURST, writes 1..4.
  output logic  [4:0] sdram_burst,
  output logic        sdram_read,
  output logic        sdram_write,
  // TWO 16-bit words per beat, low word first. ki_sdram_x2 packs them so the
  // bridge still sees one beat per clk_core cycle when the controller runs at
  // twice this clock. Every
  // burst this bridge issues is an even number of words (2, 4, 8, 12 or 16),
  // so sdram_read_be is always 2'b11 here; the odd-tail case exists for the
  // BIST's single-word probe and is checked below rather than assumed.
  input  wire  [31:0] sdram_read_data,
  input  wire   [1:0] sdram_read_be,
  // One pulse per returned word of a burst read, in address order. The final
  // pulse always precedes sdram_done.
  input  wire         sdram_data_valid,
  input  wire         sdram_done,
  input  wire         sdram_ready,

  input  wire         ddram_busy,
  output logic  [7:0] ddram_burstcnt,
  output logic [28:0] ddram_addr,
  input  wire  [63:0] ddram_dout,
  input  wire         ddram_dout_ready,
  output logic        ddram_rd,
  output logic [63:0] ddram_din,
  output logic  [7:0] ddram_be,
  output logic        ddram_we,

  // One-cycle strobes on each CPU access ACCEPTED inside the framebuffer
  // window, counted per frame at the top level. They show whether the game
  // reads the framebuffer at all: if the blit does read-modify-write, a fault
  // in the read path does not just return bad data to the CPU, it makes the
  // CPU write CORRUPTED pixels back.
  output logic        fb_read_accept,
  output logic        fb_write_accept,
  // Per-frame census of how long CPU requests spend in this bridge, for the
  // Perf debug page. The CPU counts ITS cycles per D-cache line fill; this
  // says how much of that is spent here.
  //
  // NOTE THE UNITS. This module runs on clk_core at 50 MHz while the CPU runs
  // at 100, so one count here is TWO CPU cycles. BO x 2 against the CPU's
  // DC/MC is the whole point: if they match, the latency is inside this
  // bridge; if BO x 2 is much smaller, it is being lost outside it.
  //
  //   perf_cpu_outstanding  a CPU request is in flight here (have_cpu)
  //   perf_cpu_burst        that request is in its SDRAM read
  //
  // Both are units of 256 clk_core cycles, saturating, latched on perf_frame
  // and held for the following frame - which is what makes them safe to
  // sample from the CPU domain.
  input  wire         perf_frame,
  output logic [15:0] perf_cpu_outstanding = 16'd0,
  output logic [15:0] perf_cpu_burst = 16'd0,
  // V241: KI1 background accelerator census, one GAME frame (page flip to
  // page flip, perf_flip toggles at each) per window, latched at the flip and
  // held for the next frame. clk_core cycles; the CPU shares this clock.
  //
  //   [15:0]  BB  cycles ki_bg_accel was busy, units of 256. The stub's
  //               WAIT load stalls the CPU for all of it.
  //   [31:16] BM  of those, cycles with an accelerator SDRAM request waiting
  //               for the arbiter or in its burst, units of 256
  //   [47:32] BN  accelerator starts (busy rising), a count
  //   [63:48] WB  CPU dirty-line write-backs, a count (the stub's D-cache
  //               flush adds its dirty lines here)
  //   [79:64] CY  the game frame's length, units of 256
  //   [95:80] BW  cycles the CPU's WAIT load sat in this bridge, x256
  input  wire         perf_flip,
  output logic [95:0] perf_bg = 96'd0,
  // V242: ki_bg_accel's dbg_params, live (constant between calls).
  output wire [135:0] perf_bg_params,
  // V244/V246: how the stub got (or did not get) armed, since reset.
  //   [63:32] the last word read at 0x0803_0B9C (the signature slot)
  //   [31:24] completed SDRAM reads of line 0x0803_0B80 (saturating)
  //   [23:16] SDRAM reads of line 0x0803_0BA0, i.e. served unarmed
  //   [15:8]  stub line 0 served
  //   [7:4]   disarms by a CPU write into 0x0803_0B80..0x0803_0C1F
  //   [1] ever armed by 0BA0, [0] armed now
  output logic [63:0] perf_bg_arm = 64'd0,
  output logic [31:0] debug_write_count = 32'h0000_0000,
  output logic [31:0] debug_low_write_count = 32'h0000_0000,
  output logic [31:0] debug_main_write_count = 32'h0000_0000,
  // Loader-side state for the debug page: FSM, queue depth, end-to-end flags.
  output logic [31:0] debug_download_info,
  // The CPU port under contention, for the status page's BR row:
  //
  //   [31:27] this bridge's state, live, indexed per the state_t enum
  //           (0 IDLE, 1 BOOT_CACHE_READ_WAIT, ... 25 VID_WAIT)
  //   [26:24] unused here; ki_core_pocket.sv fills them with the data
  //           cache's own state bits [4:3] - they are 0 from this port alone
  //   [23:16] how many times the starvation guard admitted the CPU ahead of
  //           video/DCS, saturating
  //   [15:0]  the WORST age a CPU request ever reached since reset, in
  //           clk_core cycles, saturating at 16'hFFFF. A maximum, not the
  //           live age: after a hang the photo still shows the age at the
  //           stall, and after a clean boot it shows the worst case.
  output logic [31:0] debug_cpu_wait_info,
  // V181 diagnostic: the read path of THIS SIDE of the adapter link. The V180
  // hardware reading was the bridge parked in SDRAM_READ_WAIT while the
  // adapter reported ADAPTER_IDLE with nothing owed, which says only that the
  // two disagree; these four counters say which side stopped counting.
  //
  //   [31:24] sdram_read bursts issued (wrapping)
  //   [23:16] sdram_data_valid beats seen while in SDRAM_READ_WAIT (wrapping)
  //   [15:8]  sdram_done pulses, in ANY state (wrapping)
  //   [7]     done_owed, live
  //   [6]     sticky: a done HAS been seen during the read in progress. Cleared
  //           on the cycle this bridge enters SDRAM_READ_WAIT, set by a done
  //           while in it. If it is 0 with [15:8] advanced past the last
  //           read's share, every done is being discarded as an owed one.
  //   [5]     sdram_ready, live
  //   [4:0]   read_words_remaining, live
  //
  // A healthy 16-word line fill is one sdram_read, 8 beats and 1 done.
  output logic [31:0] debug_sdram_counts
);
  import ki_board_pkg::*;

  localparam logic [27:0] STORE_LOW  = KI_STORE_LOW;
  localparam logic [27:0] STORE_MAIN = KI_STORE_MAIN;
  localparam logic [27:0] STORE_BOOT = KI_STORE_BOOT;
  localparam logic [27:0] STORE_DCS  = KI_STORE_DCS;

  localparam integer BOOT_CACHE_BYTES = 8 * 1024;
  localparam integer BOOT_CACHE_WORDS = BOOT_CACHE_BYTES / 8;
  localparam integer BOOT_CACHE_ADDR_WIDTH = $clog2(BOOT_CACHE_WORDS);

  localparam integer DOWNLOAD_FIFO_DEPTH = 16;
  localparam logic [4:0] DOWNLOAD_FIFO_HIGH_WATER = 5'd8;

  // Longest burst ki_sdram_burst / ki_sdram_adapter accept, and the number of
  // 16-bit words that share one SDRAM row under that controller's
  // decomposition (col = byte_addr[9:1], so 512 words per row). A burst walks
  // consecutive columns without re-ACTIVATEing, so it must not cross a row
  // boundary; a request that would is split into two bursts here.
  localparam logic [4:0] SDRAM_MAX_BURST = 5'd16;
  localparam integer SDRAM_ROW_WORDS = 512;

  // The real CPU board does not return its EPROM at FPGA-memory speed. Every
  // 32-bit EPROM access carries 64 CPU clocks of RdRdy delay. The CPU runs at
  // 100 MHz while this bridge runs at 50 MHz, so each 16-bit bridge word owes
  // 16 clk cycles:
  //
  //   2 words * 16 clk = 32 clk = 64 CPU clocks.
  //
  // Scaling by active_read_words preserves the same board-visible delay for
  // 64-bit fetches and 32-byte cache-line fills, regardless of whether the
  // data itself comes from the boot M10K, the line buffer, or SDRAM.
  localparam integer BOOT_ROM_WAIT_SHIFT = 4;

  // 22 states, so five bits.
  typedef enum logic [4:0] {
    IDLE,
    BOOT_CACHE_READ_WAIT,
    BOOT_CACHE_READ_RETURN,
    SDRAM_READ_ISSUE,
    SDRAM_READ_WAIT,
    SDRAM_WRITE_ISSUE,
    SDRAM_WRITE_WAIT,
    SDRAM_WRITE_RMW_WAIT,
    SDRAM_WRITE_RMW_ISSUE,
    SDRAM_WB_FLUSH_ISSUE,
    SDRAM_WB_FLUSH_WAIT,
    IO_WAIT,
    FB_READ_ISSUE,
    FB_READ_WAIT,
    FB_WRITE,
    FB_LINE_WRITE,
    DOWNLOAD_SDRAM_WRITE_ISSUE,
    DOWNLOAD_SDRAM_WRITE_WAIT,
    ROM_LINE_FILL_ISSUE,
    ROM_LINE_FILL_WAIT,
    ROM_LINE_RETURN,
    BOOT_ROM_ACCESS_WAIT,
    DCS_ROM_READ_ISSUE,
    DCS_ROM_READ_WAIT,
    VID_ISSUE,
    VID_WAIT,
    BG_SDRAM_WAIT,
    BG_STUB_RETURN
  } state_t;

  state_t state = IDLE;
  state_t boot_rom_return_state = IDLE;
  logic [8:0] boot_rom_wait_cycles = 9'd0;

  logic cpu_pending = 1'b0;
  logic pending_rnw = 1'b1;
  logic [31:0] pending_address = 32'd0;
  logic pending_req64 = 1'b0;
  logic [2:0] pending_size = 3'd1;
  logic [7:0] pending_write_mask = 8'd0;
  logic [63:0] pending_data_write = 64'd0;
  logic        pending_line_write = 1'b0;
  logic        pending_line_ra = 1'b0;
  // The request waiting is a line written back into the framebuffer.
  logic        pending_fb_line = 1'b0;
  logic [255:0] pending_line_data = 256'd0;
  logic  [31:0] pending_line_bytes = 32'hFFFF_FFFF;

  logic [31:0] operation_address = 32'd0;
  logic operation_req64 = 1'b0;
  logic [7:0] operation_write_mask = 8'd0;
  logic [63:0] operation_write_data = 64'd0;

  logic [24:0] memory_word_address = 25'd0;
  logic [2:0] memory_word_count = 3'd0;
  logic [2:0] read_beats_remaining = 3'd0;
  logic [63:0] read_buffer = 64'd0;
  logic [63:0] read_buffer_next;
  // 64-bit beats of the current SDRAM read handed to the CPU, counted on the
  // edge each is handed over, so it reads the NEXT beat's index; the fourth
  // wraps it to 0. Only simulation reads it, so synthesis prunes it.
  logic [1:0] fill_beat = 2'd0;

  // ---- narrow stores, without DQM ----------------------------------------
  // A store that does not write every byte of every word in its burst cannot
  // go out with the missing bytes masked off by DQM. The board ignores DQM (a
  // fully masked word is written anyway), so those bytes would land on live
  // memory carrying whatever the store's data register holds in their lanes.
  // `sw` and `sd` fill every byte and take the direct path; `sh`, `sb` and a
  // partial `sdl`/`sdr` become read-modify-write here: read the burst's words,
  // merge the enabled bytes, write them all back with every enable set.
  wire wr_mask_full = operation_req64 ? (operation_write_mask == 8'hff)
                                      : (operation_write_mask[3:0] == 4'hf);
  logic [63:0] rmw_read = 64'd0;
  logic  [1:0] rmw_index = 2'd0;
  logic [63:0] rmw_merged;
  always_comb begin
    for (int b = 0; b < 8; b++)
      rmw_merged[b*8 +: 8] = operation_write_mask[b] ?
          operation_write_data[b*8 +: 8] : rmw_read[b*8 +: 8];
  end

  // Burst read bookkeeping. `read_word_index` is the position inside the
  // 64-bit word being assembled; `read_words_remaining` is how much of the
  // whole operation is still outstanding, across however many bursts it takes.
  logic  [1:0] read_word_index = 2'd0;
  logic  [4:0] read_words_remaining = 5'd0;

  // Boot-ROM line buffer.
  //
  // The boot ROM addresses itself through 0xBFC0xxxx (KSEG1), which MIPS
  // defines as UNCACHED - `lui s4,0xBFC0` at 9FC007AC and `lui a1,0xBFC0` at
  // 9FC006A8 - so the CPU's data cache correctly refuses to cache it. The boot
  // decompressor at 9FC00DEC then walks the ROM ONE BYTE at a time, and a byte
  // load makes this bridge fetch the enclosing 32-bit word, so four
  // consecutive byte reads re-fetch the same two SDRAM words.
  //
  // Caching it HERE is architecturally invisible: the boot ROM is immutable
  // once downloaded, so there is nothing for the CPU's uncached semantics to
  // go stale against. One 16-word burst fill replaces up to 32 separate
  // transactions.
  localparam integer ROM_LINE_WORDS = 16;
  (* ramstyle = "logic" *)
  logic [15:0] rom_line [0:ROM_LINE_WORDS-1];
  logic [20:0] rom_line_tag = 21'h1fffff;
  logic rom_line_valid = 1'b0;
  logic [3:0] rom_fill_index = 4'd0;
  logic [20:0] rom_pending_tag = 21'd0;
  logic [3:0] rom_line_offset = 4'd0;

  // Reset execution reaches the first KI hardware register after very few
  // retired instructions. Keep that early path in a true on-chip dual-port
  // ROM cache so reset fetches do not depend on external-memory latency.
  (* ramstyle = "M10K, no_rw_check" *)
  logic [63:0] boot_cache [0:BOOT_CACHE_WORDS-1];
  logic [BOOT_CACHE_ADDR_WIDTH-1:0] boot_cache_read_address = '0;
  logic [63:0] boot_cache_read_data = 64'd0;

  logic [27:0] download_address [0:DOWNLOAD_FIFO_DEPTH-1];
  logic [63:0] download_data [0:DOWNLOAD_FIFO_DEPTH-1];
  logic download_is_boot [0:DOWNLOAD_FIFO_DEPTH-1];
  logic [47:0] download_assembly_data = 48'd0;
  logic [3:0] download_write_pointer = 4'd0;
  logic [3:0] download_read_pointer = 4'd0;
  logic [4:0] download_count = 5'd0;
  logic boot_seen = 1'b0;
  logic download_inflight = 1'b0;

  // DCS sound ROM read state (servicing ki_dcs_audio directly from SDRAM)
  logic [18:0] dcs_rom_req_addr = 19'd0;
  logic dcs_rom_inflight = 1'b0;
  logic dcs_rom_request_seen_level = 1'b0;
  logic dcs_read_beat = 1'b0;

  // Framebuffer scanout read state (servicing ki_framebuffer directly from SDRAM)
  logic vid_inflight = 1'b0;
  logic vid_beat = 1'b0;
  logic [31:0] vid_read_buffer = 32'd0;

  // Combined MRA ROM image:
  //
  //   000000-07FFFF  R4600 boot ROM
  //   080000-0FFFFF  U10
  //   100000-17FFFF  U11
  //   180000-1FFFFF  U12
  //   200000-27FFFF  U13
  //   280000-2FFFFF  U33
  //   300000-37FFFF  U34
  //   380000-3FFFFF  U35
  //   400000-47FFFF  U36
  //
  // Index 1 is therefore one 0x480000-byte ROM image.

  localparam logic [26:0] BOOT_DOWNLOAD_BYTES = 27'h0080000;
  localparam logic [26:0] ROM_DOWNLOAD_BYTES  = 27'h0480000;

  wire rom_download =
      ioctl_download &&
      (ioctl_index == 16'h0001) &&
      (ioctl_addr < ROM_DOWNLOAD_BYTES);

  wire boot_download =
      rom_download &&
      (ioctl_addr < BOOT_DOWNLOAD_BYTES);

  // There is deliberately no sound_download wire: incoming_download_address
  // selects on boot_download, so "not boot" IS the sound case.
  wire [26:0] sound_download_address =
      ioctl_addr - BOOT_DOWNLOAD_BYTES;

  wire [27:0] incoming_download_address =
      boot_download ?
          (STORE_BOOT + ioctl_addr) :
          (STORE_DCS + sound_download_address);

  wire download_accept = rom_download && ioctl_wr && !ioctl_wait;
  wire download_push =
      download_accept && (incoming_download_address[2:1] == 2'd3);
  // A read finishes on its last beat (SDRAM_READ_WAIT), a clock before the
  // adapter raises sdram_done for it. That done is then owed: it belongs to a
  // transaction already over, and no wait state may take it for its own.
  logic done_owed = 1'b0;
  wire  sdram_done_now = sdram_done && !done_owed;

  // The caches' qword. From SDRAM it is not registered: it is complete on the
  // clock its second half arrives, and goes out on that clock. The boot
  // cache, the boot ROM line and the framebuffer still drive it from
  // registers.
  //
  // A whole line from SDRAM - sixteen words, 32-byte aligned, so one burst
  // the adapter streams two words a clock with no gap - raises cpu_done on
  // the edge that takes its one-but-last beat. Its last half-beat is then on
  // the wire during cpu_done's own clock (fill_tail), and the last qword goes
  // out beside cpu_done: the relation a registered last qword had with
  // cpu_done, a clock sooner.
  logic [63:0] cpu_cache_data_q = 64'd0;
  logic        cpu_cache_data_ready_q = 1'b0;
  logic        line_read = 1'b0;
  logic        fill_tail = 1'b0;
  wire         fill_pass = sdram_data_valid && operation_req64 &&
                           (read_word_index == 2'd2) &&
                           ((state == SDRAM_READ_WAIT) || fill_tail);
  assign cpu_cache_data       = fill_pass ? read_buffer_next : cpu_cache_data_q;
  assign cpu_cache_data_ready = fill_pass || cpu_cache_data_ready_q;

  // One burst covers the whole 64-bit word, so completion is simply done.
  wire download_sdram_pop =
      download_inflight &&
      (state == DOWNLOAD_SDRAM_WRITE_WAIT) &&
      sdram_done_now;
  wire download_pop = download_sdram_pop;

  wire have_cpu = cpu_pending || cpu_request;
  // V249: while ki_bg_accel's panorama copy runs beside the CPU, any CPU
  // access to a framebuffer row it has not finished - a fill, a dirty line
  // written back, a store - waits for it. Held this way it is not starved
  // (cpu_starved is built on cpu_turn), so scanout keeps its turn.
  wire fence_hold;
  // A CPU request IDLE may start now. Every decision below that would start
  // one uses this, so a held request looks to them like no request at all.
  wire cpu_turn = have_cpu && !cpu_hold && !fence_hold;

  // ---------------------------------------------------------------- CPU starvation guard
  //
  // IDLE serves download, then video, then the DCS ROM, then the CPU - and
  // until now nothing bounded the first two. A CPU request could therefore be
  // postponed for as long as scanout and the sound board kept asking, with no
  // liveness guarantee at all.
  //
  // That is not hypothetical: on the first Pocket run of v1.1.0 the boot ROM
  // hung on its first data-cache line fill (`lw zero,0(v0)` at 0xBFC003FC,
  // v0 = 0x80000000), with the CPU stalled and video plus DCS traffic live.
  // The fill is the first SDRAM read that core ever issues - every earlier
  // access was answered from the boot cache - so it is also the first time an
  // unbounded low-priority wait could be entered at all.
  //
  // So: a CPU request that has waited 64 clk_core cycles (cpu_wait[6]) wins
  // the IDLE arbitration outright. The guard removes only the video and DCS
  // terms - the two that can repeat indefinitely. Download, the write-back
  // flush, the framebuffer line write and the gathered-store flush all still
  // go first: those are finite, and a flush in particular must not be
  // interleaved with a CPU read it would then be unable to order.
  //
  // 64 cycles is ~1.28 us at 50 MHz, chosen to be far longer than the ~28
  // cycles of scanout interference measured on this path
  // (tests/sim/tb_cpu_line_fills.sv), so the guard is invisible in normal
  // operation and only fires on a genuinely repeating requester.
  logic [6:0] cpu_wait = 7'd0;      // saturating cycles the CPU has had a request waiting
  // V232: the CPU now outranks scanout and the DCS ROM after 4 cycles, not
  // 64. Scanout has ~3,200 clk_core cycles per line for its 20 bursts and
  // the DCS PCM FIFO holds ~65 ms, so neither needs the CPU to wait; V231's
  // census still puts ~0620 x 256 cycles of each fight frame in D-cache
  // stall. cpu_wait resets once the CPU is served, so video and DCS still
  // get the bridge between CPU requests.
  //
  // V243: not while the CPU's request is the background stub's WAIT load.
  // That load is answered only when ki_bg_accel finishes (~40 % of a fight
  // frame), so it aged past the guard at once and locked scanout and the DCS
  // ROM out for the whole run: the top ~120 lines of every frame came out
  // black, sprites included. Assigned below bg_mmio_wait_stall.
  wire        cpu_starved;

  // Debug: what the bridge last did for the CPU port, and the worst it ever
  // made the CPU wait. See the port's comment for the bit layout.
  logic [4:0]  dbg_state_live    = 5'd0;
  logic [15:0] dbg_age           = 16'd0;   // this request's age, saturating
  logic [15:0] dbg_age_max       = 16'd0;   // worst since reset, saturating
  logic [7:0]  dbg_starve_win    = 8'd0;    // saturating count of starved CPU admissions

  // V181 read-path counters. Their own always_ff, reset by `reset` alone: the
  // state machine's reset is conditional on the loader being quiet, and a
  // diagnostic that survives a loader reset is worse than none.
  logic [7:0]  dbg_rd_cnt        = 8'd0;
  logic [7:0]  dbg_beat_cnt      = 8'd0;
  logic [7:0]  dbg_done_cnt      = 8'd0;
  logic        dbg_rd_done_seen  = 1'b0;
  logic        dbg_rd_wait_d     = 1'b0;    // state was SDRAM_READ_WAIT last cycle
  // One-cycle pulse from the state machine's IDLE CPU branch: this cycle the
  // CPU was admitted while starved. A pulse rather than a second driver for
  // dbg_starve_win, which belongs to one always_ff.
  logic        starve_evt        = 1'b0;

  always_ff @(posedge clk) begin
    dbg_state_live <= state[4:0];

    if (reset) begin
      cpu_wait       <= 7'd0;
      dbg_age        <= 16'd0;
      dbg_age_max    <= 16'd0;
      dbg_starve_win <= 8'd0;
    end else begin
      // How long the CPU has had a request waiting for this bridge to serve it.
      // Cleared the moment there is nothing to serve, or the answer goes out;
      // saturating, because it only exists to reach the guard's threshold and
      // to be readable afterwards.
      if (!have_cpu || cpu_done) begin
        cpu_wait <= 7'd0;
      end else if (cpu_wait != 7'h7F) begin
        cpu_wait <= cpu_wait + 7'd1;
      end

      // The live age, and the worst it has ever been. dbg_age_max is the value
      // the status page shows: a photograph taken after a hang still reads the
      // age the request had reached, which the live age alone would not give
      // once the request is answered or dropped.
      if ((cpu_request && !cpu_pending) || cpu_done) begin
        dbg_age <= 16'd0;
      end else if (have_cpu && dbg_age != 16'hFFFF) begin
        dbg_age <= dbg_age + 16'd1;
      end

      if (starve_evt && dbg_starve_win != 8'hFF) begin
        dbg_starve_win <= dbg_starve_win + 8'd1;
      end

      if (dbg_age > dbg_age_max) begin
        dbg_age_max <= dbg_age;
      end
    end
  end

  // See the perf_* ports. perf_frame is already in this clock domain, so the
  // edge detect is only to tolerate a multi-cycle strobe.
  logic [23:0] perf_out_cnt   = 24'd0;
  logic [23:0] perf_burst_cnt = 24'd0;
  logic  [1:0] perf_frame_d   = 2'd0;
  always_ff @(posedge clk) begin
    perf_frame_d <= {perf_frame_d[0], perf_frame};
    if (reset) begin
      perf_out_cnt         <= 24'd0;
      perf_burst_cnt       <= 24'd0;
      perf_cpu_outstanding <= 16'd0;
      perf_cpu_burst       <= 16'd0;
    end else if (perf_frame_d[0] && !perf_frame_d[1]) begin
      perf_cpu_outstanding <= perf_out_cnt[23:8];
      perf_cpu_burst       <= perf_burst_cnt[23:8];
      perf_out_cnt         <= 24'd0;
      perf_burst_cnt       <= 24'd0;
    end else begin
      if (have_cpu && perf_out_cnt != 24'hFFFFFF)
        perf_out_cnt <= perf_out_cnt + 24'd1;
      if ((state == SDRAM_READ_ISSUE || state == SDRAM_READ_WAIT) &&
          perf_burst_cnt != 24'hFFFFFF)
        perf_burst_cnt <= perf_burst_cnt + 24'd1;
    end
  end
  wire active_rnw = cpu_pending ? pending_rnw : cpu_rnw;
  wire [31:0] active_address =
      cpu_pending ? pending_address : cpu_address;
  wire active_req64 = cpu_pending ? pending_req64 : cpu_req64;
  wire [2:0] active_size = cpu_pending ? pending_size : cpu_size;
  wire [7:0] active_write_mask =
      cpu_pending ? pending_write_mask : cpu_write_mask;
  wire [63:0] active_data_write =
      cpu_pending ? pending_data_write : cpu_data_write;
  wire active_line_write = cpu_pending ? pending_line_write : cpu_line_write;
  wire active_line_ra = cpu_pending ? pending_line_ra : cpu_line_ra;
  wire [255:0] active_line_data =
      cpu_pending ? pending_line_data : cpu_line_data;
  wire  [31:0] active_line_bytes =
      cpu_pending ? pending_line_bytes : cpu_line_bytes;
  // Effective per-byte enables for a CPU line write-back: qword k is enabled
  // only when active_write_mask[k] is set, and within it only the bytes
  // marked in active_line_bytes[k*8 +: 8].
  wire  [31:0] active_line_be = {
    {8{active_write_mask[3]}} & active_line_bytes[31:24],
    {8{active_write_mask[2]}} & active_line_bytes[23:16],
    {8{active_write_mask[1]}} & active_line_bytes[15:8],
    {8{active_write_mask[0]}} & active_line_bytes[7:0]
  };

  wire io_selected =
      ((active_address >= KI_IO_BASE) &&
       (active_address <= KI_IO_LAST)) ||
      ((active_address >= KI_ATA_CS0_BASE) &&
       (active_address <= KI_ATA_CS0_LAST)) ||
      ((active_address >= KI_ATA_CS1_ADDR) &&
       (active_address <= (KI_ATA_CS1_ADDR + 3)));

  wire [27:0] active_storage_address =
      storage_address(active_address);

  // ---- KI1 background hardware accelerator (ki_bg_accel) -----------------
  // MMIO window at 0x1000_0200 .. 0x1000_023F (uncached KSEG1 0xB000_0200).
  // Automatically activates its 32-instruction I-cache overlay at 0x0803_0BA0
  // .. 0x0803_0C1F once the KI1 v1.5D signature (0x27bdfff8 at 0x0803_0B9C)
  // is observed during the I-cache fill of line 0x0803_0B80.
  logic        bg_mmio_wr    = 1'b0;
  wire   [3:0] bg_mmio_addr  = active_address[5:2];
  wire  [31:0] bg_mmio_wdata = active_data_write[31:0];
  wire  [31:0] bg_mmio_rdata;
  wire         bg_busy;
  wire         bg_fence_on;
  wire  [31:0] bg_fence_lo;
  wire  [31:0] bg_fence_hi;
  // V250: the write is to the triangle queue's window, 0x1000_0240..027F.
  wire         bg_mmio_tri   = active_address[6];
  wire         bg_tri_active;
  wire         bg_tri_full;
  wire         bg_mem_req;
  wire         bg_mem_wr;
  wire  [24:0] bg_mem_word_addr;
  wire   [4:0] bg_mem_burst;
  wire [255:0] bg_mem_wdata;
  wire  [31:0] bg_mem_wbe;
  logic        bg_mem_ready  = 1'b0;
  wire         bg_mem_rvalid = (state == BG_SDRAM_WAIT) && sdram_data_valid;
  wire         bg_mem_done   = (state == BG_SDRAM_WAIT) && sdram_done_now;

  ki_bg_accel u_bg_accel (
    .clk           (clk),
    .reset         (reset),
    .mmio_wr       (bg_mmio_wr),
    .mmio_tri      (bg_mmio_tri),
    .mmio_addr     (bg_mmio_addr),
    .mmio_wdata    (bg_mmio_wdata),
    .mmio_rdata    (bg_mmio_rdata),
    .busy          (bg_busy),
    .fence_on      (bg_fence_on),
    .fence_lo      (bg_fence_lo),
    .fence_hi      (bg_fence_hi),
    .tri_active    (bg_tri_active),
    .tri_full      (bg_tri_full),
    .dbg_params    (perf_bg_params),
    .mem_req       (bg_mem_req),
    .mem_wr        (bg_mem_wr),
    .mem_word_addr (bg_mem_word_addr),
    .mem_burst     (bg_mem_burst),
    .mem_wdata     (bg_mem_wdata),
    .mem_wbe       (bg_mem_wbe),
    .mem_ready     (bg_mem_ready),
    .mem_rdata     (sdram_read_data),
    .mem_rvalid    (bg_mem_rvalid),
    .mem_done      (bg_mem_done)
  );

  // perf_bg (V241). perf_flip changes level at every page flip.
  logic        pbg_flip_d = 1'b0;
  logic        pbg_busy_d = 1'b0;
  logic [23:0] pbg_busy   = 24'd0;
  logic [23:0] pbg_mem    = 24'd0;
  logic [15:0] pbg_go     = 16'd0;
  logic [15:0] pbg_wb     = 16'd0;
  logic [23:0] pbg_cy     = 24'd0;
  logic [23:0] pbg_bw     = 24'd0;
  always_ff @(posedge clk) begin
    pbg_flip_d <= perf_flip;
    pbg_busy_d <= bg_busy;
    if (reset) begin
      pbg_busy <= 24'd0;
      pbg_mem  <= 24'd0;
      pbg_go   <= 16'd0;
      pbg_wb   <= 16'd0;
      pbg_cy   <= 24'd0;
      pbg_bw   <= 24'd0;
      perf_bg  <= 96'd0;
    end else if (perf_flip != pbg_flip_d) begin
      perf_bg  <= {pbg_bw[23:8], pbg_cy[23:8],
                   pbg_wb, pbg_go, pbg_mem[23:8], pbg_busy[23:8]};
      pbg_cy   <= 24'd0;
      pbg_bw   <= 24'd0;
      pbg_busy <= 24'd0;
      pbg_mem  <= 24'd0;
      pbg_go   <= 16'd0;
      pbg_wb   <= 16'd0;
    end else begin
      if (bg_busy && pbg_busy != 24'hFFFFFF)
        pbg_busy <= pbg_busy + 24'd1;
      if ((bg_mem_req || state == BG_SDRAM_WAIT) && pbg_mem != 24'hFFFFFF)
        pbg_mem <= pbg_mem + 24'd1;
      if (bg_busy && !pbg_busy_d && pbg_go != 16'hFFFF)
        pbg_go <= pbg_go + 16'd1;
      if (cpu_request && cpu_line_write && pbg_wb != 16'hFFFF)
        pbg_wb <= pbg_wb + 16'd1;
      if (pbg_cy != 24'hFFFFFF)
        pbg_cy <= pbg_cy + 24'd1;
      // V249: BW also counts a CPU access held by the panorama copy's fence.
      if (((cpu_pending && bg_mmio_wait_stall) || (have_cpu && fence_hold)) &&
          pbg_bw != 24'hFFFFFF)
        pbg_bw <= pbg_bw + 24'd1;
    end
  end

  logic       ki1_bg_sig_ok = 1'b0;
  logic [1:0] bg_stub_line  = 2'd0; // 0..3 for 0x0803_0BA0..0x0803_0C00
  logic [1:0] bg_stub_beat  = 2'd0; // 0..3 qword within 32-byte line

  // The framebuffer pages are below 0x80000, so 19 bits compare them; an
  // address with anything set above is outside the fence.
  // V250: while triangles are queued or drawn, every CPU access to either
  // framebuffer page waits, and so does KI1's page flip (vram_control,
  // 0x1000_0080): a page is not shown before the engine is done with it.
  wire fence_fb   = (active_address[31:19] == 13'd0) &&
                    (active_address[18:0] >= 19'h3_0000) && (active_address[18:0] < 19'h7_d800);
  wire fence_flip = !active_rnw && (active_address == 32'h1000_0080) && (bg_busy || bg_tri_active);
  assign fence_hold = (bg_fence_on && (active_address[31:19] == 13'd0) &&
                       (active_address[18:0] >= bg_fence_lo[18:0]) &&
                       (active_address[18:0] <  bg_fence_hi[18:0])) ||
                      (bg_tri_active && fence_fb) || fence_flip;

  // V249: KI1's sky copy (0x88018C98) handed to ki_bg_accel's panorama mode.
  // Its two copy loops are replaced in the instruction cache by code that
  // flushes the D-cache, writes the loop's live registers to the MMIO window
  // and starts the copy without waiting; the routine's own clipping and wrap
  // arithmetic still run. Eight lines are served whole, the game's words
  // around the patches included (tools: the words are the v1.5D program's):
  //   0x0801_8D60..0x0801_8DDF  no-wrap loop  (patched 8D78..8DC4)
  //   0x0801_8E20..0x0801_8E9F  wrap loops    (patched 8E3C..8E88)
  // Armed when line 8D60 arrives from SDRAM with the game's `or a0,t2,zero`
  // at 8D78, disarmed by any CPU store into either range.
  logic       pano_sig_ok = 1'b0;
  logic       stub_pano   = 1'b0;   // BG_STUB_RETURN serves the pano ROM
  logic [2:0] pano_line   = 3'd0;
  wire pano_in_d = (active_address >= 32'h0801_8d60) && (active_address <= 32'h0801_8ddf);
  wire pano_in_e = (active_address >= 32'h0801_8e20) && (active_address <= 32'h0801_8e9f);
  wire pano_stub_hit = pano_sig_ok && active_rnw && active_req64 &&
                       (active_size == 3'd4) && (pano_in_d || pano_in_e);

  function automatic logic [63:0] pano_stub_qword(input logic [4:0] idx);
    case (idx)
      5'd0: pano_stub_qword = 64'h00063040_24c6fec0;
      5'd1: pano_stub_qword = 64'h00004012_240a0014;
      5'd2: pano_stub_qword = 64'h00681821_00084040;
      5'd3: pano_stub_qword = 64'h8d040224_3c08b000;
      5'd4: pano_stub_qword = 64'h00002025_bc1d0000;
      5'd5: pano_stub_qword = 64'h00000000_00000000;
      5'd6: pano_stub_qword = 64'h00000000_00000000;
      5'd7: pano_stub_qword = 64'had030200_240b0050;
      5'd8: pano_stub_qword = 64'had0b0228_ad030208;
      5'd9: pano_stub_qword = 64'had060210_ad00022c;
      5'd10: pano_stub_qword = 64'had070214_ad020218;
      5'd11: pano_stub_qword = 64'had00023c_0a006372;
      5'd12: pano_stub_qword = 64'h00000000_00000000;
      5'd13: pano_stub_qword = 64'h8faa0004_8fbf0000;
      5'd14: pano_stub_qword = 64'h8fac000c_8fab0008;
      5'd15: pano_stub_qword = 64'h27bd0010_03e00008;
      5'd16: pano_stub_qword = 64'h00052840_00a09025;
      5'd17: pano_stub_qword = 64'h000c6040_000b5840;
      5'd18: pano_stub_qword = 64'h1140001b_00832021;
      5'd19: pano_stub_qword = 64'h3c08b000_00a32821;
      5'd20: pano_stub_qword = 64'hbc1d0000_8d060224;
      5'd21: pano_stub_qword = 64'h3c0e8000_00003025;
      5'd22: pano_stub_qword = 64'h00000000_35ce4000;
      5'd23: pano_stub_qword = 64'had040200_00000000;
      5'd24: pano_stub_qword = 64'had090228_ad050208;
      5'd25: pano_stub_qword = 64'had0b0210_ad0a022c;
      5'd26: pano_stub_qword = 64'had070214_ad020218;
      5'd27: pano_stub_qword = 64'had0c023c_0a0063a3;
      5'd28: pano_stub_qword = 64'h00000000_00000000;
      5'd29: pano_stub_qword = 64'h8fbf0000_00000000;
      5'd30: pano_stub_qword = 64'h8fab0008_8faa0004;
      5'd31: pano_stub_qword = 64'h03e00008_8fac000c;
      default: pano_stub_qword = 64'd0;
    endcase
  endfunction

  // 0x1000_0200..023F the registers, 0x1000_0240..027F (V250) the triangle
  // queue. A queue write waits while the queue is full; a register write
  // while triangles are queued or drawn, which the engine would not take.
  // V250: KI1's floor span routines (0x8801C740, 0x8801C820) handed to
  // ki_bg_accel's triangle queue. The first line of each is served with two
  // instructions that jump to the stub (tools/gen_floor_stub.py) at
  // 0x8FFF_F000 with the direction in t5; the stub's own lines are served
  // there always (nothing else lives at 0x0FFF_F000). Each entry line arms
  // when it arrives from SDRAM with the game's `slti at,a3,240` second, and
  // both disarm on any CPU store into 0x0801_C740..0x0801_C8FF.
  logic       floor_ok0 = 1'b0, floor_ok1 = 1'b0;
  logic [1:0] stub_floor = 2'd0;     // BG_STUB_RETURN serves 1: an entry line, 2: the stub
  logic       floor_dir  = 1'b0;
  logic [2:0] floor_line = 3'd0;
  wire floor_fill = active_rnw && active_req64 && (active_size == 3'd4);
  wire floor_e0   = floor_ok0 && (active_address[31:5] == 27'h040_0e3a);   // 0x0801_C740
  wire floor_e1   = floor_ok1 && (active_address[31:5] == 27'h040_0e41);   // 0x0801_C820
  wire floor_st   = (active_address[31:8] == 24'h0F_FFF0);
  wire floor_hit  = floor_fill && (floor_e0 || floor_e1 || floor_st);
// tools/gen_floor_stub.py: 48 instructions, 6 lines at 0x8ffff000
  function automatic logic [63:0] floor_entry_qword(input logic dir, input logic [1:0] beat);
    case ({dir, beat})
      3'd0: floor_entry_qword = 64'h340d0000_0bfffc00;
      3'd1: floor_entry_qword = 64'hafbf0000_14200002;
      3'd2: floor_entry_qword = 64'h24e70001_240700ef;
      3'd3: floor_entry_qword = 64'h1020002c_00a7082a;
      3'd4: floor_entry_qword = 64'h340d0001_0bfffc00;
      3'd5: floor_entry_qword = 64'hafbf0000_14200002;
      3'd6: floor_entry_qword = 64'h24e70001_240700ef;
      3'd7: floor_entry_qword = 64'h1020002c_00a7082a;
      default: floor_entry_qword = 64'd0;
    endcase
  endfunction
  function automatic logic [63:0] floor_stub_qword(input logic [4:0] idx);
    case (idx)
      5'd0: floor_stub_qword = 64'h14200002_28e100f0;
      5'd1: floor_stub_qword = 64'h240700ef_00000000;
      5'd2: floor_stub_qword = 64'h00e57023_24e70001;
      5'd3: floor_stub_qword = 64'h00000000_19c00027;
      5'd4: floor_stub_qword = 64'hbf99ffe0_bf99ffc0;
      5'd5: floor_stub_qword = 64'hbf990020_bf990000;
      5'd6: floor_stub_qword = 64'hbf990060_bf990040;
      5'd7: floor_stub_qword = 64'hbf9900a0_bf990080;
      5'd8: floor_stub_qword = 64'h3c14b000_bc1d0000;
      5'd9: floor_stub_qword = 64'hae840240_010e0018;
      5'd10: floor_stub_qword = 64'hae880248_ae860244;
      5'd11: floor_stub_qword = 64'hae910250_ae89024c;
      5'd12: floor_stub_qword = 64'hae930258_ae920254;
      5'd13: floor_stub_qword = 64'hae830260_ae9c025c;
      5'd14: floor_stub_qword = 64'hae8e0268_ae850264;
      5'd15: floor_stub_qword = 64'h0000a812_ae8d027c;
      5'd16: floor_stub_qword = 64'h00952021_000eb240;
      5'd17: floor_stub_qword = 64'h00761821_012e0018;
      5'd18: floor_stub_qword = 64'h00761821_000eb1c0;
      5'd19: floor_stub_qword = 64'h00e02825_0000a812;
      5'd20: floor_stub_qword = 64'h022e0018_00d53021;
      5'd21: floor_stub_qword = 64'h00000000_00000000;
      5'd22: floor_stub_qword = 64'h02759821_0000a812;
      5'd23: floor_stub_qword = 64'h00000000_03e00008;
      default: floor_stub_qword = 64'd0;
    endcase
  endfunction

  wire bg_mmio_selected = (active_address[31:7] == 25'h020_0004);
  wire bg_mmio_wait_stall = bg_mmio_selected && active_rnw &&
                            (active_address[6:2] == 5'h09) && bg_busy;
  wire bg_mmio_wr_stall = bg_mmio_selected && !active_rnw &&
                          (bg_mmio_tri ? bg_tri_full : bg_tri_active);
  assign cpu_starved = cpu_turn && cpu_wait[2] && !bg_mmio_wait_stall && !bg_mmio_wr_stall;
  wire bg_stub_hit = ki1_bg_sig_ok && active_rnw && active_req64 &&
                     (active_size == 3'd4) &&
                     (active_address >= 32'h0803_0ba0) &&
                     (active_address <= 32'h0803_0c1f);

  function automatic logic [63:0] bg_stub_qword(input logic [3:0] idx);
    case (idx)
      4'd0:  bg_stub_qword = 64'h34090200_3c088000; // lui $t0,0x8000; ori $t1,$0,512 (16KB D$)
      4'd1:  bg_stub_qword = 64'h2529ffff_bd010000; // cache 0x01,0($t0); addiu $t1,$t1,-1
      4'd2:  bg_stub_qword = 64'h25080020_1520fffd; // bne $t1,$0,-3; addiu $t0,$t0,32
      4'd3:  bg_stub_qword = 64'h44090000_3c08b000; // lui $t0,0xB000; mfc1 $t1,$f0
      4'd4:  bg_stub_qword = 64'h44090800_ad090200; // sw $t1,0x200($t0); mfc1 $t1,$f1
      4'd5:  bg_stub_qword = 64'h44091000_ad090204; // sw $t1,0x204($t0); mfc1 $t1,$f2
      4'd6:  bg_stub_qword = 64'h44092000_ad090208; // sw $t1,0x208($t0); mfc1 $t1,$f4
      4'd7:  bg_stub_qword = 64'h44092800_ad09020c; // sw $t1,0x20c($t0); mfc1 $t1,$f5
      4'd8:  bg_stub_qword = 64'had170214_ad090210; // sw $t1,0x210($t0); sw $r23,0x214($t0)
      4'd9:  bg_stub_qword = 64'had1b021c_ad1a0218; // sw $r26,0x218($t0); sw $r27,0x21c($t0)
      4'd10: bg_stub_qword = 64'had080224_ad020220; // sw $r2,0x220($t0); sw $t0,0x224($t0) (GO)
      4'd11: bg_stub_qword = 64'h8d090200_8d090224; // lw $t1,0x224($t0) (WAIT); lw $t1,0x200($t0)
      4'd12: bg_stub_qword = 64'h8d090204_44890000; // mtc1 $t1,$f0; lw $t1,0x204($t0)
      4'd13: bg_stub_qword = 64'h8d170214_44890800; // mtc1 $t1,$f1; lw $r23,0x214($t0)
      4'd14: bg_stub_qword = 64'h03e00008_4404a000; // mfc1 $r4,$f20; jr $ra
      4'd15: bg_stub_qword = 64'h00000000_27bd0008; // addiu $sp,$sp,8; nop
      default: bg_stub_qword = 64'd0;
    endcase
  endfunction

  // ---- dirty-line write gather -------------------------------------------
  // A 32-byte dirty line reaches the bridge as four consecutive full-mask
  // 64-bit writes. Issued separately they cost four lots of the
  // per-transaction overhead. Gathering them into one 16-word burst pays it
  // once.
  //
  // Writes are acknowledged as soon as they are absorbed, so correctness
  // rests on one rule: every OTHER requester flushes the buffer before it is
  // served, reads included. The one path that does not go through here is the
  // BIST, which drives the adapter's aux port directly - it runs as a
  // diagnostic, never alongside CPU traffic.
  //
  // Set to 0 to disable gathering without removing it (the eligibility test
  // folds to a constant), which is the first thing to try if hardware
  // misbehaves.
  localparam logic WB_GATHER = 1'b0;

  logic   [2:0] wb_count = 3'd0;     // 64-bit chunks held, 0..4
  logic  [24:0] wb_addr = 25'd0;     // word address of the first chunk
  logic [255:0] wb_data = 256'd0;
  logic  [31:0] wb_be = 32'd0;
  // Cycles since the last chunk landed. A lone store is not part of a line,
  // so it must not sit here indefinitely: bit 5 flushes it after 32 cycles,
  // which is far longer than the gap between a writeback's beats.
  logic   [5:0] wb_idle = 6'd0;
  // When LINE_DQM=0 (MiSTer, where the board ignores DQM), a line write with
  // some qwords left out goes out as one full-enable 4-word burst per qword it
  // holds, never as a 16-word burst with words masked off. When LINE_DQM=1
  // (Pocket, where DQM is wired), wb_split stays clear and one 16-word burst
  // carries wb_be onto DQM.
  logic         wb_split = 1'b0;
  logic   [3:0] wb_qmask = 4'd0;     // qwords still to write in split mode

  wire [2:0] active_read_beats =
      (active_size == 3'd0) ? 3'd1 : active_size;
  wire active_boot_cache_read =
      active_rnw && is_boot_address(active_address) &&
      (active_address[18:13] == 6'b000000) &&
      (!active_req64 || (active_address[12:0] <= 13'h1fe0));

  // 16-bit words a CPU read owes in total: four per 64-bit beat, so a 32-byte
  // cache line (four beats) is sixteen words issued as one burst instead of
  // sixteen round trips. mem_size is only ever 1 or 4 (rtl/cpu/cpu.vhd); the
  // clamp makes a wider size degrade to a short read rather than an
  // out-of-range burst.
  wire [4:0] active_read_words =
      !active_req64                ? 5'd2 :
      (active_read_beats >= 3'd4)  ? SDRAM_MAX_BURST :
                                     {1'b0, active_read_beats[1:0], 2'b00};

  // The word address this operation would start at, matching what IDLE loads
  // into memory_word_address.
  wire [24:0] active_word_address = active_req64 ?
      {active_storage_address[25:3], 2'b00} :
      {active_storage_address[25:2], 1'b0};


  // Only short boot-ROM reads use the line buffer. A 32-bit read is two words
  // on a 2-word boundary and a 64-bit read is four on a 4-word boundary, so
  // both sit wholly inside one 16-word line. A 32-byte cache-line fill is only
  // 4-word aligned and could straddle two lines, so it keeps the direct path -
  // and it is already one burst, so it has nothing to gain here.
  wire active_rom_line_eligible =
      active_rnw && is_boot_address(active_address) &&
      !active_boot_cache_read &&
      (active_read_words <= 5'd4) &&
      (({1'b0, active_word_address[3:0]} + active_read_words) <= 6'd16);
  wire rom_line_hit =
      rom_line_valid && (active_word_address[24:4] == rom_line_tag);

  // Words this operation still owes after the beat currently on the wire.
  wire [4:0] read_words_left_next = sdram_data_valid ?
      (read_words_remaining - 5'd2) : read_words_remaining;

  // Longest burst that starts at memory_word_address, stays inside its row and
  // does not overrun what the operation still needs.
  wire [9:0] row_words_left =
      SDRAM_ROW_WORDS[9:0] - {1'b0, memory_word_address[8:0]};
  wire [4:0] burst_cap = (row_words_left >= {5'd0, SDRAM_MAX_BURST}) ?
      SDRAM_MAX_BURST : row_words_left[4:0];
  wire [4:0] next_burst = (read_words_remaining > burst_cap) ?
      burst_cap : read_words_remaining;
  // The same for a read IDLE is accepting now, from the request's own address
  // and length rather than the registers it is about to load, so the read
  // goes out on this clock instead of from SDRAM_READ_ISSUE on the next.
  wire [24:0] active_first_word = active_req64 ?
      {active_storage_address[25:3], 2'b00} :
      {active_storage_address[25:2], 1'b0};
  wire [9:0] active_row_words_left =
      SDRAM_ROW_WORDS[9:0] - {1'b0, active_first_word[8:0]};
  wire [4:0] active_burst_cap =
      (active_row_words_left >= {5'd0, SDRAM_MAX_BURST}) ?
      SDRAM_MAX_BURST : active_row_words_left[4:0];
  wire [4:0] active_first_burst = (active_read_words > active_burst_cap) ?
      active_burst_cap : active_read_words;


  // ------------------------------------------------------------------
  // Authoritative framebuffer pages in on-chip memory.
  //
  // Scanout and the CPU would otherwise share one SDRAM port. There is no need
  // to share, so scanout gets its own port.
  //
  // Both framebuffer pages live in low RAM, page 0 at 0x30000 and page 1 at
  // 0x58000, 320x240x2 = 150 KiB each. They are compacted into 38400 64-bit
  // words. The holes 0x55800-0x57fff and 0x7d800-0x7ffff remain SDRAM.
  //
  // This memory is authoritative for those exact pages. CPU reads, CPU writes
  // and scanout are all served from here, so there is exactly one copy and no
  // coherency question. The CPU-visible memory map does not change.
  //
  // A write-through mirror would only remove scanout READS from SDRAM. It
  // would leave the heavier traffic - the 153,600-byte blit the game runs every
  // frame - still paying a full SDRAM activate/write/precharge per store.
  // Owning the window outright makes each of those stores a single cycle.
  //
  // Nothing else writes this range: the ioctl download only touches the boot
  // and DCS regions, and the CPU is the sole writer of low RAM.
  // Two exact 320x240x16 buffers. The two 10 KiB holes remain low SDRAM.
`ifdef KI_FB_OFFCHIP
  // Pocket port: the framebuffer lives in the 64 MB DRAM, not in M10K.
  // Two 320x240x16 pages are 2,457,600 bits -- 69% of the core's block RAM and
  // 113% of the device with everything else. See docs/REENGINEERING.md.
  // PLACEHOLDER (measurement-grade): the storage is removed so the rest of the
  // system can be sized. A correct implementation must serve fb_q/fb_vq from
  // SDRAM; until it does, framebuffer reads return zero and the picture is
  // blank. This is recorded as the remaining work, not presented as a port.
  localparam integer FB_BUFFER_WORDS = 320;
  localparam integer FB_WORDS = 640;
`else
  localparam integer FB_BUFFER_WORDS = 19200;
  localparam integer FB_WORDS = 38400;
`endif
  localparam logic [31:0] FB0_LOW  = KI_FB0_LOW;
  localparam logic [31:0] FB0_HIGH = KI_FB0_HIGH;
  localparam logic [31:0] FB1_LOW  = KI_FB1_LOW;
  localparam logic [31:0] FB1_HIGH = KI_FB1_HIGH;

  wire  [63:0] fb_q;
  wire  [63:0] fb_vq;
  logic [15:0] fb_addr = 16'd0;                 // port A address, read or write
  logic [63:0] fb_wdata;
  logic  [7:0] fb_wbe;
  logic        fb_we;

  // Storage byte address to compact framebuffer word index. Low RAM maps 1:1
  // (STORE_LOW is zero), so the CPU physical address is the storage address.
  function automatic logic [15:0] fb_index(input logic [31:0] byte_address);
    if (byte_address >= FB1_LOW)
      return FB_BUFFER_WORDS + ((byte_address - FB1_LOW) >> 3);
    return (byte_address - FB0_LOW) >> 3;
  endfunction

  // A 32-byte cache-line read is four 64-bit words; a 64-bit or 32-bit access
  // is one. fb_stream: this read takes a word a cycle (FB_READ_ISSUE).
  logic [2:0] fb_qwords_left = 3'd0;
  // A line read starts at the qword its address names and goes on in the
  // R4600's sub-block order, that qword XOR the count: fb_rd_line is the
  // line's first qword, fb_rd_start the one asked for, fb_rd_k the count. A
  // line address names qword 0, and the order is then the plain one.
  logic [15:0] fb_rd_line = 16'd0;
  logic [1:0]  fb_rd_start = 2'd0, fb_rd_k = 2'd0;
  logic       fb_stream = 1'b0;

  // A WHOLE-LINE write into the framebuffer: a dirty data-cache line written
  // back. KI2 draws its framebuffer through a WRITE-BACK cache on the board -
  // Config K0 = 3, every framebuffer pointer built in KSEG0, the whole D-cache
  // flushed with Index_WB_Invalid_D every frame - so with the framebuffer
  // cached, every one of its dirty lines comes back through here.
  //
  // Latched on acceptance, not read from active_*: the request is acknowledged
  // then, the CPU's next one can land in pending_* while these four writes are
  // still going, and active_* follows pending_*.
  logic [255:0] fb_line_data  = 256'd0;
  logic  [24:0] fb_line_base  = 25'd0;
  logic   [3:0] fb_line_qmask = 4'd0;
  logic  [31:0] fb_line_bytes = 32'd0;
  logic   [1:0] fb_line_k     = 2'd0;

  // Keep both framebuffer pages and scanout on a true dual-port block RAM.
  // A same-word mixed-port collision is retried below; the scanout port never
  // consumes device-specific collision data.
  wire cpu_hits_fb = ((active_address >= FB0_LOW) &&
                      (active_address < FB0_HIGH)) ||
                     ((active_address >= FB1_LOW) &&
                      (active_address < FB1_HIGH));

  // synthesis translate_off
  // Scanout reads only the framebuffer pages, and a request stays inside one:
  // its last qword is in the same page as its first. See video_words.
  wire [31:0] video_first = {4'd0, video_address};
  wire [31:0] video_last  = video_first +
      {26'd0, ((video_words == 3'd0) ? 3'd4 : video_words) - 3'd1, 3'd0};
  always @(posedge clk)
    if (!reset && video_request && !video_done)
      assert (((video_first >= FB0_LOW) && (video_last < FB0_HIGH)) ||
              ((video_first >= FB1_LOW) && (video_first < FB1_HIGH) &&
               (video_last < FB1_HIGH)))
        else $error("scanout request at %h for %0d qwords is not inside one framebuffer page",
                    video_address, (video_words == 3'd0) ? 4 : video_words);
  // synthesis translate_on

  // Explicitly instantiated, not inferred. Quartus 17.0 does not infer this
  // memory and fails silently; see the note at the top of rtl/ki_fb_ram.sv.
`ifdef KI_FB_OFFCHIP
  assign fb_q  = 64'd0;
  assign fb_vq = 64'd0;
`else
  ki_fb_ram #(.WORDS(FB_WORDS)) fb_ram (
    .clock(clk),
    .cpu_address(fb_addr),
    .cpu_data(fb_wdata),
    .cpu_byteena(fb_wbe),
    .cpu_wren(fb_we),
    .cpu_q(fb_q),
    .vid_address(fb_vaddr),
    .vid_q(fb_vq)
  );
`endif


  function automatic logic is_memory_address(
    input logic [31:0] address
  );
    return ((address >= KI_LOW_RAM_BASE) &&
            (address <= KI_LOW_RAM_LAST)) ||
           ((address >= KI_MAIN_RAM_BASE) &&
            (address <= KI_MAIN_RAM_LAST)) ||
           ((address >= KI_MAIN_RAM_ALIAS_BASE) &&
            (address <= KI_MAIN_RAM_ALIAS_LAST)) ||
           ((address >= KI_BOOT_BASE) &&
            (address <= KI_BOOT_LAST));
  endfunction

  function automatic logic is_boot_address(
    input logic [31:0] address
  );
    return (address >= KI_BOOT_BASE) &&
           (address <= KI_BOOT_LAST);
  endfunction

  // ki_board_pkg's map, which ki_fast_fill uses for the direct fill path too.
  function automatic logic [27:0] storage_address(
    input logic [31:0] address
  );
    return ki_storage_address(address);
  endfunction

  always_comb begin
    read_buffer_next = read_buffer;
    // read_word_index counts 16-BIT WORDS and steps by two, so it names the
    // position in the 64-bit word, and everything counted in words -
    // read_words_remaining, memory_word_address - is unaffected.
    case (read_word_index[1])
      1'b0: read_buffer_next[31:0]  = sdram_read_data;
      1'b1: read_buffer_next[63:32] = sdram_read_data;
    endcase

    ioctl_wait = rom_download &&
        (download_count >= DOWNLOAD_FIFO_HIGH_WATER);
  end

  // Absorbable: a full-mask 64-bit write to ordinary memory that either
  // starts a line (32-byte aligned, so the burst cannot cross a DRAM row) or
  // continues the one being held. The boot-table window is excluded so the
  // snoop in SDRAM_WRITE_WAIT still sees every store there.
  wire wb_gather_ok =
      WB_GATHER && cpu_turn && !active_rnw && !active_line_write &&
      active_req64 && (active_write_mask == 8'hff) &&
      !io_selected &&
      is_memory_address(active_address) &&
      !is_boot_address(active_address) &&
      !((active_address >= 32'h087f_f000) &&
        (active_address <= 32'h087f_ffff)) &&
      ((wb_count == 3'd0)
           ? (active_word_address[3:0] == 4'd0)
           : ((wb_count < 3'd4) &&
              (active_word_address ==
               (wb_addr + {20'd0, wb_count, 2'b00}))));

  // A whole line handed over in one request. Anything held from gathering
  // goes out first - wb_flush_needed below covers that, because a line write
  // is not wb_gather_ok.
  wire line_req =
      cpu_turn && !active_rnw && active_line_write &&
      !io_selected && !cpu_hits_fb &&
      is_memory_address(active_address) &&
      !is_boot_address(active_address);

  // The same, into the framebuffer. Handled via FB_LINE_WRITE burst to SDRAM.
  wire fb_line_req =
      cpu_turn && !active_rnw && active_line_write &&
      cpu_hits_fb;

  // Anything else that needs the bus, a full line, or a line left sitting
  // too long, forces the held chunks out first.
  wire wb_flush_needed =
      (wb_count == 3'd4) ||
      ((wb_count != 3'd0) &&
       ((download_count != 0) || wb_idle[5] ||
        (video_request && !video_done) ||
        (dcs_rom_request && !dcs_rom_ready && !dcs_rom_request_seen_level) ||
        (cpu_turn && !wb_gather_ok)));

  always_ff @(posedge clk) begin
    boot_cache_read_data <= boot_cache[boot_cache_read_address];
  end

`ifndef SYNTHESIS
  // A line write to an address the burst path cannot take would fall through
  // to the ordinary single-write path and go out as 64 bits, losing 24 of its
  // 32 bytes. The data cache only ever writes back cached memory, so this
  // cannot happen - but it would be silent if it did.
  //
  // Address-only, and deliberately NOT the active_* signals line_req uses:
  // those follow whichever request is PENDING, so an earlier framebuffer or
  // I/O request in flight would make this fire on a perfectly good
  // write-back. line_req's other terms - video's turn, a request already
  // pending - are deferrals, not errors.
  //
  // The framebuffer is not on this list: FB_LINE_WRITE takes a line written
  // back into it, which a cached framebuffer produces on every dirty line.
  always_ff @(posedge clk) begin
    if (!reset && cpu_request && cpu_line_write &&
        (cpu_rnw || !is_memory_address(cpu_address) ||
         is_boot_address(cpu_address))) begin
      $error("bridge: line write to %08h that the burst path cannot take", cpu_address);
      $fatal(1);
    end
  end

  // Every burst this bridge issues is an even number of words, so a beat with
  // only its low half valid would mean the word accounting has gone wrong -
  // read_words_remaining steps by two and would run past zero. The odd tail
  // ki_sdram_x2 can produce belongs to the BIST's single-word probe alone.
  always_ff @(posedge clk) begin
    if (!reset && sdram_data_valid && (sdram_read_be !== 2'b11)) begin
      $error("bridge: half-width SDRAM beat (be=%b) - the burst was odd",
             sdram_read_be);
      $fatal(1);
    end
  end

  // An owed done arrives before any beat of the next transaction: the adapter
  // completes one transaction before it launches another. If it ever came
  // later, done_owed would swallow the wrong done.
  always_ff @(posedge clk) begin
    // A line's last half-beat must follow its early done on the next clock,
    // or it would reach the caches after their fill had ended.
    if (!reset && fill_tail && !sdram_data_valid) begin
      $error("bridge: a line's last half-beat did not follow its early done");
      $fatal(1);
    end
    if (!reset && done_owed && sdram_data_valid && !fill_tail) begin
      $error("bridge: a beat arrived while a finished read's done was still owed");
      $fatal(1);
    end
  end

  // cpu_hold's rule: an IDLE clock with it high starts no CPU transaction.
  // Every CPU answer IDLE gives is registered, so the clock after shows it -
  // and IDLE can only move to a state some other requester chose.
  logic held_idle = 1'b0;
  always_ff @(posedge clk) begin
    held_idle <= !reset && cpu_hold && (state == IDLE);
    if (!reset && held_idle &&
        (cpu_done || cpu_grant || io_request ||
         fb_read_accept || fb_write_accept ||
         ((state != IDLE) && (state != SDRAM_WB_FLUSH_ISSUE) &&
          (state != DOWNLOAD_SDRAM_WRITE_ISSUE) &&
          (state != DCS_ROM_READ_ISSUE) &&
          (state != VID_ISSUE)))) begin
      $error("bridge: a CPU request was started while cpu_hold was high");
      $fatal(1);
    end
  end
`endif

  always_ff @(posedge clk) begin
    cpu_done <= 1'b0;
    cpu_grant <= 1'b0;
    cpu_cache_data_ready_q <= 1'b0;
    video_data_valid <= 1'b0;
    video_done <= 1'b0;
    io_request <= 1'b0;
    fb_we <= 1'b0;
    fb_read_accept <= 1'b0;
    fb_write_accept <= 1'b0;
    sdram_read <= 1'b0;
    sdram_write <= 1'b0;
    starve_evt <= 1'b0;
    bg_mmio_wr <= 1'b0;
    bg_mem_ready <= 1'b0;

    // Detect KI1 v1.5D background routine signature (0x27bdfff8 at 0x0803_0B9C)
    // as the last 32-bit word of I-cache line 0x0803_0B80 arrives from SDRAM.
    if (sdram_data_valid && ((state == SDRAM_READ_WAIT) || fill_tail) &&
        (operation_address == 32'h0803_0b80) && (read_words_remaining == 5'd2) &&
        (sdram_read_data == 32'h27bd_fff8)) begin
      ki1_bg_sig_ok <= 1'b1;
    end
    // V244: or by the first word of the line the stub replaces, 0x0803_0BA0,
    // arriving from SDRAM as the game's own `slti at,k1,8`. On hardware a
    // KI1 v1.5D boot straight into a fight ran with the stub never armed
    // (BN 0, all parameters 0). This is the line that matters: once it is
    // seen intact, every later fill of it is served as the stub.
    if (sdram_data_valid && (state == SDRAM_READ_WAIT) &&
        (operation_address == 32'h0803_0ba0) && (read_words_remaining == 5'd16) &&
        (sdram_read_data == 32'h2b61_0008)) begin
      ki1_bg_sig_ok <= 1'b1;
      perf_bg_arm[1] <= 1'b1;
    end
    perf_bg_arm[0] <= ki1_bg_sig_ok;
    perf_bg_arm[2] <= pano_sig_ok;
    perf_bg_arm[3] <= floor_ok0 && floor_ok1;
    if (sdram_data_valid && (state == SDRAM_READ_WAIT) && (read_words_remaining == 5'd14) &&
        (sdram_read_data == 32'h28e1_00f0)) begin
      if (operation_address == 32'h0801_c740) floor_ok0 <= 1'b1;
      if (operation_address == 32'h0801_c820) floor_ok1 <= 1'b1;
    end
    if (cpu_request && !cpu_rnw &&
        (cpu_address >= 32'h0801_c740) && (cpu_address <= 32'h0801_c8ff)) begin
      floor_ok0 <= 1'b0;
      floor_ok1 <= 1'b0;
    end
    if (sdram_data_valid && (state == SDRAM_READ_WAIT) &&
        (operation_address == 32'h0801_8d60) && (read_words_remaining == 5'd4) &&
        (sdram_read_data == 32'h0140_2025))
      pano_sig_ok <= 1'b1;
    if (cpu_request && !cpu_rnw &&
        (((cpu_address >= 32'h0801_8d60) && (cpu_address <= 32'h0801_8ddf)) ||
         ((cpu_address >= 32'h0801_8e20) && (cpu_address <= 32'h0801_8e9f))))
      pano_sig_ok <= 1'b0;
    // V249: the fill and stub counters ([63:8]) were removed for room; they
    // found why the stub did not arm (V246), and are now constant 0.
    // V246: the stub stands in for code that is in RAM; once the game writes
    // anything over the lines it replaces (an overlay load: KI1 may keep other
    // code there in some stages), the arming no longer holds. Disarm, and let
    // the next fill of 0x0803_0B80 or 0x0803_0BA0 verify the new code.
    if (cpu_request && !cpu_rnw &&
        (cpu_address >= 32'h0803_0b80) && (cpu_address <= 32'h0803_0c1f)) begin
      ki1_bg_sig_ok <= 1'b0;
      if (perf_bg_arm[7:4] != 4'hf)
        perf_bg_arm[7:4] <= perf_bg_arm[7:4] + 4'd1;
    end

    if ((wb_count != 3'd0) && !wb_idle[5]) wb_idle <= wb_idle + 1'b1;
    if (sdram_done && done_owed) done_owed <= 1'b0;
    fill_tail <= 1'b0;

    // Line-fill beats land straight in the buffer, one per clock, exactly as
    // the CPU read path assembles its own beats below.
    if (sdram_data_valid && (state == ROM_LINE_FILL_WAIT)) begin
      rom_line[rom_fill_index] <= sdram_read_data[15:0];
      rom_line[rom_fill_index + 4'd1] <= sdram_read_data[31:16];
      rom_fill_index <= rom_fill_index + 4'd2;
    end

    // Burst beats arrive independently of the state machine's own progress:
    // the adapter streams them out of the controller's CAS pipeline, one per
    // clock, and only afterwards raises sdram_done. Assembling them here keeps
    // the read states responsible for issuing and completing, nothing else.
    // A completed qword reaches the caches through fill_pass, not from here.
    if (sdram_data_valid && (state == SDRAM_READ_WAIT)) begin
      read_buffer <= read_buffer_next;
      read_word_index <= read_word_index + 2'd2;
      read_words_remaining <= read_words_remaining - 5'd2;
      memory_word_address <= memory_word_address + 25'd2;

      if (!operation_req64) begin
        // A 32-bit read is two words, so it is complete on the FIRST beat.
        if (read_word_index == 2'd0)
          cpu_data_read <= {32'd0, read_buffer_next[31:0]};
      end else if (read_word_index == 2'd2) begin
        cpu_data_read <= read_buffer_next;
        read_buffer <= 64'd0;
        fill_beat <= fill_beat + 1'b1;
      end
    end

    // DCS sound ROM, clk side. ready is a single-cycle pulse, so it is cleared
    // unconditionally here and set only on completion in DCS_ROM_READ_WAIT.
    dcs_rom_ready <= 1'b0;
    if (!dcs_rom_request)
      dcs_rom_request_seen_level <= 1'b0;

    if (download_accept) begin
      case (incoming_download_address[2:1])
        2'd0: download_assembly_data[15:0] <= ioctl_dout;
        2'd1: download_assembly_data[31:16] <= ioctl_dout;
        2'd2: download_assembly_data[47:32] <= ioctl_dout;
        default: begin
          download_address[download_write_pointer] <=
              {incoming_download_address[27:3], 3'b000};
          download_data[download_write_pointer] <=
              {ioctl_dout, download_assembly_data};
          download_is_boot[download_write_pointer] <= boot_download;
          download_write_pointer <= download_write_pointer + 1'b1;
          if (boot_download && (ioctl_addr < BOOT_CACHE_BYTES))
            boot_cache[ioctl_addr[12:3]] <=
                {ioctl_dout, download_assembly_data};
        end
      endcase
      if (boot_download) begin
        boot_seen <= 1'b1;
        boot_loaded <= 1'b0;
      end
    end

    if (download_pop) begin
      download_read_pointer <= download_read_pointer + 1'b1;
      download_inflight <= 1'b0;
    end

    case ({download_push, download_pop})
      2'b10: download_count <= download_count + 1'b1;
      2'b01: download_count <= download_count - 1'b1;
      default: download_count <= download_count;
    endcase

    if (boot_seen && !ioctl_download &&
        (download_count == 0) && !download_inflight &&
        (state == IDLE))
      boot_loaded <= 1'b1;

    if (cpu_request && !cpu_pending && !reset) begin
      cpu_pending <= 1'b1;
      pending_rnw <= cpu_rnw;
      pending_address <= cpu_address;
      pending_req64 <= cpu_req64;
      pending_size <= cpu_size;
      pending_write_mask <= cpu_write_mask;
      pending_data_write <= cpu_data_write;
      pending_line_write <= cpu_line_write;
      pending_line_ra <= cpu_line_ra;
      pending_fb_line <= cpu_line_write && !cpu_rnw &&
                         (((cpu_address >= FB0_LOW) && (cpu_address < FB0_HIGH)) ||
                          ((cpu_address >= FB1_LOW) && (cpu_address < FB1_HIGH)));
      pending_line_data <= cpu_line_data;
      pending_line_bytes <= cpu_line_bytes;
    end

    if (reset && (download_count == 0) && !ioctl_download) begin
      state <= IDLE;
      cpu_pending <= 1'b0;
      cpu_data_read <= 64'hffff_ffff_ffff_ffff;
      cpu_cache_data_q <= 64'd0;
      video_data <= 64'd0;
      io_write <= 1'b0;
      io_address <= 32'd0;
      io_write_data <= 32'd0;
      io_byte_enable <= 4'd0;
      memory_word_address <= 25'd0;
      memory_word_count <= 3'd0;
      read_beats_remaining <= 3'd0;
      read_word_index <= 2'd0;
      read_words_remaining <= 5'd0;
      sdram_burst <= 5'd1;
      wb_count <= 3'd0;
      wb_idle <= 6'd0;
      rom_line_valid <= 1'b0;
      rom_fill_index <= 4'd0;
      boot_rom_return_state <= IDLE;
      boot_rom_wait_cycles <= 9'd0;
      dcs_rom_inflight <= 1'b0;
      dcs_rom_request_seen_level <= 1'b0;
      dcs_read_beat <= 1'b0;
      dcs_rom_data <= 64'd0;
      read_buffer <= 64'd0;
      done_owed <= 1'b0;
      fill_tail <= 1'b0;
      vid_inflight <= 1'b0;
      vid_beat <= 1'b0;
      vid_read_buffer <= 32'd0;
      ki1_bg_sig_ok <= 1'b0;
      pano_sig_ok <= 1'b0;
      stub_pano <= 1'b0;
      floor_ok0 <= 1'b0;
      floor_ok1 <= 1'b0;
      stub_floor <= 2'd0;
      perf_bg_arm <= 64'd0;
      bg_stub_line <= 2'd0;
      bg_stub_beat <= 2'd0;
    end else begin
      case (state)
        IDLE: begin
          if (wb_flush_needed) begin
            state <= SDRAM_WB_FLUSH_ISSUE;
          end else if (download_count != 0) begin
            if (!download_inflight) begin
              memory_word_address <= {
                download_address[download_read_pointer][25:3],
                2'b00
              };
              download_inflight <= 1'b1;
              state <= DOWNLOAD_SDRAM_WRITE_ISSUE;
            end
          end else if (!ioctl_download && !cpu_starved && video_request && !video_done && !vid_inflight) begin
            // !cpu_starved: a CPU request that has waited 64 cycles outranks
            // scanout. See the CPU starvation guard above.
            vid_inflight <= 1'b1;
            state <= VID_ISSUE;
          end else if (!ioctl_download && !cpu_starved && dcs_rom_request && !dcs_rom_ready && !dcs_rom_inflight && !dcs_rom_request_seen_level) begin
            // !cpu_starved: and outranks the sound board too.
            dcs_rom_req_addr <= dcs_rom_address;
            dcs_rom_inflight <= 1'b1;
            dcs_rom_request_seen_level <= 1'b1;
            state <= DCS_ROM_READ_ISSUE;
          end else if (!ioctl_download && bg_mem_req && sdram_ready && !done_owed && !fill_tail) begin
            sdram_address     <= bg_mem_word_addr;
            sdram_burst       <= bg_mem_burst;
            sdram_read        <= !bg_mem_wr;
            sdram_write       <= bg_mem_wr;
            sdram_write_data  <= bg_mem_wdata;
            sdram_byte_enable <= bg_mem_wbe;
            bg_mem_ready      <= 1'b1;
            state             <= BG_SDRAM_WAIT;
          end else if (fb_line_req) begin
            // Route framebuffer dirty-line writebacks through the SDRAM
            // writeback path: with LINE_DQM=1, one 16-word burst carries the
            // real byte enables (qword mask AND line_bytes); with LINE_DQM=0,
            // partial-qword masks fall back to wb_split.
            wb_addr         <= active_word_address;
            wb_data         <= active_line_data;
            wb_be           <= LINE_DQM ? active_line_be : {32{1'b1}};
            wb_split        <= !LINE_DQM && (active_write_mask[3:0] != 4'b1111);
            wb_qmask        <= active_write_mask[3:0];
            wb_count        <= 3'd4;
            wb_idle         <= 6'd0;
            fb_write_accept <= 1'b1;
            cpu_pending     <= 1'b0;
            cpu_done        <= 1'b1;
            state           <= SDRAM_WB_FLUSH_ISSUE;
            debug_write_count     <= debug_write_count + 32'd4;
            debug_low_write_count <= debug_low_write_count + 32'd4;
          end else if (line_req) begin
            // Load the holding registers with the whole line and send it as
            // one 16-word burst. Acknowledged here, like an absorbed chunk:
            // nothing can read past it, because every other requester
            // flushes first.
            wb_addr <= active_word_address;
            wb_data <= active_line_data;
            // Per qword/byte: a data-cache line whose store-miss fill was
            // skipped holds nothing for unstored qwords (or bytes under
            // FB_PARTIAL), and SDRAM does. With LINE_DQM=1 DQM masks them
            // inside one 16-word burst; with LINE_DQM=0 anything less than a
            // whole line is split, see wb_split.
            wb_be <= LINE_DQM ? active_line_be : {32{1'b1}};
            wb_split <= !LINE_DQM && (active_write_mask[3:0] != 4'b1111);
            wb_qmask <= active_write_mask[3:0];
            wb_count <= 3'd4;
            wb_idle <= 6'd0;
            cpu_pending <= 1'b0;
            cpu_done <= 1'b1;
            state <= SDRAM_WB_FLUSH_ISSUE;
            // Four 64-bit writes' worth, so the counters count the same as
            // four separate transactions.
            debug_write_count <= debug_write_count + 32'd4;
            if ((active_address >= KI_LOW_RAM_BASE) &&
                (active_address <= KI_LOW_RAM_LAST))
              debug_low_write_count <= debug_low_write_count + 32'd4;
            else
              debug_main_write_count <= debug_main_write_count + 32'd4;
          end else if (wb_gather_ok) begin
            // Absorb and acknowledge in the same cycle. Nothing can read
            // past this data because every other requester flushes first.
            if (wb_count == 3'd0) wb_addr <= active_word_address;
            wb_data[{wb_count[1:0], 6'd0} +: 64] <= active_data_write;
            wb_be[{wb_count[1:0], 3'd0} +: 8] <= active_write_mask;
            wb_count <= wb_count + 1'b1;
            wb_idle <= 6'd0;
            fb_write_accept <= cpu_hits_fb;
            cpu_pending <= 1'b0;
            cpu_done <= 1'b1;
            // The write counters must not notice the difference.
            debug_write_count <= debug_write_count + 1'b1;
            if ((active_address >= KI_LOW_RAM_BASE) &&
                (active_address <= KI_LOW_RAM_LAST))
              debug_low_write_count <= debug_low_write_count + 1'b1;
            else
              debug_main_write_count <= debug_main_write_count + 1'b1;
          end else if (cpu_turn && !active_line_write) begin
            // Debug: this is the CPU being admitted, and it was admitted
            // whether or not the guard fired - count only the cycles where it
            // did, so the page says how often the guard actually mattered.
            if (cpu_starved) begin
              starve_evt <= 1'b1;
            end
            // !active_line_write: a whole-line write belongs to the burst path
            // above and nowhere else. Without this it could be served here as
            // an ordinary 64-bit write - storing 8 of its 32 bytes and
            // acknowledging - if line_req ever refused it. It cannot: the data
            // cache only writes back cached memory. But the failure mode
            // matters, so make it a stall the assertion below names rather
            // than silent corruption.
            //
            // In simulation, every condition that could reach this branch with
            // a line write - an address line_req refuses - trips that
            // assertion first. The term earns its place in hardware, where
            // there is no assertion and a stall is diagnosable where lost bytes
            // are not.
            operation_address <= active_address;
            operation_req64 <= active_req64;
            operation_write_mask <= active_write_mask;
            operation_write_data <= active_data_write;

            if (bg_mmio_selected) begin
              if (!active_rnw) begin
                if (!bg_mmio_wr_stall) begin
                  bg_mmio_wr  <= 1'b1;
                  cpu_done    <= 1'b1;
                  cpu_pending <= 1'b0;
                end
              end else if (!bg_mmio_wait_stall) begin
                cpu_data_read <= {bg_mmio_rdata, bg_mmio_rdata};
                cpu_done      <= 1'b1;
                cpu_pending   <= 1'b0;
              end
            end else if (floor_hit) begin
              // Same grant as the background stub's, below.
              stub_floor   <= floor_st ? 2'd2 : 2'd1;
              floor_dir    <= floor_e1;
              floor_line   <= active_address[7:5];
              bg_stub_beat <= 2'd0;
              stub_pano    <= 1'b0;
              cpu_grant    <= 1'b1;
              state        <= BG_STUB_RETURN;
            end else if (pano_stub_hit) begin
              // Same grant as the background stub's, below.
              pano_line    <= pano_in_d ? (active_address[7:5] - 3'd3)
                                        : (active_address[7:5] + 3'd3);
              bg_stub_beat <= 2'd0;
              stub_pano    <= 1'b1;
              stub_floor   <= 2'd0;
              cpu_grant    <= 1'b1;
              state        <= BG_STUB_RETURN;
            end else if (bg_stub_hit) begin
              // This is a cache-line fill with code in it, so it owes the
              // instruction cache the same grant every other fill gives it:
              // cpu_instrcache starts the fill on fill_grant (ram_grant AND
              // ram_active) and writes the tag valid at ram_done whatever
              // happened to the beats. Without the grant it marks the line
              // valid with four beats that only existed on the wire, and the
              // CPU executes whatever the RAM slot held before.
              automatic logic [8:0] stub_off = active_address[8:0] - 9'h1a0;
              bg_stub_line <= stub_off[6:5];
              bg_stub_beat <= 2'd0;
              stub_pano    <= 1'b0;
              stub_floor   <= 2'd0;
              cpu_grant    <= 1'b1;
              state        <= BG_STUB_RETURN;
            end else if (io_selected) begin
              io_request <= 1'b1;
              io_write <= !active_rnw;
              io_address <= active_address;
              io_write_data <= active_data_write[31:0];
              io_byte_enable <= active_write_mask[3:0];
              state <= IO_WAIT;
            end else if (is_memory_address(active_address)) begin
              read_buffer <= 64'd0;
              read_word_index <= 2'd0;
              read_words_remaining <= active_read_words;
              // Do not raise cpu_done early on the one-but-last beat; doing so
              // clears datacache_active/ram_active in cpu_pocket before the 4th beat
              // is written into the D-cache RAM, causing beat 4 (bytes 24..31) to be
              // dropped on line fills. Every burst finishes cleanly on read_words_left_next == 0.
              line_read <= 1'b0;
              fill_beat <= 2'd0;
              // Framebuffer access routed to SDRAM
              if (cpu_hits_fb) begin
                fb_read_accept  <= active_rnw;
                fb_write_accept <= !active_rnw;
                if (active_req64) begin
                  memory_word_address <= {active_storage_address[25:3], 2'b00};
                  memory_word_count   <= 3'd4;
                end else begin
                  memory_word_address <= {active_storage_address[25:2], 1'b0};
                  memory_word_count   <= 3'd2;
                end
                if (active_rnw) begin
                  cpu_grant <= 1'b1;
                  state <= FB_READ_ISSUE;
                end else begin
                  state <= FB_WRITE;
                end
              end else if (active_boot_cache_read) begin
                boot_cache_read_address <= active_address[12:3];
                read_beats_remaining <= active_req64 ?
                    active_read_beats : 3'd1;
                cpu_grant <= 1'b1;
                boot_rom_return_state <= BOOT_CACHE_READ_WAIT;
                boot_rom_wait_cycles <=
                    {active_read_words, {BOOT_ROM_WAIT_SHIFT{1'b0}}};
                state <= BOOT_ROM_ACCESS_WAIT;
              end else if (active_req64) begin
                memory_word_address <=
                    {active_storage_address[25:3], 2'b00};
                memory_word_count <= 3'd4;
              end else begin
                memory_word_address <=
                    {active_storage_address[25:2], 1'b0};
                memory_word_count <= 3'd2;
              end

              rom_line_offset <= active_word_address[3:0];
              rom_pending_tag <= active_word_address[24:4];

              if (cpu_hits_fb) begin
                // The framebuffer branch above already selected its state.
                // This second chain runs in the same cycle, so without the
                // guard it overwrites that choice and the access falls through
                // to SDRAM.
              end else if (active_boot_cache_read) begin
                // The cache-read branch above already selected its state.
              end else if (active_rom_line_eligible) begin
                // A hit answers straight out of the line buffer; a miss pulls
                // the whole 16-word line in one burst and then answers from
                // it, so the next 31 byte reads of that line cost nothing on
                // the SDRAM bus.
                cpu_grant <= 1'b1;
                // if/else rather than a ternary between the two enum literals:
                // Icarus demands an explicit cast for that shape and Quartus
                // does not, which kept this file out of the simulation suite.
                if (rom_line_hit) boot_rom_return_state <= ROM_LINE_RETURN;
                else              boot_rom_return_state <= ROM_LINE_FILL_ISSUE;
                boot_rom_wait_cycles <=
                    {active_read_words, {BOOT_ROM_WAIT_SHIFT{1'b0}}};
                state <= BOOT_ROM_ACCESS_WAIT;
              end else if (active_rnw) begin
                // read_words_remaining, not read_beats_remaining: the burst
                // covers every beat of the request in one or two requests.
                cpu_grant <= 1'b1;
                if (is_boot_address(active_address)) begin
                  boot_rom_return_state <= SDRAM_READ_ISSUE;
                  boot_rom_wait_cycles <=
                      {active_read_words, {BOOT_ROM_WAIT_SHIFT{1'b0}}};
                  state <= BOOT_ROM_ACCESS_WAIT;
                end else if (sdram_ready) begin
                  // Straight out, as SDRAM_READ_ISSUE would on the next clock.
                  // A read the first burst does not finish still goes back
                  // through SDRAM_READ_ISSUE for the rest.
                  sdram_address <= active_first_word;
                  sdram_burst <= active_first_burst;
                  sdram_read <= 1'b1;
                  state <= SDRAM_READ_WAIT;
                end else begin
                  state <= SDRAM_READ_ISSUE;
                end
              end else if (is_boot_address(active_address)) begin
                cpu_pending <= 1'b0;
                cpu_done <= 1'b1;
              end else begin
                state <= SDRAM_WRITE_ISSUE;
              end
            end else begin
              cpu_pending <= 1'b0;
              cpu_data_read <= 64'hffff_ffff_ffff_ffff;
              cpu_done <= 1'b1;
            end
          end
        end

        BOOT_CACHE_READ_WAIT: begin
          state <= BOOT_CACHE_READ_RETURN;
        end

        BOOT_ROM_ACCESS_WAIT: begin
          if (boot_rom_wait_cycles <= 9'd1) begin
            boot_rom_wait_cycles <= 9'd0;
            state <= boot_rom_return_state;
          end else begin
            boot_rom_wait_cycles <= boot_rom_wait_cycles - 1'b1;
          end
        end

        BOOT_CACHE_READ_RETURN: begin
          if (operation_req64) begin
            cpu_cache_data_q <= boot_cache_read_data;
            cpu_cache_data_ready_q <= 1'b1;
            cpu_data_read <= boot_cache_read_data;
          end else begin
            cpu_data_read <= operation_address[2] ?
                {32'd0, boot_cache_read_data[63:32]} :
                {32'd0, boot_cache_read_data[31:0]};
          end

          if (read_beats_remaining <= 1) begin
            read_beats_remaining <= 3'd0;
            cpu_done <= 1'b1;
            cpu_pending <= 1'b0;
            state <= IDLE;
          end else begin
            read_beats_remaining <= read_beats_remaining - 1'b1;
            boot_cache_read_address <= boot_cache_read_address + 1'b1;
            state <= BOOT_CACHE_READ_WAIT;
          end
        end

        // One 4-word burst per downloaded 64-bit word instead of four
        // transactions, which matters across a boot ROM of ~256K words.
        DOWNLOAD_SDRAM_WRITE_ISSUE: begin
          if (sdram_ready) begin
            // The ROM is only immutable AFTER it is loaded, so any download
            // write drops the line buffer. Without this a core reload could
            // serve a previous ROM's bytes.
            rom_line_valid <= 1'b0;
            sdram_address <= memory_word_address;
            sdram_write_data <= {192'd0, download_data[download_read_pointer]};
            sdram_byte_enable <= 32'h0000_00ff;
            sdram_burst <= 5'd4;
            sdram_write <= 1'b1;
            state <= DOWNLOAD_SDRAM_WRITE_WAIT;
          end
        end

        DOWNLOAD_SDRAM_WRITE_WAIT: begin
          if (sdram_done_now)
            state <= IDLE;
        end

        // Pull one naturally aligned 16-word line. 16-word alignment also
        // guarantees the burst cannot cross the controller's 512-word row.
        ROM_LINE_FILL_ISSUE: begin
          if (sdram_ready) begin
            sdram_address <= {rom_pending_tag, 4'b0000};
            sdram_burst <= 5'd16;
            sdram_read <= 1'b1;
            rom_fill_index <= 4'd0;
            state <= ROM_LINE_FILL_WAIT;
          end
        end

        ROM_LINE_FILL_WAIT: begin
          if (sdram_done_now) begin
            rom_line_tag <= rom_pending_tag;
            rom_line_valid <= 1'b1;
            state <= ROM_LINE_RETURN;
          end
        end

        ROM_LINE_RETURN: begin
          if (operation_req64) begin
            cpu_cache_data_q <= {
              rom_line[rom_line_offset + 4'd3],
              rom_line[rom_line_offset + 4'd2],
              rom_line[rom_line_offset + 4'd1],
              rom_line[rom_line_offset]
            };
            cpu_cache_data_ready_q <= 1'b1;
            cpu_data_read <= {
              rom_line[rom_line_offset + 4'd3],
              rom_line[rom_line_offset + 4'd2],
              rom_line[rom_line_offset + 4'd1],
              rom_line[rom_line_offset]
            };
          end else begin
            cpu_data_read <= {
              32'd0,
              rom_line[rom_line_offset + 4'd1],
              rom_line[rom_line_offset]
            };
          end
          cpu_done <= 1'b1;
          cpu_pending <= 1'b0;
          state <= IDLE;
        end

        SDRAM_READ_ISSUE: begin
          if (sdram_ready) begin
            sdram_address <= memory_word_address;
            sdram_burst <= next_burst;
            sdram_read <= 1'b1;
            state <= SDRAM_READ_WAIT;
          end
        end

        // Beats are assembled by the sdram_data_valid block above. The
        // operation is finished on its last beat - a whole line on the beat
        // before, with fill_tail carrying the last one: the adapter's done
        // would only arrive later, and that time lands on every miss. The
        // done is then owed (done_owed). A burst a row boundary split still
        // waits for its done before the rest goes out.
        SDRAM_READ_WAIT: begin
          if (sdram_data_valid && (read_words_left_next == 0)) begin
            cpu_done <= 1'b1;
            cpu_pending <= 1'b0;
            done_owed <= 1'b1;
            state <= IDLE;
          end else if (sdram_data_valid && line_read &&
                       (read_words_left_next == 5'd2)) begin
            cpu_done <= 1'b1;
            cpu_pending <= 1'b0;
            done_owed <= 1'b1;
            fill_tail <= 1'b1;
            state <= IDLE;
          end else if (sdram_done_now) begin
            if (read_words_left_next == 0) begin
              cpu_done <= 1'b1;
              cpu_pending <= 1'b0;
              state <= IDLE;
            end else begin
              state <= SDRAM_READ_ISSUE;
            end
          end
        end

        // Everything held goes out as one burst: wb_count chunks is
        // wb_count * 4 words, and the line is 32-byte aligned so it cannot
        // cross a row.
        SDRAM_WB_FLUSH_ISSUE: begin
          if ((wb_split && (wb_qmask == 4'd0)) ||
              (LINE_DQM && (wb_be == 32'd0))) begin
            // A line with no byte to write: nothing goes out.
            wb_count <= 3'd0;
            wb_idle <= 6'd0;
            wb_split <= 1'b0;
            state <= IDLE;
          end else if (sdram_ready) begin
            if (!wb_split) begin
              sdram_address <= wb_addr;
              sdram_write_data <= wb_data;
              sdram_byte_enable <= wb_be;
              sdram_burst <= {wb_count, 2'b00};
            end else begin : wb_split_issue
              // The lowest qword still to write, as its own full burst.
              logic [1:0] k;
              casez (wb_qmask)
                4'b???1: k = 2'd0;
                4'b??10: k = 2'd1;
                4'b?100: k = 2'd2;
                default: k = 2'd3;
              endcase
              sdram_address <= wb_addr + {20'd0, k, 2'b00};
              sdram_write_data <= {192'd0, wb_data[{k, 6'd0} +: 64]};
              sdram_byte_enable <= 32'h0000_00ff;
              sdram_burst <= 5'd4;
              wb_qmask[k] <= 1'b0;
            end
            sdram_write <= 1'b1;
            state <= SDRAM_WB_FLUSH_WAIT;
          end
        end

        SDRAM_WB_FLUSH_WAIT: begin
          if (sdram_done_now) begin
            if (wb_split && wb_qmask != 4'd0) begin
              state <= SDRAM_WB_FLUSH_ISSUE;
            end else begin
              wb_count <= 3'd0;
              wb_idle <= 6'd0;
              wb_split <= 1'b0;
              state <= IDLE;
            end
          end
        end

        // One burst per store when it writes every byte it covers. Anything
        // narrower reads first: see wr_mask_full.
        SDRAM_WRITE_ISSUE: begin
          if (sdram_ready) begin
            if (!wr_mask_full) begin
              sdram_address <= memory_word_address;
              sdram_burst <= {2'd0, memory_word_count};
              sdram_read <= 1'b1;
              rmw_index <= 2'd0;
              rmw_read <= 64'd0;
              state <= SDRAM_WRITE_RMW_WAIT;
            end else begin
              sdram_address <= memory_word_address;
              sdram_write_data <= {192'd0, operation_write_data};
              // Every byte of every word in the burst, which is what
              // wr_mask_full just established. Spelled as a constant rather
              // than passed through so that NO write this bridge issues ever
              // asks the device to mask a byte - a thing this board does not
              // do.
              sdram_byte_enable <= operation_req64 ? 32'h0000_00ff : 32'h0000_000f;
              sdram_burst <= {2'd0, memory_word_count};
              sdram_write <= 1'b1;
              state <= SDRAM_WRITE_WAIT;
            end
          end
        end

        // The read half. Its beats are captured here rather than in the
        // sdram_data_valid block above, which assembles CPU reads: this data
        // never reaches the CPU, it only fills in the bytes the store does
        // not write.
        SDRAM_WRITE_RMW_WAIT: begin
          if (sdram_data_valid) begin
            rmw_read[{rmw_index[1], 5'd0} +: 32] <= sdram_read_data;
            rmw_index <= rmw_index + 2'd2;
          end
          if (sdram_done_now) state <= SDRAM_WRITE_RMW_ISSUE;
        end

        // The write half: every byte of every word, so nothing depends on the
        // mask reaching the device.
        SDRAM_WRITE_RMW_ISSUE: begin
          if (sdram_ready) begin
            sdram_address <= memory_word_address;
            sdram_write_data <= {192'd0, rmw_merged};
            sdram_byte_enable <= operation_req64 ? 32'h0000_00ff : 32'h0000_000f;
            sdram_burst <= {2'd0, memory_word_count};
            sdram_write <= 1'b1;
            state <= SDRAM_WRITE_WAIT;
          end
        end

        SDRAM_WRITE_WAIT: begin
          if (sdram_done_now) begin
            cpu_pending <= 1'b0;
            cpu_done <= 1'b1;
            debug_write_count <= debug_write_count + 1'b1;
            if ((operation_address >= KI_LOW_RAM_BASE) &&
                (operation_address <= KI_LOW_RAM_LAST))
              debug_low_write_count <=
                  debug_low_write_count + 1'b1;
            if (((operation_address >= KI_MAIN_RAM_BASE) &&
                 (operation_address <= KI_MAIN_RAM_LAST)) ||
                ((operation_address >= KI_MAIN_RAM_ALIAS_BASE) &&
                 (operation_address <= KI_MAIN_RAM_ALIAS_LAST)))
              debug_main_write_count <=
                  debug_main_write_count + 1'b1;
            state <= IDLE;
          end
        end

        IO_WAIT: begin
          if (io_done) begin
            cpu_data_read <= {32'hffff_ffff, io_read_data};
            cpu_done <= 1'b1;
            cpu_pending <= 1'b0;
            state <= IDLE;
          end else begin
            io_request <= 1'b1;
          end
        end

        // Port A reads routed to SDRAM
        FB_READ_ISSUE: begin
          if (sdram_ready) begin
            sdram_address <= memory_word_address;
            sdram_burst <= next_burst;
            sdram_read <= 1'b1;
            state <= SDRAM_READ_WAIT;
          end
        end

        FB_READ_WAIT: begin
          state <= IDLE;
        end

        // Framebuffer stores routed to SDRAM
        FB_WRITE: begin
          if (sdram_ready) begin
            if (!wr_mask_full) begin
              sdram_address <= memory_word_address;
              sdram_burst <= {2'd0, memory_word_count};
              sdram_read <= 1'b1;
              rmw_index <= 2'd0;
              rmw_read <= 64'd0;
              state <= SDRAM_WRITE_RMW_WAIT;
            end else begin
              sdram_address <= memory_word_address;
              sdram_write_data <= {192'd0, operation_write_data};
              sdram_byte_enable <= operation_req64 ? 32'h0000_00ff : 32'h0000_000f;
              sdram_burst <= {2'd0, memory_word_count};
              sdram_write <= 1'b1;
              state <= SDRAM_WRITE_WAIT;
            end
          end
        end

        // Full line writeback into SDRAM
        FB_LINE_WRITE: begin
          if (sdram_ready) begin
            sdram_address <= fb_line_base;
            sdram_write_data <= fb_line_data;
            sdram_byte_enable <= {32{1'b1}};
            sdram_burst <= 5'd16;
            sdram_write <= 1'b1;
            state <= SDRAM_WB_FLUSH_WAIT;
          end
        end

        // Framebuffer scanout read
        VID_ISSUE: begin
          if (sdram_ready) begin
            sdram_address <= {video_address[25:3], 2'b00};
            sdram_burst <= (video_words == 3'd0) ? 5'd16 : {video_words, 2'b00};
            sdram_read <= 1'b1;
            vid_beat <= 1'b0;
            state <= VID_WAIT;
          end
        end

        VID_WAIT: begin
          if (sdram_data_valid) begin
            if (!vid_beat) begin
              vid_read_buffer <= sdram_read_data;
              vid_beat <= 1'b1;
            end else begin
              video_data <= {sdram_read_data, vid_read_buffer};
              video_data_valid <= 1'b1;
              vid_beat <= 1'b0;
            end
          end
          if (sdram_done_now) begin
            video_done <= 1'b1;
            vid_inflight <= 1'b0;
            state <= IDLE;
          end
        end

        // DCS sound ROM read port directly from SDRAM (STORE_DCS)
        DCS_ROM_READ_ISSUE: begin
          if (sdram_ready) begin
            sdram_address <= {STORE_DCS[25:3] + dcs_rom_req_addr, 2'b00};
            sdram_burst <= 5'd4;
            sdram_read <= 1'b1;
            dcs_read_beat <= 1'b0;
            state <= DCS_ROM_READ_WAIT;
          end
        end

        DCS_ROM_READ_WAIT: begin
          if (sdram_data_valid) begin
            if (!dcs_read_beat) begin
              dcs_rom_data[31:0] <= sdram_read_data;
              dcs_read_beat <= 1'b1;
            end else begin
              dcs_rom_data[63:32] <= sdram_read_data;
            end
          end
          if (sdram_done_now) begin
            dcs_rom_ready <= 1'b1;
            dcs_rom_inflight <= 1'b0;
            state <= IDLE;
          end
        end

        BG_SDRAM_WAIT: begin
          if (sdram_done_now) begin
            state <= IDLE;
          end
        end

        BG_STUB_RETURN: begin
          automatic logic [63:0] q = (stub_floor == 2'd2) ? floor_stub_qword({floor_line, bg_stub_beat}) :
                                     (stub_floor == 2'd1) ? floor_entry_qword(floor_dir, bg_stub_beat) :
                                     stub_pano ? pano_stub_qword({pano_line, bg_stub_beat})
                                               : bg_stub_qword({bg_stub_line, bg_stub_beat});
          cpu_cache_data_q       <= q;
          cpu_cache_data_ready_q <= 1'b1;
          if (bg_stub_beat == 2'd3) begin
            cpu_data_read <= q;
            cpu_done      <= 1'b1;
            cpu_pending   <= 1'b0;
            state         <= IDLE;
          end else begin
            bg_stub_beat <= bg_stub_beat + 2'd1;
          end
        end

        default: state <= IDLE;
      endcase
    end
  end

  // DDR3 bus unused on Pocket (all ROM and Framebuffer mapped into SDRAM)
  assign ddram_burstcnt = 8'd0;
  assign ddram_addr     = 29'd0;
  assign ddram_rd       = 1'b0;
  assign ddram_din      = 64'd0;
  assign ddram_be       = 8'd0;
  assign ddram_we       = 1'b0;

  // V219: the direct fill path, as upstream's bridge allows it, but only in
  // IDLE. Video (VID_ISSUE), the DCS ROM and framebuffer line writes all reach
  // ki_sdram_burst through this bridge here, so FB_LINE_WRITE - which upstream
  // could overlap with a fill, its framebuffer being on-chip - is excluded.
  // The controller itself never takes fast_tog while a bridge request is
  // pending or new (fast_take), and the adapter's done comes only from its
  // own ADAPTER_WAIT, so a direct fill cannot be mistaken for the bridge's.
  assign fast_ok = !reset && (state == IDLE) && !cpu_pending &&
                   (wb_count == 3'd0) && !done_owed && !fill_tail &&
                   (download_count == 5'd0) && !cpu_hold &&
                   !bg_busy && !bg_mem_req;

  // sdram_read is a one-cycle registered pulse in the state machine above, so
  // reading it here sees the previous cycle's value - still exactly one count
  // per burst. sdram_done and sdram_data_valid are inputs, sampled directly.
  always_ff @(posedge clk) begin
    if (reset) begin
      dbg_rd_cnt       <= 8'd0;
      dbg_beat_cnt     <= 8'd0;
      dbg_done_cnt     <= 8'd0;
      dbg_rd_done_seen <= 1'b0;
      dbg_rd_wait_d    <= 1'b0;
    end else begin
      if (sdram_read)                                dbg_rd_cnt   <= dbg_rd_cnt + 8'd1;
      if (sdram_data_valid && (state == SDRAM_READ_WAIT)) dbg_beat_cnt <= dbg_beat_cnt + 8'd1;
      if (sdram_done)                                dbg_done_cnt <= dbg_done_cnt + 8'd1;

      dbg_rd_wait_d <= (state == SDRAM_READ_WAIT);
      // Clear takes priority: a done arriving on the very cycle this bridge
      // enters SDRAM_READ_WAIT belongs to the previous transaction, and
      // crediting it to the new one is exactly the confusion this bit exists
      // to remove.
      if ((state == SDRAM_READ_WAIT) && !dbg_rd_wait_d)
        dbg_rd_done_seen <= 1'b0;
      else if (sdram_done && (state == SDRAM_READ_WAIT))
        dbg_rd_done_seen <= 1'b1;
    end
  end

  assign debug_sdram_counts = {
    dbg_rd_cnt,
    dbg_beat_cnt,
    dbg_done_cnt,
    done_owed,
    dbg_rd_done_seen,
    sdram_ready,
    read_words_remaining
  };

  assign debug_cpu_wait_info = {
    dbg_state_live,
    3'b000,          // filled with the D-cache's state bits [4:3] in ki_core_pocket.sv
    dbg_starve_win,
    dbg_age_max
  };

  // One word for the debug page: enough to tell "the loader is waiting for the
  // SDRAM" (state=DOWNLOAD_SDRAM_WRITE_ISSUE, sdram_ready=0) from "the host
  // stopped sending" (boot_seen=1, count=0, ioctl_download=1).
  assign debug_download_info = {
    state,
    download_count,
    download_inflight,
    ioctl_download,
    sdram_ready,
    boot_seen,
    boot_loaded,
    download_write_pointer,
    download_read_pointer,
    download_push,
    download_pop,
    sdram_done,
    boot_download,
    download_accept,
    4'd0
  };

`ifndef SYNTHESIS
  // fast_ok holds through FB_LINE_WRITE on this.
  always_ff @(posedge clk) begin
    if (!reset && (state == FB_LINE_WRITE) && (wb_count != 3'd0)) begin
      $error("bridge: a framebuffer line write with %0d chunks still gathered", wb_count);
      $fatal(1);
    end
  end
`endif
endmodule

`default_nettype wire
