// SPDX-License-Identifier: GPL-3.0-only
`timescale 1ns/1ps
`default_nettype none

// KI2_ACCEL system bench: the real ki_memory_bridge_pocket with ki2_bg_accel.
//
// SDRAM holds a KI2 v1.4 RAM capture (tests/sim/data/ki2: main RAM at store
// 0x10_0000, VRAM at 0). The bench checks that the renderer's first line
// (0x0802_D4C0) arms the stub when it arrives from SDRAM and is then served as
// the stub's entry, that the stub lines at 0x0FFF_F000 are served, then does
// what the stub does on the bus (k0, k1, GO, the held read of word 9) and
// writes main RAM and VRAM out for tests/sim/ki2_compare.py to check against
// the renderer's reference model.

module tb_ki2_stub;

  // ---------------------------------------------------------------- clocks
  logic clk = 1'b0;
  logic ddr_clk = 1'b0;
  logic reset = 1'b1;

  always #10 clk = ~clk;       // 50 MHz, the bridge's clock
  always #5  ddr_clk = ~ddr_clk; // 100 MHz, unused here

  localparam int READ_LAT = 4; // SDRAM read latency, in clk cycles

  // ---------------------------------------------------------------- CPU port
  logic        cpu_request = 1'b0;
  logic        cpu_rnw = 1'b1;
  logic [31:0] cpu_address = 32'd0;
  logic        cpu_req64 = 1'b1;
  logic  [2:0] cpu_size = 3'd4;
  logic  [7:0] cpu_write_mask = 8'hff;
  logic [63:0] cpu_data_write = 64'd0;
  logic        cpu_line_write = 1'b0;
  logic [255:0] cpu_line_data = 256'd0;
  logic [31:0] cpu_line_bytes = 32'hffff_ffff;
  logic        cpu_line_ra = 1'b0;
  logic        cpu_hold = 1'b0;

  wire  [63:0] cpu_data_read;
  wire         cpu_done;
  wire         cpu_grant;
  wire  [63:0] cpu_cache_data;
  wire         cpu_cache_data_ready;
  wire         fast_ok;

  // ---------------------------------------------------------------- unused
  wire         io_request, io_write;
  wire  [31:0] io_address, io_write_data;
  wire   [3:0] io_byte_enable;
  wire         ioctl_wait, boot_loaded;
  logic        video_request = 1'b0;
  logic [27:0] video_address = 28'd0;
  wire  [63:0] video_data;
  wire         video_data_valid, video_done;
  wire         dcs_rom_ready;
  wire  [63:0] dcs_rom_data;
  wire   [7:0] ddram_burstcnt;
  wire  [28:0] ddram_addr;
  wire         ddram_rd, ddram_we;
  wire  [63:0] ddram_din;
  wire   [7:0] ddram_be;
  wire         fb_read_accept, fb_write_accept;
  wire  [15:0] perf_cpu_outstanding, perf_cpu_burst;
  wire  [31:0] debug_write_count, debug_low_write_count, debug_main_write_count;
  wire  [31:0] debug_download_info, debug_cpu_wait_info, debug_sdram_counts;

  // ---------------------------------------------------------------- SDRAM model
  // 16-bit words. Main RAM lives at SDRAM byte 0x010_0000 (ki_board_pkg's
  // KI_STORE_MAIN), so a main-RAM byte address A is word
  // (0x0010_0000 + (A - 0x0800_0000)) >> 1.
  localparam int MEM_WORDS = 1 << 23;   // main RAM ends at word 0x48_0000

  logic [15:0] mem [0:MEM_WORDS-1];

  wire         sdram_ready;
  wire  [24:0] sdram_address;
  wire [255:0] sdram_write_data;
  wire  [31:0] sdram_byte_enable;
  wire   [4:0] sdram_burst;
  wire         sdram_read, sdram_write;
  logic [31:0] sdram_read_data = 32'd0;
  logic        sdram_data_valid = 1'b0;
  logic        sdram_done = 1'b0;

  logic        sd_busy = 1'b0;
  logic        sd_is_write = 1'b0;
  logic [24:0] sd_addr = 25'd0;
  logic  [4:0] sd_burst = 5'd0;
  int          sd_beats = 0;
  int          sd_idx = 0;
  int          sd_timer = 0;
  // V244: hold the beat with this index back one clock, once per burst (-1:
  // never). The real adapter does not promise a beat every clock.
  int          gap_beat = -1;
  bit          gap_taken = 0;

  assign sdram_ready = !sd_busy;

  always @(posedge clk) begin
    sdram_data_valid <= 1'b0;
    sdram_done       <= 1'b0;

    if (reset) begin
      sd_busy    <= 1'b0;
      sd_is_write <= 1'b0;
      sd_idx     <= 0;
      sd_timer   <= 0;
    end else if (!sd_busy) begin
      if (sdram_read) begin
        sd_busy     <= 1'b1;
        sd_is_write <= 1'b0;
        sd_addr     <= sdram_address;
        sd_burst    <= sdram_burst;
        sd_beats    <= sdram_burst >> 1; // two 16-bit words per clk beat
        sd_idx      <= 0;
        sd_timer    <= READ_LAT;
        gap_taken   <= 0;
      end else if (sdram_write) begin
        for (int k = 0; k < 16; k++) begin
          if (k < sdram_burst) begin
            if (sdram_byte_enable[2*k])
              mem[sdram_address + k][7:0]   = sdram_write_data[16*k +: 8];
            if (sdram_byte_enable[2*k+1])
              mem[sdram_address + k][15:8]  = sdram_write_data[16*k+8 +: 8];
          end
        end
        sd_busy     <= 1'b1;
        sd_is_write <= 1'b1;
        sd_timer    <= 3;
      end
    end else if (sd_is_write) begin
      if (sd_timer == 0) begin
        sdram_done <= 1'b1;
        sd_busy    <= 1'b0;
      end else begin
        sd_timer <= sd_timer - 1;
      end
    end else if (sd_timer != 0) begin
      sd_timer <= sd_timer - 1;
    end else if ((sd_idx == gap_beat) && !gap_taken) begin
      gap_taken <= 1;
    end else if (sd_idx < sd_beats) begin
      sdram_read_data <= {mem[sd_addr + 2*sd_idx + 1], mem[sd_addr + 2*sd_idx]};
      sdram_data_valid <= 1'b1;
      sd_idx <= sd_idx + 1;
    end else begin
      sdram_done <= 1'b1;
      sd_busy    <= 1'b0;
    end
  end

  // ---------------------------------------------------------------- bridge
  ki_memory_bridge #(.FB_STREAM(1'b1), .LINE_DQM(1'b1)) dut (
    .clk(clk), .ddr_clk(ddr_clk), .reset(reset),
    .cpu_request(cpu_request), .cpu_hold(cpu_hold), .cpu_rnw(cpu_rnw),
    .cpu_address(cpu_address), .cpu_req64(cpu_req64), .cpu_size(cpu_size),
    .cpu_write_mask(cpu_write_mask), .cpu_data_write(cpu_data_write),
    .cpu_line_write(cpu_line_write), .cpu_line_data(cpu_line_data),
    .cpu_line_bytes(cpu_line_bytes), .cpu_line_ra(cpu_line_ra),
    .cpu_data_read(cpu_data_read), .cpu_done(cpu_done), .cpu_grant(cpu_grant),
    .cpu_cache_data(cpu_cache_data),
    .cpu_cache_data_ready(cpu_cache_data_ready), .fast_ok(fast_ok),
    .io_request(io_request), .io_write(io_write), .io_address(io_address),
    .io_write_data(io_write_data), .io_byte_enable(io_byte_enable),
    .io_read_data(32'hffff_ffff), .io_done(1'b0),
    .ioctl_download(1'b0), .ioctl_wr(1'b0), .ioctl_index(16'd0),
    .ioctl_addr(27'd0), .ioctl_dout(16'd0),
    .ioctl_wait(ioctl_wait), .boot_loaded(boot_loaded),
    .video_request(video_request), .video_address(video_address),
    .video_words(3'd3),
    .video_data(video_data), .video_data_valid(video_data_valid),
    .video_done(video_done),
    .dcs_rom_request(dcs_req), .dcs_rom_address(dcs_addr),
    .dcs_rom_ready(dcs_rom_ready), .dcs_rom_data(dcs_rom_data),
    .sdram_address(sdram_address), .sdram_write_data(sdram_write_data),
    .sdram_byte_enable(sdram_byte_enable), .sdram_burst(sdram_burst),
    .sdram_read(sdram_read), .sdram_write(sdram_write),
    .sdram_read_data(sdram_read_data), .sdram_read_be(2'b11),
    .sdram_data_valid(sdram_data_valid), .sdram_done(sdram_done),
    .sdram_ready(sdram_ready),
    .ddram_busy(1'b0), .ddram_burstcnt(ddram_burstcnt),
    .ddram_addr(ddram_addr), .ddram_dout(64'd0), .ddram_dout_ready(1'b0),
    .ddram_rd(ddram_rd), .ddram_din(ddram_din), .ddram_be(ddram_be),
    .ddram_we(ddram_we),
    .fb_read_accept(fb_read_accept), .fb_write_accept(fb_write_accept),
    .perf_frame(1'b0), .perf_cpu_outstanding(perf_cpu_outstanding),
    .perf_cpu_burst(perf_cpu_burst),
    .debug_write_count(debug_write_count),
    .debug_low_write_count(debug_low_write_count),
    .debug_main_write_count(debug_main_write_count),
    .debug_download_info(debug_download_info),
    .debug_cpu_wait_info(debug_cpu_wait_info),
    .debug_sdram_counts(debug_sdram_counts)
  );

  // ---------------------------------------------------------------- helpers
  int errors = 0;

  task automatic check(input string name, input bit cond);
    begin
      if (cond) $display("PASS: %s", name);
      else begin
        $display("FAIL: %s", name);
        errors = errors + 1;
      end
    end
  endtask

  function automatic int word_of(input logic [31:0] byte_addr);
    // main RAM: 0x0800_0000.. -> SDRAM byte 0x0100_0000.. ; 16-bit words
    word_of = (32'h0010_0000 + (byte_addr - 32'h0800_0000)) >> 1;
  endfunction

  // ---- the I-cache's fill contract: no beat counts before a grant ----------
  logic        fill_active = 1'b0;
  logic        fill_done_flag = 1'b0;
  logic        fill_granted = 1'b0;
  int          fill_grants = 0;
  int          fill_written = 0;
  int          fill_before_grant = 0;
  logic [63:0] fill_line [0:3];

  always @(posedge clk) begin
    if (fill_active) begin
      if (cpu_grant) begin
        fill_grants  <= fill_grants + 1;
        fill_granted <= 1'b1;
      end
      if (cpu_cache_data_ready) begin
        // cpu_instrcache.vhd: cache_wr_a = (fill_active or fill_grant) and
        // ddr3_DOUT_READY. A beat before the grant is simply not written.
        if (!(fill_granted || cpu_grant)) begin
          fill_before_grant <= fill_before_grant + 1;
        end else if (fill_written < 4) begin
          fill_line[fill_written] <= cpu_cache_data;
          fill_written <= fill_written + 1;
        end
      end
      if (cpu_done) begin
        fill_active    <= 1'b0;
        fill_done_flag <= 1'b1;
      end
    end
  end

  task automatic do_fill(input logic [31:0] addr, input string name,
                         input logic [63:0] e0, e1, e2, e3);
    int timeout;
    begin
      @(negedge clk);
      fill_grants = 0; fill_written = 0; fill_granted = 1'b0;
      fill_before_grant = 0; fill_done_flag = 1'b0; fill_active = 1'b1;
      cpu_address = addr; cpu_rnw = 1'b1; cpu_req64 = 1'b1;
      cpu_size = 3'd4; cpu_request = 1'b1;
      @(negedge clk);
      cpu_request = 1'b0;
      timeout = 0;
      while (!fill_done_flag && (timeout < 2000)) begin
        @(negedge clk);
        timeout = timeout + 1;
      end
      $display("---- %s (%08h): %0d grant(s), %0d of 4 qwords written%0s",
               name, addr, fill_grants, fill_written,
               (fill_before_grant != 0) ? ", beats before grant" : "");
      check({name, ": fill completed"}, fill_done_flag);
      check({name, ": exactly one cpu_grant"}, fill_grants == 1);
      check({name, ": four qwords written into the line"}, fill_written == 4);
      if (fill_written == 4) begin
        check({name, ": qword 0"}, fill_line[0] === e0);
        check({name, ": qword 1"}, fill_line[1] === e1);
        check({name, ": qword 2"}, fill_line[2] === e2);
        check({name, ": qword 3"}, fill_line[3] === e3);
        if (fill_line[0] !== e0)
          $display("      got %016h want %016h", fill_line[0], e0);
        if (fill_line[1] !== e1)
          $display("      got %016h want %016h", fill_line[1], e1);
        if (fill_line[2] !== e2)
          $display("      got %016h want %016h", fill_line[2], e2);
        if (fill_line[3] !== e3)
          $display("      got %016h want %016h", fill_line[3], e3);
      end
    end
  endtask

  task automatic cpu_write32(input logic [31:0] addr, input logic [31:0] data,
                             input string name);
    int timeout;
    begin
      wait (!cpu_done);
      @(negedge clk);
      cpu_address = addr; cpu_rnw = 1'b0; cpu_req64 = 1'b0; cpu_size = 3'd2;
      cpu_data_write = {32'd0, data}; cpu_write_mask = 8'hff;
      cpu_request = 1'b1;
      @(negedge clk);
      cpu_request = 1'b0;
      timeout = 0;
      while (!cpu_done && (timeout < 4000000)) begin
        @(negedge clk);
        timeout = timeout + 1;
      end
      check({name, ": store completed"}, cpu_done);
    end
  endtask

  task automatic cpu_read32(input logic [31:0] addr, output logic [31:0] data,
                            input string name);
    int timeout;
    begin
      wait (!cpu_done);
      @(negedge clk);
      cpu_address = addr; cpu_rnw = 1'b1; cpu_req64 = 1'b0; cpu_size = 3'd2;
      cpu_request = 1'b1;
      @(negedge clk);
      cpu_request = 1'b0;
      timeout = 0;
      while (!cpu_done && (timeout < 4000000)) begin
        @(negedge clk);
        timeout = timeout + 1;
      end
      data = cpu_data_read[31:0];
      check({name, ": load completed"}, cpu_done);
    end
  endtask




  // overlap checks: a line fill, recorded, compared with the finished frame
  int          ov_n = 0, ov_nm = 0;
  logic [31:0] ov_addr [0:63];
  logic [63:0] ov_data [0:63][0:3];
  logic [31:0] ov_mark_addr [0:7];
  task automatic ov_fill(input logic [31:0] addr, input int row);
    int timeout;
    begin
      @(negedge clk);
      fill_grants = 0; fill_written = 0; fill_granted = 1'b0;
      fill_before_grant = 0; fill_done_flag = 1'b0; fill_active = 1'b1;
      cpu_address = addr; cpu_rnw = 1'b1; cpu_req64 = 1'b1;
      cpu_size = 3'd4; cpu_request = 1'b1;
      @(negedge clk);
      cpu_request = 1'b0;
      timeout = 0;
      while (fill_written < 4 && (timeout < 4000000)) begin
        @(negedge clk);
        timeout = timeout + 1;
      end
      repeat (2) @(negedge clk);
      ov_addr[ov_n] = addr;
      for (int q = 0; q < 4; q++) ov_data[ov_n][q] = fill_line[q];
      ov_n = ov_n + 1;
    end
  endtask
  task automatic ov_check;
    int bad;
    logic [63:0] want;
    begin
      bad = 0;
      for (int i = 0; i < ov_n; i++)
        for (int q = 0; q < 4; q++) begin
          want = {mem[(ov_addr[i] >> 1) + 4*q + 3], mem[(ov_addr[i] >> 1) + 4*q + 2],
                  mem[(ov_addr[i] >> 1) + 4*q + 1], mem[(ov_addr[i] >> 1) + 4*q + 0]};
          if (ov_data[i][q] !== want) begin
            if (bad < 4) $display("      line %05h qword %0d: CPU saw %016h, frame has %016h", ov_addr[i], q, ov_data[i][q], want);
            bad = bad + 1;
          end
        end
      check("every frame line the CPU read during the job was already final", bad == 0);
      bad = 0;
      for (int i = 0; i < ov_nm; i++)
        if ({mem[(ov_mark_addr[i] >> 1) + 1], mem[(ov_mark_addr[i] >> 1)]} [31:16] !== 16'h5a5a) bad = bad + 1;
      check("the CPU's stores into finished rows survived the engine", bad == 0);
    end
  endtask
  // the stub, as tools/gen_ki2_stub.py builds it
  localparam logic [63:0] ST [0:15] = '{
    64'h00000000_0bfffc00, 64'h00000000_00000000, 64'h00000000_00000000, 64'h00000000_00000000,
    64'h8d090224_3c08b000, 64'h34090200_3c088000, 64'h2529ffff_bd010000, 64'h25080020_1520fffd,
    64'h3c08b000_bc1d0000, 64'had1b0204_ad1a0200, 64'h3c088803_ad000224, 64'h3c090002_8d087d18,
    64'h0109d021_35295800, 64'h03e00008_0109d821, 64'h00000000_0109e021, 64'h00000000_00000000};

  // Other SDRAM clients, as on the Pocket: video scanout (one 4-word read
  // every +vid= cycles from the framebuffer) and DCS ROM reads (+dcs=).
  int vid_period = 0, dcs_period = 0;
  logic        dcs_req = 1'b0;
  logic [18:0] dcs_addr = 19'd0;
  initial begin
    if (!$value$plusargs("vid=%d", vid_period)) vid_period = 0;
    if (!$value$plusargs("dcs=%d", dcs_period)) dcs_period = 0;
  end
  int vid_cnt = 0, dcs_cnt = 0, vid_n = 0, dcs_n = 0;
  always @(posedge clk) begin
    if (!reset && vid_period > 0) begin
      if (!video_request) begin
        vid_cnt <= vid_cnt + 1;
        if (vid_cnt >= vid_period) begin
          vid_cnt <= 0;
          video_request <= 1'b1;
          video_address <= 28'h0058000 + {vid_n[13:0], 5'd0};
        end
      end else if (video_done) begin
        video_request <= 1'b0;
        vid_n <= vid_n + 1;
      end
    end
    if (!reset && dcs_period > 0) begin
      if (!dcs_req) begin
        dcs_cnt <= dcs_cnt + 1;
        if (dcs_cnt >= dcs_period) begin dcs_cnt <= 0; dcs_req <= 1'b1; dcs_addr <= dcs_addr + 19'd4; end
      end else if (dcs_rom_ready) begin
        dcs_req <= 1'b0;
        dcs_n <= dcs_n + 1;
      end
    end
  end

  logic [31:0] rd;
  logic [31:0] k0, k1;
  longint      t0, t1;
  logic [63:0] g0, g1, g2, g3;

  initial begin
    $display("== tb_ki2_stub: KI2 renderer stub + ki2_bg_accel inside the bridge");
    for (int i = 0; i < MEM_WORDS; i++) mem[i] = 16'hdead;
    $readmemh("build/sim/ki2/vram.hex", mem, 0, 32'h3_ffff);
    $readmemh("build/sim/ki2/ram.hex", mem, 32'h8_0000, 32'h47_ffff);
    if (!$value$plusargs("k0=%h", k0)) k0 = 32'h8005_7d80;
    if (!$value$plusargs("k1=%h", k1)) k1 = 32'd539;
    if (!$value$plusargs("gap=%d", gap_beat)) gap_beat = 3;
    repeat (8) @(negedge clk);
    reset = 1'b0;
    repeat (8) @(negedge clk);

    // the game's own first line, from SDRAM: arms the stub
    g0 = {mem[word_of(32'h0802_d4c0)+3], mem[word_of(32'h0802_d4c0)+2],
          mem[word_of(32'h0802_d4c0)+1], mem[word_of(32'h0802_d4c0)+0]};
    g1 = {mem[word_of(32'h0802_d4c0)+7], mem[word_of(32'h0802_d4c0)+6],
          mem[word_of(32'h0802_d4c0)+5], mem[word_of(32'h0802_d4c0)+4]};
    g2 = {mem[word_of(32'h0802_d4c0)+11], mem[word_of(32'h0802_d4c0)+10],
          mem[word_of(32'h0802_d4c0)+9], mem[word_of(32'h0802_d4c0)+8]};
    g3 = {mem[word_of(32'h0802_d4c0)+15], mem[word_of(32'h0802_d4c0)+14],
          mem[word_of(32'h0802_d4c0)+13], mem[word_of(32'h0802_d4c0)+12]};
    check("capture holds KI2 v1.4's renderer", g0 == 64'h2b610310_27bdfff8);
    do_fill(32'h0802_d4c0, "first fill: the game's code", g0, g1, g2, g3);
    do_fill(32'h0802_d4c0, "second fill: the stub's entry", ST[0], ST[1], ST[2], ST[3]);
    do_fill(32'h0fff_f000, "stub line 0", ST[4], ST[5], ST[6], ST[7]);
    do_fill(32'h0fff_f020, "stub line 1", ST[8], ST[9], ST[10], ST[11]);
    do_fill(32'h0fff_f040, "stub line 2", ST[12], ST[13], ST[14], ST[15]);

    // what the stub does on the bus (overlap): wait for the previous job,
    // start this one, return
    cpu_read32(32'h1000_0224, rd, "wait for the previous job");
    check("no job running before GO", rd[0] == 1'b0);
    cpu_write32(32'h1000_0200, k0, "k0");
    cpu_write32(32'h1000_0204, k1, "k1");
    cpu_write32(32'h1000_0224, 32'd0, "GO");
    t0 = $time;
    // the game runs on: reads frame lines top to bottom (each must already be
    // final), stores a marker into some rows (the engine must not overwrite
    // it), touches the renderer's globals (must wait for the end)
    begin : overlap
      int r, n_rd, n_early;
      logic [31:0] la;
      n_rd = 0; n_early = 0;
      if ($test$plusargs("coltab")) begin
        cpu_read32(32'h0809_0000, rd, "colour table");
        check("colour table read waited for the engine (overlay stage)", !dut.bg_busy);
      end
      if ($value$plusargs("hog=%d", r)) begin
        // the CPU keeps the bus busy with ordinary RAM fills meanwhile
        for (int h = 0; h < r; h++) ov_fill(32'h0880_0000 + (h % 512) * 32, -1);
        $display("hog: %0d RAM fills done, engine busy after them: %0d", r, dut.bg_busy);
        ov_n = 0;
      end
      for (r = 0; r < 246; r = r + 6) begin
        la = (k0 & 32'h0007_ffe0) + r * 640 + 320;
        ov_fill(la, r);
        if (dut.bg_busy) n_early = n_early + 1;
        n_rd = n_rd + 1;
        if (r == 30 || r == 120 || r == 222) begin
          ov_mark_addr[ov_nm] = (k0 & 32'h0007_ffe0) + (r + 2) * 640 + 64;
          cpu_write32(ov_mark_addr[ov_nm], 32'h5a5a_0000 + r, "marker store");
          ov_nm = ov_nm + 1;
        end
      end
      $display("overlap: %0d frame-line reads, %0d of them returned while the engine was still busy", n_rd, n_early);
      check("frame rows came free during the job", n_early > 10);
      cpu_read32(32'h087f_f5c0, rd, "renderer globals");
      check("globals read only after the engine is done", !dut.bg_busy);
    end
    cpu_read32(32'h1000_0224, rd, "wait for this job");
    check("engine idle", rd[0] == 1'b0);
    t1 = $time;
    $display("other traffic: %0d video reads, %0d DCS reads", vid_n, dcs_n);
    $display("render: %0d cycles = %0.2f ms at 50 MHz", (t1 - t0) / 20, (t1 - t0) / 20.0 / 50000.0);
    cpu_read32(32'h1000_0228, rd, "error flags");
    check("engine error flags clear", rd[7:0] == 8'd0);
    ov_check;
    $writememh("build/sim/ki2/vram_out.hex", mem, 0, 32'h3_ffff);
    $writememh("build/sim/ki2/ram_out.hex", mem, 32'h8_0000, 32'h47_ffff);
    $display("== %0d failure(s)", errors);
    $finish;
  end
endmodule

`default_nettype wire
