// SPDX-License-Identifier: GPL-3.0-only
`timescale 1ns/1ps
`default_nettype none

// Instruction-cache fill path for the KI1 background accelerator's stub.
//
// ki_bg_accel replaces 128 bytes of the game's background routine at
// 0x0803_0BA0 with a 32-instruction stub, served by the bridge out of
// bg_stub_qword() instead of SDRAM. The stub is CODE: it reaches the CPU as an
// I-cache line fill, so it has to obey the same handshake a fill from SDRAM
// does - cpu_grant to start the fill, four qwords on cpu_cache_data, and
// cpu_done no later than the last one (cpu_instrcache.vhd: fill_grant starts
// the beats and writes the tag valid at ram_done whether or not anything was
// written).
//
// This bench drives that handshake the way cpu_instrcache does and fails if the
// line is marked valid without its four qwords. It needs no game data: the two
// lines it fetches are transcribed from a running KI1 v1.5D (the signature line
// 0x0803_0B80 and the stub's first line 0x0803_0BA0).

module tb_bg_stub;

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
  localparam int MEM_WORDS = 1 << 22;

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
    .video_words(3'd0),
    .video_data(video_data), .video_data_valid(video_data_valid),
    .video_done(video_done),
    .dcs_rom_request(1'b0), .dcs_rom_address(19'd0),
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
      while (!cpu_done && (timeout < 2000)) begin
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
      while (!cpu_done && (timeout < 2000)) begin
        @(negedge clk);
        timeout = timeout + 1;
      end
      data = cpu_data_read[31:0];
      check({name, ": load completed"}, cpu_done);
    end
  endtask


  task automatic load_line(input logic [31:0] addr, input logic [31:0] words [0:7]);
    automatic int w = word_of(addr);
    for (int k = 0; k < 8; k++) begin
      mem[w + 2*k]     = words[k][15:0];
      mem[w + 2*k + 1] = words[k][31:16];
    end
  endtask

  // ---------------------------------------------------------------- the test
  logic [31:0] rd;

  initial begin
    $display("== tb_bg_stub: I-cache fill for the ki_bg_accel stub");

    // Every word the test does not load reads back as 0xDEAD, a value that
    // appears nowhere in the stub, so an unwritten line cannot pass by
    // accident and a stale one cannot be mistaken for a served one.
    for (int i = 0; i < MEM_WORDS; i++) mem[i] = 16'hdead;

    // 0x0803_0B80: the signature line, as KI1 v1.5D has it in RAM. Its last
    // word is 0x27BD_FFF8, which is what arms the overlay.
    begin : sig_line
      automatic int w = word_of(32'h0803_0b80);
      mem[w+0]=16'hb820; mem[w+1]=16'h0297; mem[w+2]=16'hc2e7; mem[w+3]=16'h0e00;
      mem[w+4]=16'ha025; mem[w+5]=16'h0000; mem[w+6]=16'h0000; mem[w+7]=16'h8fbf;
      mem[w+8]=16'h0008; mem[w+9]=16'h27bd; mem[w+10]=16'h0008; mem[w+11]=16'h03e0;
      mem[w+12]=16'h0000; mem[w+13]=16'h0000; mem[w+14]=16'hfff8; mem[w+15]=16'h27bd;
    end

    // 0x0803_0BA0..0x0803_0C1F: the real code the stub replaces, four lines.
    begin : real_code
      automatic int w = word_of(32'h0803_0ba0);
      mem[w+0]=16'h0008; mem[w+1]=16'h2b61; mem[w+2]=16'h0002; mem[w+3]=16'h1420;
      mem[w+4]=16'h0000; mem[w+5]=16'hafbf; mem[w+6]=16'h0008; mem[w+7]=16'h241b;
      mem[w+8]=16'h8803; mem[w+9]=16'h3c14; mem[w+10]=16'hd880; mem[w+11]=16'h001b;
      mem[w+12]=16'h0c68; mem[w+13]=16'h2694; mem[w+14]=16'h7bde; mem[w+15]=16'h3c16;
      w = word_of(32'h0803_0bc0);
      mem[w+0]=16'hd822; mem[w+1]=16'h029b; mem[w+2]=16'h7bde; mem[w+3]=16'h36d6;
      mem[w+4]=16'ha03c; mem[w+5]=16'h0016; mem[w+6]=16'h0421; mem[w+7]=16'h3c1e;
      mem[w+8]=16'hb025; mem[w+9]=16'h02d4; mem[w+10]=16'h0421; mem[w+11]=16'h37de;
      mem[w+12]=16'ha03c; mem[w+13]=16'h001e; mem[w+14]=16'hf025; mem[w+15]=16'h03d4;
      w = word_of(32'h0803_0be0);
      mem[w+0]=16'h0002; mem[w+1]=16'h3c14; mem[w+2]=16'h5800; mem[w+3]=16'h3694;
      mem[w+4]=16'h1820; mem[w+5]=16'h0354; mem[w+6]=16'h0007; mem[w+7]=16'h3054;
      mem[w+8]=16'haa40; mem[w+9]=16'h0014; mem[w+10]=16'ha1c0; mem[w+11]=16'h0014;
      mem[w+12]=16'ha020; mem[w+13]=16'h0295; mem[w+14]=16'hd020; mem[w+15]=16'h0354;
      w = word_of(32'h0803_0c00);
      mem[w+0]=16'h1025; mem[w+1]=16'h0000; mem[w+2]=16'ha0c2; mem[w+3]=16'h0002;
      mem[w+4]=16'ha0c0; mem[w+5]=16'h0014; mem[w+6]=16'haa40; mem[w+7]=16'h0014;
      mem[w+8]=16'ha1c0; mem[w+9]=16'h0014; mem[w+10]=16'ha020; mem[w+11]=16'h0295;
      mem[w+12]=16'he022; mem[w+13]=16'h0394; mem[w+14]=16'ha0c2; mem[w+15]=16'h0002;
    end

    // One line past the stub (0x0803_0C20): a known pattern that must come
    // through unchanged, so the overlay cannot overrun its 128 bytes.
    begin : past_stub
      automatic int w = word_of(32'h0803_0c20);
      for (int k = 0; k < 16; k++) mem[w+k] = 16'h1111 * (k + 1);
    end

    reset = 1'b1;
    repeat (8) @(negedge clk);
    reset = 1'b0;
    repeat (4) @(negedge clk);

    // 1. The signature line is an ordinary SDRAM fill. Reading it is what arms
    //    the overlay, so it must still deliver the game's own code.
    do_fill(32'h0803_0b80, "signature line",
            64'h0e00c2e70297b820, 64'h8fbf00000000a025,
            64'h03e0000827bd0008, 64'h27bdfff800000000);

    // 2. The stub's first line. This is the one that has to arrive as code.
    do_fill(32'h0803_0ba0, "stub line 0",
            64'h8c890224_3c04b000, 64'h34090200_3c088000,
            64'h2529ffff_bd010000, 64'h25080020_1520fffd);

    // 3. The stub's last line: proves the line index, not just the first line.
    do_fill(32'h0803_0c00, "stub line 3",
            64'h26f704b0_05000004, 64'h25292a30_44090000,
            64'h4404a000_44890000, 64'h27bd0008_03e00008);

    // 4. One line past the stub: real memory, not the overlay.
    do_fill(32'h0803_0c20, "past the stub",
            64'h4444333322221111, 64'h8888777766665555,
            64'hccccbbbbaaaa9999, 64'h1110ffffeeeedddd);  // 16'h1111 * 16 truncates to 16'h1110

    // 4b. V244: the same arming with the signature's beat - the last one -
    //     arriving a clock late. Reset clears the arming; the stub's line
    //     must still come back as the stub, not as the game's code.
    reset = 1'b1;
    repeat (4) @(negedge clk);
    reset = 1'b0;
    repeat (4) @(negedge clk);
    gap_beat = 7;
    do_fill(32'h0803_0b80, "signature line, late last beat",
            64'h0e00c2e70297b820, 64'h8fbf00000000a025,
            64'h03e0000827bd0008, 64'h27bdfff800000000);
    gap_beat = -1;
    do_fill(32'h0803_0ba0, "stub line 0 after a late signature beat",
            64'h8c890224_3c04b000, 64'h34090200_3c088000,
            64'h2529ffff_bd010000, 64'h25080020_1520fffd);

    // 4c. V244: arming from the replaced line itself, with line 0x0803_0B80
    //     never fetched (hardware: a KI1 boot straight into a fight ran with
    //     the stub never armed). The first fill of 0x0803_0BA0 is the game's
    //     own code; it arms the stub, and the next fill is the stub.
    reset = 1'b1;
    repeat (4) @(negedge clk);
    reset = 1'b0;
    repeat (4) @(negedge clk);
    do_fill(32'h0803_0ba0, "0BA0 before arming: the game's code",
            64'h14200002_2b610008, 64'h241b0008_afbf0000,
            64'h001bd880_3c148803, 64'h3c167bde_26940c68);
    do_fill(32'h0803_0ba0, "0BA0 after arming by its own code: the stub",
            64'h8c890224_3c04b000, 64'h34090200_3c088000,
            64'h2529ffff_bd010000, 64'h25080020_1520fffd);

    // 4d. V246: a CPU write into the replaced lines (an overlay load)
    //     disarms; the next fill of 0x0803_0BA0 is the game's code again,
    //     and it re-arms from it.
    cpu_write32(32'h0803_0bb0, 32'h0000_0000, "write into the stub range");
    do_fill(32'h0803_0ba0, "0BA0 after a write into it: the game's code",
            64'h14200002_2b610008, 64'h241b0008_afbf0000,
            64'h001bd880_00000000, 64'h3c167bde_26940c68);
    do_fill(32'h0803_0ba0, "0BA0 re-armed: the stub",
            64'h8c890224_3c04b000, 64'h34090200_3c088000,
            64'h2529ffff_bd010000, 64'h25080020_1520fffd);

    // 5. The MMIO window the stub writes its arguments to. Register 0 is
    //    $f0, the bit-stream pointer: store and read it back.
    cpu_write32(32'h1000_0200, 32'h1234_5678, "mmio store");
    cpu_read32 (32'h1000_0200, rd, "mmio load");
    check("mmio: register 0 reads back what was stored", rd == 32'h1234_5678);
    if (rd != 32'h1234_5678) $display("      got %08h", rd);

    // 6. V243: scanout keeps the bridge while the CPU sits on the stub's WAIT
    //    load. On hardware the load aged past the CPU starvation guard at
    //    once, the guard locked scanout out for the whole accelerator run, and
    //    the top ~120 lines of every frame came out black. A whole-screen
    //    uncompressed copy (k = 0), checked for its pixels too.
    begin : accel_vs_scanout
      automatic int src = word_of(32'h0810_0000);
      automatic int dst = 32'h0003_0000 >> 1;  // KI_STORE_LOW + 0x30000
      automatic int vid_during = 0;
      automatic int busy_cycles = 0;
      automatic int timeout = 0;
      automatic bit bad_px = 0;
      for (int i = 0; i < 320*240; i++) mem[src + i] = i[15:0] ^ 16'h5a5a;

      cpu_write32(32'h1000_0208, 32'h8810_0000, "accel: tile base");
      cpu_write32(32'h1000_020c, 32'h8000_0000, "accel: mode = uncompressed");
      cpu_write32(32'h1000_0210, 32'h8003_0000, "accel: src fb");
      cpu_write32(32'h1000_0214, 32'h8811_0000, "accel: depth map");
      cpu_write32(32'h1000_0218, 32'h8003_0000, "accel: dst");
      cpu_write32(32'h1000_021c, 32'h0000_0000, "accel: k = 0");
      cpu_write32(32'h1000_0220, 32'h0000_0000, "accel: yscroll = 0");
      cpu_write32(32'h1000_0224, 32'h0000_0000, "accel: GO");

      // The stub's WAIT load, left outstanding.
      @(negedge clk);
      cpu_address = 32'h1000_0224; cpu_rnw = 1'b1; cpu_req64 = 1'b0;
      cpu_size = 3'd2; cpu_request = 1'b1;
      @(negedge clk);
      cpu_request = 1'b0;

      // Scanout asks for a line chunk the whole time; count what it gets
      // while the accelerator is still busy.
      video_address = 28'h006_0000;
      video_request = 1'b1;
      while (!cpu_done && (timeout < 2_000_000)) begin
        @(negedge clk);
        timeout = timeout + 1;
        if (dut.bg_busy) busy_cycles = busy_cycles + 1;
        if (video_done && dut.bg_busy) vid_during = vid_during + 1;
      end
      video_request = 1'b0;
      $display("---- accelerator busy %0d cycles, scanout served %0d times meanwhile",
               busy_cycles, vid_during);
      check("accel: WAIT load completes when the accelerator does", cpu_done);
      // One 16-word video burst per ~20 cycles is what an idle bridge gives;
      // anything near zero is the lock-out.
      check("accel: scanout is served while the CPU waits on WAIT",
            vid_during > busy_cycles / 200);
      for (int y = 0; y < 240; y += 37)
        for (int x = 0; x < 320; x += 53)
          if (mem[dst + y*320 + x] !== (((y*320 + x) & 16'hffff) ^ 16'h5a5a))
            bad_px = 1;
      check("accel: uncompressed copy lands in the framebuffer", !bad_px);

      // 6b. Async FMV/parallax band fence: GO returns with engine running,
      //     a load to an unwritten row is held until dst_cur advances past it,
      //     and completes before the whole frame finishes (bg_busy still 1).
      begin : accel_async_fence
        automatic logic [31:0] held_addr = 32'h0003_0000 + 32'd200 * 32'd640 + 32'd64;
        automatic bit held_ok = 1;
        automatic int t2 = 0;

        cpu_write32(32'h1000_020c, 32'h8000_0000, "async: mode = uncompressed");
        cpu_write32(32'h1000_0218, 32'h8003_0000, "async: dst");
        cpu_write32(32'h1000_0220, 32'h0000_0000, "async: yscroll = 0");
        cpu_write32(32'h1000_0224, 32'h0000_0000, "async: GO");
        @(negedge clk);
        check("async: engine still busy after GO", dut.bg_busy);

        // Issue a load to row 200: must be held by dst_cur until band 25 finishes.
        @(negedge clk);
        cpu_address = held_addr; cpu_rnw = 1'b1; cpu_req64 = 1'b0;
        cpu_size = 3'd2; cpu_request = 1'b1;
        @(negedge clk);
        cpu_request = 1'b0;
        while (!cpu_done && (t2 < 2_000_000)) begin
          @(negedge clk);
          t2 = t2 + 1;
          if (cpu_done && (dut.u_bg_accel.dst_cur[28:0] <= held_addr[28:0]))
            held_ok = 0;
        end
        check("async: load to row 200 waits until band 25 is written", held_ok && cpu_done);
        check("async: load to row 200 completes before whole frame finishes", dut.bg_busy);

        // Wait for engine to finish cleanly before next test.
        while (dut.bg_busy && (t2 < 4_000_000)) begin
          @(negedge clk);
          t2 = t2 + 1;
        end
        check("async: engine finishes cleanly", !dut.bg_busy);
      end
    end


    // 7. V249: KI1's sky copy, 0x88018C98, handed to the panorama mode.
    //    7a: the eight lines arm from 0x0801_8D60's own code and are then
    //    served patched; 7b/7c: the copy itself, wrap and no wrap, runs
    //    without the CPU waiting, while a CPU access to a row it has not
    //    written yet is held until it has, and scanout keeps going.
    begin : pano
      automatic int    W = 600;
      automatic int    src = word_of(32'h0820_0000);
      automatic int    dst_y = 75, rows = 104;
      automatic logic [31:0] v1 = 32'h8820_0000;
      automatic logic [31:0] v0 = 32'h8003_0000 + dst_y*640;
      automatic int    timeout, vid_during, busy_cycles;
      automatic bit    bad_px;
      automatic logic [31:0] held_addr;
      automatic bit    held_ok;
      load_line(32'h08018d60, '{32'h24c6fec0, 32'h00063040, 32'h240a0014, 32'h00004012, 32'h00084040, 32'h00681821, 32'h01402025, 32'h6865000f});
      load_line(32'h08018d80, '{32'h6c650008, 32'h2484ffff, 32'h24420020, 32'hfc45ffe0, 32'h68650017, 32'h6c650010, 32'h24630020, 32'hfc45ffe8});
      load_line(32'h08018da0, '{32'h6865ffff, 32'h6c65fff8, 32'hfc45fff0, 32'h68650007, 32'h6c650000, 32'h1480fff1, 32'hfc45fff8, 32'h24e7ffff});
      load_line(32'h08018dc0, '{32'h14e0ffed, 32'h00661821, 32'h8fbf0000, 32'h8faa0004, 32'h8fab0008, 32'h8fac000c, 32'h03e00008, 32'h27bd0010});
      load_line(32'h08018e20, '{32'h00a09025, 32'h00052840, 32'h000b5840, 32'h000c6040, 32'h00832021, 32'h1140001b, 32'h00a32821, 32'h01207025});
      load_line(32'h08018e40, '{32'h6886000f, 32'h6c860008, 32'h25ceffff, 32'h24420008, 32'h24840008, 32'h15c0fffa, 32'hfc46fff8, 32'h008b2021});
      load_line(32'h08018e60, '{32'h01407025, 32'h68a6000f, 32'h6ca60008, 32'h25ceffff, 32'h24420008, 32'h24a50008, 32'h15c0fffa, 32'hfc46fff8});
      load_line(32'h08018e80, '{32'h24e7ffff, 32'h14e0ffed, 32'h00ac2821, 32'h8fbf0000, 32'h8faa0004, 32'h8fab0008, 32'h8fac000c, 32'h03e00008});
      reset = 1'b1;
      repeat (4) @(negedge clk);
      reset = 1'b0;
      repeat (4) @(negedge clk);
      do_fill(32'h0801_8d60, "sky 8D60 before arming: the game's code",
              64'h00063040_24c6fec0, 64'h00004012_240a0014, 64'h00681821_00084040, 64'h6865000f_01402025);
      do_fill(32'h0801_8d60, "sky 8D60 armed: patched",
              64'h00063040_24c6fec0, 64'h00004012_240a0014, 64'h00681821_00084040, 64'h8d040224_3c08b000);
      do_fill(32'h0801_8da0, "sky 8DA0 armed: patched",
              64'had0b0228_ad030208, 64'had060210_ad00022c, 64'had070214_ad020218, 64'had00023c_0a006372);
      do_fill(32'h0801_8e80, "sky 8E80 armed: patched",
              64'h00000000_00000000, 64'h8fbf0000_00000000, 64'h8fab0008_8faa0004, 64'h03e00008_8fac000c);
      do_fill(32'h0801_8ea0, "sky 8EA0: past the patch, the game's code",
              64'hdeaddead_deaddead, 64'hdeaddead_deaddead,
              64'hdeaddead_deaddead, 64'hdeaddead_deaddead);

      // The panorama: rows of W+4 pixels, the last four repeating the first.
      for (int r = 0; r < rows; r++)
        for (int c = 0; c < W + 4; c++)
          mem[src + r*(W+4) + c] = {r[7:0], 8'h00} ^ ((c % W) * 16'd37);

      for (int pass = 0; pass < 2; pass++) begin
        // The routine's arithmetic, as the game runs it before each loop.
        automatic int a0 = (pass == 0) ? 450 : 100;   // wrap, then no wrap
        automatic int t0 = W - a0;
        automatic int n1 = (pass == 0) ? (t0 >> 2) + 1 : 80;
        automatic int n2 = 80 - n1;
        automatic logic [31:0] p1 = v1 + a0*2;
        automatic logic [31:0] p2 = v1 + (4*n1 - t0)*2;
        automatic logic [31:0] s1 = ((W + 4) - 4*n1) * 2;
        automatic logic [31:0] s2 = ((W + 4) - 4*n2) * 2;
        automatic string nm = (pass == 0) ? "sky wrap" : "sky no wrap";
        for (int i = 0; i < (rows + 2)*320; i++) mem[(32'h30000 >> 1) + (dst_y - 1)*320 + i] = 16'hdead;
        cpu_write32(32'h1000_0200, p1, {nm, ": P1"});
        cpu_write32(32'h1000_0208, p2, {nm, ": P2"});
        cpu_write32(32'h1000_0228, n1, {nm, ": N1"});
        cpu_write32(32'h1000_022c, n2, {nm, ": N2"});
        cpu_write32(32'h1000_0210, s1, {nm, ": S1"});
        cpu_write32(32'h1000_0218, v0, {nm, ": dst"});
        cpu_write32(32'h1000_0214, rows, {nm, ": rows"});
        cpu_write32(32'h1000_023c, s2, {nm, ": S2 + GO"});
        repeat (3) @(negedge clk);
        check({nm, ": GO returns with the copy still running"}, dut.bg_busy);

        // A load from the copy's last row: held until that row is written.
        held_addr = 32'h0003_0000 + (dst_y + rows - 1)*640 + 64;
        @(negedge clk);
        cpu_address = held_addr; cpu_rnw = 1'b1; cpu_req64 = 1'b0;
        cpu_size = 3'd2; cpu_request = 1'b1;
        @(negedge clk);
        cpu_request = 1'b0;
        video_address = 28'h006_0000;
        video_request = 1'b1;
        timeout = 0; vid_during = 0; busy_cycles = 0; held_ok = 1;
        while (dut.bg_busy && (timeout < 4_000_000)) begin
          @(negedge clk);
          timeout = timeout + 1;
          busy_cycles = busy_cycles + 1;
          if (video_done) vid_during = vid_during + 1;
          if (cpu_done && (dut.u_bg_accel.dst_cur[28:0] <= held_addr[28:0]))
            held_ok = 0;
        end
        video_request = 1'b0;
        while (!cpu_done && (timeout < 4_000_000)) begin
          @(negedge clk);
          timeout = timeout + 1;
        end
        $display("---- %s: busy %0d cycles, scanout served %0d times meanwhile",
                 nm, busy_cycles, vid_during);
        check({nm, ": the copy finishes"}, !dut.bg_busy);
        check({nm, ": a load from an unwritten row waits for it"}, held_ok && cpu_done);
        check({nm, ": scanout is served while it runs"}, vid_during > busy_cycles / 200);
        bad_px = 0;
        for (int r = 0; r < rows; r++)
          for (int x = 0; x < 320; x++) begin
            automatic int c = (x < 4*n1) ? (a0 + x) : (x - t0);
            automatic logic [15:0] want = mem[src + r*(W+4) + c];
            if (mem[(32'h30000 >> 1) + (dst_y + r)*320 + x] !== want) begin
              if (!bad_px)
                $display("      row %0d x %0d: got %04h want %04h", r, x,
                         mem[(32'h30000 >> 1) + (dst_y + r)*320 + x], want);
              bad_px = 1;
            end
          end
        check({nm, ": every pixel of every row"}, !bad_px);
        check({nm, ": rows above and below untouched"},
              (mem[(32'h30000 >> 1) + (dst_y - 1)*320 + 5] === 16'hdead) &&
              (mem[(32'h30000 >> 1) + (dst_y + rows)*320 + 5] === 16'hdead));
      end
    end

    // ------------------------------------------------------------------
    // V250: KI1's floor span routines handed to the triangle queue. The
    // entry lines are patched once their own code has been seen, the stub
    // is served at 0x0FFF_F000, and one frame of Orchid's rooftop floor,
    // queued as the stub queues it, must leave the framebuffer exactly as
    // the routines do (tests/sim/gen_floor_ref.py runs them).
    begin : floor
      localparam int NCMD_MAX = 256;
      logic [31:0] cmds [0:NCMD_MAX*12-1];
      logic [15:0] want_fb [0:(32'h7d800 - 32'h30000)/2 - 1];
      int ncmd, bad, first_bad, cyc, timeout;
      bit  fb_read_held;
      logic [31:0] d;

      for (int i = 0; i < NCMD_MAX*12; i++) cmds[i] = 32'hffff_ffff;
      $readmemh("build/sim/obj_bg_stub/floor_cmds.hex", cmds);
      $readmemh("build/sim/obj_bg_stub/floor_fb.hex", want_fb);
      ncmd = 0;
      while ((ncmd < NCMD_MAX) && (cmds[ncmd*12 + 11] != 32'hffff_ffff)) ncmd++;

      for (int a = 32'h30000; a < 32'h7d800; a += 2) mem[a >> 1] = 16'hdead;
      for (int a = 32'h0860_f000; a < 32'h0861_0000; a += 2)
        mem[word_of(a)] = 16'(((longint'(word_of(a)) * 40503) >> 5) & 16'hffff);
      for (int a = 32'h0803_5000; a < 32'h0803_6000; a += 2)
        mem[word_of(a)] = 16'(((longint'(word_of(a)) * 40503) >> 5) & 16'hffff);

      load_line(32'h0801c740, '{32'h27bdfffc, 32'h28e100f0, 32'h14200002, 32'hafbf0000,
                                32'h240700ef, 32'h24e70001, 32'h00a7082a, 32'h1020002c});
      load_line(32'h0801c820, '{32'h27bdfffc, 32'h28e100f0, 32'h14200002, 32'hafbf0000,
                                32'h240700ef, 32'h24e70001, 32'h00a7082a, 32'h1020002c});
      do_fill(32'h0801c740, "floor C740 before arming: the game's code",
              64'h28e100f0_27bdfffc, 64'hafbf0000_14200002,
              64'h24e70001_240700ef, 64'h1020002c_00a7082a);
      do_fill(32'h0801c740, "floor C740 armed: to the stub, t5 = 0",
              64'h340d0000_0bfffc00, 64'hafbf0000_14200002,
              64'h24e70001_240700ef, 64'h1020002c_00a7082a);
      do_fill(32'h0801c820, "floor C820 before arming: the game's code",
              64'h28e100f0_27bdfffc, 64'hafbf0000_14200002,
              64'h24e70001_240700ef, 64'h1020002c_00a7082a);
      do_fill(32'h0801c820, "floor C820 armed: to the stub, t5 = 1",
              64'h340d0001_0bfffc00, 64'hafbf0000_14200002,
              64'h24e70001_240700ef, 64'h1020002c_00a7082a);
      do_fill(32'h0fff_f000, "floor stub line 0",
              64'h14200002_28e100f0, 64'h240700ef_00000000,
              64'h00e57023_24e70001, 64'h00000000_19c00027);
      cpu_write32(32'h0801_c780, 32'h0, "floor: a store into the routine");
      do_fill(32'h0801c740, "floor C740 after a store into it: the game's code",
              64'h28e100f0_27bdfffc, 64'hafbf0000_14200002,
              64'h24e70001_240700ef, 64'h1020002c_00a7082a);

      // The queue: each store may wait while it is full.
      cyc = 0;
      for (int c = 0; c < ncmd; c++)
        for (int k = 0; k < 12; k++) begin
          automatic logic [31:0] a = (k == 11) ? 32'h1000_027c : (32'h1000_0240 + 4*k);
          wait (!cpu_done);
          @(negedge clk);
          cpu_address = a; cpu_rnw = 1'b0; cpu_req64 = 1'b0; cpu_size = 3'd2;
          cpu_data_write = {32'd0, cmds[c*12 + k]}; cpu_write_mask = 8'hff;
          cpu_request = 1'b1;
          @(negedge clk);
          cpu_request = 1'b0;
          timeout = 0;
          while (!cpu_done && (timeout < 400_000)) begin
            @(negedge clk);
            timeout++; cyc++;
          end
          if (!cpu_done) begin
            check("floor: a queue store completes", 1'b0);
            c = ncmd; break;
          end
        end
      // A framebuffer load waits for every queued triangle.
      fb_read_held = dut.bg_tri_active;
      wait (!cpu_done);
      @(negedge clk);
      cpu_address = 32'h0003_0000; cpu_rnw = 1'b1; cpu_req64 = 1'b0; cpu_size = 3'd2;
      cpu_request = 1'b1;
      @(negedge clk);
      cpu_request = 1'b0;
      timeout = 0;
      while (!cpu_done && (timeout < 4_000_000)) begin
        @(negedge clk);
        timeout++;
      end
      check("floor: a framebuffer load waits for every queued triangle",
            fb_read_held && cpu_done && !dut.bg_tri_active);
      $display("---- floor: the load waited %0d cycles", timeout);
      timeout = 0;
      while ((dut.bg_tri_active || dut.bg_busy) && (timeout < 4_000_000)) begin
        @(negedge clk);
        timeout++;
      end
      $display("---- floor: %0d triangles, done %0d cycles after the last store (%0d spent in stores)",
               ncmd, timeout, cyc);
      check("floor: every triangle drawn", !dut.bg_tri_active && !dut.bg_busy && ncmd == 135);
      bad = 0; first_bad = -1;
      for (int i = 0; i < (32'h7d800 - 32'h30000)/2; i++)
        if (mem[(32'h30000 >> 1) + i] !== want_fb[i]) begin
          if (bad < 8)
            $display("      fb byte %05h: got %04h want %04h", 32'h30000 + 2*i,
                     mem[(32'h30000 >> 1) + i], want_fb[i]);
          bad++;
        end
      $display("---- floor: %0d framebuffer pixels differ", bad);
      check("floor: the framebuffer is the routines' to the pixel", bad == 0);
    end

    // ---- Mode 6/7: Textured 64x64 Polygon (0x8801B9AC L->R & 0x8801BAEC R->L)
    for (int dir = 0; dir < 2; dir++) begin
      logic [15:0] ref_fb [0:12*320-1];
      int bad, timeout;
      // 64x64 texture at 0x8812_0000 with row shift fp = 8 (256 bytes/row!)
      logic [31:0] tex_va = 32'h8812_0000;
      int fp = 8;
      for (int tr = 0; tr < 64; tr++)
        for (int tc = 0; tc < 64; tc++) begin
          automatic int ti = ki_board_pkg::ki_storage_address(32'h0812_0000 + (tr << fp) + tc * 2) >> 1;
          mem[ti] = 16'((tr * 513 + tc * 17 + 16'h0421) & 16'h7fff);
        end
      for (int r = 0; r < 12; r++)
        for (int c = 0; c < 320; c++) begin
          automatic int fi = (32'h33000 + r * 640 + c * 2) >> 1;
          mem[fi] = 16'h1111;
          ref_fb[r * 320 + c] = 16'h1111;
        end
      begin
        automatic logic signed [31:0] xl   = dir ? 32'h0142_6000 : 32'hfffe_6000; // tests R>319 (dir=1) and L<0 (dir=0) + frac!
        automatic logic signed [31:0] xr   = dir ? 32'h0128_2000 : 32'h001c_2000;
        automatic logic signed [31:0] dxl  = dir ? -32'h0001_4000 : 32'h0001_4000;
        automatic logic signed [31:0] dxr  = dir ? -32'h0000_8000 : 32'h0000_8000;
        automatic logic signed [31:0] u0   = 32'h0050_0000;
        automatic logic signed [31:0] v0   = 32'h0030_0000;
        automatic logic signed [31:0] du   = dir ? -32'h0018_3456 : 32'h0018_3456;
        automatic logic signed [31:0] dv   = dir ?  32'h000c_1234 : -32'h000c_1234;
        automatic logic signed [31:0] dur  = 32'h0007_0000;
        automatic logic signed [31:0] dvr  = 32'h0011_0000;
        // Exact MIPS reference model
        automatic logic signed [31:0] cxl = xl, cxr = xr, cu = u0, cv = v0;
        for (int r = 0; r < 12; r++) begin
          automatic int L = cxl >>> 16;
          automatic int R = cxr >>> 16;
          automatic logic signed [63:0] frac = {48'd0, cxl[15:0]};
          automatic logic signed [31:0] su = cu, sv = cv;
          if (!dir) begin
            if (L <= 319 && R >= 0) begin
              automatic int lo = (L < 0) ? 0 : L;
              automatic int hi = (R > 319) ? 319 : R;
              if (L < 0) begin
                su = su + (-L) * du;
                sv = sv + (-L) * dv;
              end
              su = su - 32'((frac * du) >>> 16);
              sv = sv - 32'((frac * dv) >>> 16);
              for (int x = lo; x <= hi; x++) begin
                automatic int uu = (su >>> 20) & 63;
                automatic int vv = (sv >>> 20) & 63;
                automatic int ti = ki_board_pkg::ki_storage_address(32'h0812_0000 + (vv << fp) + uu * 2) >> 1;
                ref_fb[r * 320 + x] = mem[ti];
                su = su + du;
                sv = sv + dv;
              end
            end
          end else begin
            if (R <= 319 && L >= 0) begin
              automatic int lo = (R < 0) ? 0 : R;
              automatic int hi = (L > 319) ? 319 : L;
              if (L > 319) begin
                su = su + (L - 319) * du;
                sv = sv + (L - 319) * dv;
              end
              su = su + 32'((frac * du) >>> 16);
              sv = sv + 32'((frac * dv) >>> 16);
              for (int x = hi; x >= lo; x--) begin
                automatic int uu = (su >>> 20) & 63;
                automatic int vv = (sv >>> 20) & 63;
                automatic int ti = ki_board_pkg::ki_storage_address(32'h0812_0000 + (vv << fp) + uu * 2) >> 1;
                ref_fb[r * 320 + x] = mem[ti];
                su = su + du;
                sv = sv + dv;
              end
            end
          end
          cxl = cxl + dxl; cxr = cxr + dxr; cu = cu + dur; cv = cv + dvr;
        end
        cpu_write32(32'h1000_0240, xl,            "tex: xl");
        cpu_write32(32'h1000_0244, xr,            "tex: xr");
        cpu_write32(32'h1000_0248, dxl,           "tex: dxl");
        cpu_write32(32'h1000_024c, dxr,           "tex: dxr");
        cpu_write32(32'h1000_0250, dur,           "tex: dur");
        cpu_write32(32'h1000_0254, du,            "tex: du");
        cpu_write32(32'h1000_0258, u0,            "tex: u0");
        cpu_write32(32'h1000_025c, tex_va,        "tex: gp");
        cpu_write32(32'h1000_0260, 32'h8003_3000, "tex: row0 VA");
        cpu_write32(32'h1000_0264, 32'd0,         "tex: y0");
        cpu_write32(32'h1000_0268, 32'd12,        "tex: rows");
        cpu_write32(32'h1000_026c, dvr,           "tex: dvr");
        cpu_write32(32'h1000_0270, dv,            "tex: dv");
        cpu_write32(32'h1000_0274, v0,            "tex: v0");
        cpu_write32(32'h1000_0278, fp,            "tex: fp");
        cpu_write32(32'h1000_027c, dir ? 32'd7 : 32'd6, "tex: enqueue");
      end
      repeat (2) @(negedge clk);
      timeout = 0;
      while ((dut.bg_tri_active || dut.bg_busy) && (timeout < 400_000)) begin
        @(negedge clk);
        timeout++;
      end
      check(dir ? "tex R->L: completes" : "tex L->R: completes", !dut.bg_tri_active && !dut.bg_busy);
      bad = 0;
      for (int r = 0; r < 12; r++)
        for (int c = 0; c < 320; c++) begin
          automatic logic [15:0] got = mem[(32'h33000 + r * 640 + c * 2) >> 1];
          if (got !== ref_fb[r * 320 + c]) begin
            if (bad < 8)
              $display("      tex dir=%0d (%0d,%0d): got %04h want %04h", dir, r, c, got, ref_fb[r*320+c]);
            bad++;
          end
        end
      $display("---- tex dir=%0d: %0d cycles, %0d pixels differ", dir, timeout, bad);
      check(dir ? "tex R->L: pixel-exact" : "tex L->R: pixel-exact", bad == 0);
    end

    // ---- Mode 3: Orchid TV 39x58 downsample (0x88016140) -------------------
    begin
      logic [15:0] ref_tv [0:39*58-1];
      int bad, timeout;
      // src = 0x8003_001E (odd 16-bit word address! fb + 30 bytes), dst = 0x8813_0002 (odd word addr!)
      for (int r = 0; r < 39; r++) begin
        for (int c = 0; c < 300; c++) begin
          automatic int si = ki_board_pkg::ki_storage_address(32'h0003_001e + r * 3840 + c * 2) >> 1;
          mem[si] = 16'((r * 97 + c * 53 + 16'h1234) & 16'h7fff);
        end
        for (int x = 0; x < 58; x++) begin
          automatic int si0 = ki_board_pkg::ki_storage_address(32'h0003_001e + r * 3840 + x * 10) >> 1;
          automatic logic [15:0] p0 = mem[si0];
          automatic logic [15:0] p1 = mem[si0 + 2];
          ref_tv[r * 58 + x] = ((p0 & 16'h7bde) >> 1) + ((p1 & 16'h7bde) >> 1);
        end
      end
      cpu_write32(32'h1000_025c, 32'h8003_001e, "tv: src VA");
      cpu_write32(32'h1000_0260, 32'h8813_0002, "tv: dst VA");
      cpu_write32(32'h1000_027c, 32'd3,         "tv: enqueue cmd=3");
      repeat (2) @(negedge clk);
      timeout = 0;
      while ((dut.bg_tri_active || dut.bg_busy) && (timeout < 400_000)) begin
        @(negedge clk);
        timeout++;
      end
      check("tv: completes", !dut.bg_tri_active && !dut.bg_busy);
      bad = 0;
      for (int r = 0; r < 39; r++)
        for (int x = 0; x < 58; x++) begin
          automatic int di = ki_board_pkg::ki_storage_address(32'h0813_0002 + r * 1928 + x * 2) >> 1;
          if (mem[di] !== ref_tv[r * 58 + x]) begin
            if (bad < 8)
              $display("      tv (%0d,%0d): got %04h want %04h", r, x, mem[di], ref_tv[r*58+x]);
            bad++;
          end
        end
      $display("---- tv: %0d cycles, %0d pixels differ", timeout, bad);
      check("tv: pixel-exact 39x58 downsample", bad == 0);
    end

    // ---- Mode 4/5: Polygon Left & Right AA edge blenders -------------------
    for (int side = 0; side < 2; side++) begin
      logic [15:0] ref_fb [0:16*320-1];
      int bad, timeout;
      logic signed [31:0] x_fp, dx_fp;
      // Init 16 rows at FB 0x0003_2000 (y = 0..15)
      for (int r = 0; r < 16; r++)
        for (int c = 0; c < 320; c++) begin
          automatic logic [15:0] v = 16'((r * 131 + c * 37 + side * 500 + 16'h0a5a) & 16'h7fff);
          mem[(32'h32000 + r * 640 + c * 2) >> 1] = v;
          ref_fb[r * 320 + c] = v;
        end
      x_fp  = 32'h000a_2000; // x = 10.125
      dx_fp = 32'h0000_5000; // +0.3125 per row -> hits all 4 weights 00,01,10,11 and even/odd x!
      // Reference model (exact MIPS semantics)
      begin
        automatic logic signed [31:0] cx = x_fp;
        for (int r = 0; r < 16; r++) begin
          automatic int ix = cx >>> 16;
          automatic logic [1:0] w = cx[15:14];
          if (r > 0 && ix >= 1 && ix <= 318) begin
            automatic logic [15:0] pself = ref_fb[r * 320 + ix];
            automatic logic [15:0] pnb   = side ? ref_fb[r * 320 + ix + 1] : ref_fb[r * 320 + ix - 1];
            automatic logic [15:0] pa    = side ? pnb : pself;
            automatic logic [15:0] pb    = side ? pself : pnb;
            if (side || w != 2'b00) begin
              case (w)
                2'b00: ref_fb[r * 320 + ix] = pa;
                2'b01: ref_fb[r * 320 + ix] = pa - ((pa >> 2) & 16'h1ce7) + ((pb >> 2) & 16'h1ce7);
                2'b10: ref_fb[r * 320 + ix] = ((pa >> 1) & 16'h3def) + ((pb >> 1) & 16'h3def);
                2'b11: ref_fb[r * 320 + ix] = pb - ((pb >> 2) & 16'h1ce7) + ((pa >> 2) & 16'h1ce7);
              endcase
            end
          end
          cx = cx + dx_fp;
        end
      end
      cpu_write32(32'h1000_0240, x_fp,        "aa: x");
      cpu_write32(32'h1000_0248, dx_fp,       "aa: dx");
      cpu_write32(32'h1000_0260, 32'h8003_2000, "aa: row0 VA");
      cpu_write32(32'h1000_0264, 32'd0,       "aa: y0");
      cpu_write32(32'h1000_0268, 32'd16,      "aa: rows");
      cpu_write32(32'h1000_027c, side ? 32'd5 : 32'd4, "aa: enqueue");
      repeat (2) @(negedge clk);
      timeout = 0;
      while ((dut.bg_tri_active || dut.bg_busy) && (timeout < 200_000)) begin
        @(negedge clk);
        timeout++;
      end
      check(side ? "aa right: completes" : "aa left: completes", !dut.bg_tri_active && !dut.bg_busy);
      bad = 0;
      for (int r = 0; r < 16; r++)
        for (int c = 0; c < 320; c++) begin
          automatic logic [15:0] got = mem[(32'h32000 + r * 640 + c * 2) >> 1];
          if (got !== ref_fb[r * 320 + c]) begin
            if (bad < 8)
              $display("      aa side=%0d (%0d,%0d): got %04h want %04h", side, r, c, got, ref_fb[r*320+c]);
            bad++;
          end
        end
      $display("---- aa side=%0d: %0d cycles, %0d pixels differ", side, timeout, bad);
      check(side ? "aa right: pixel-exact" : "aa left: pixel-exact", bad == 0);
    end

    // ---- Mode 8/9: Shallow Horizontal AA edge blenders (8801D160 / 8801D4E0)
    for (int dir = 0; dir < 2; dir++) begin
      logic [15:0] ref_fb [0:2*320-1];
      int bad, timeout;
      automatic logic [31:0] dw = 32'h0000_2800; // hits all 4 weights 00, 01, 10, 11!
      automatic int count = 25;
      automatic int x0 = dir ? 40 : 11; // odd start for L->R, even start for R->L
      for (int r = 0; r < 2; r++)
        for (int c = 0; c < 320; c++) begin
          automatic logic [15:0] v = 16'((r * 777 + c * 91 + dir * 300 + 16'h0321) & 16'h7fff);
          mem[(32'h34000 + r * 640 + c * 2) >> 1] = v;
          ref_fb[r * 320 + c] = v;
        end
      begin
        automatic logic [31:0] wacc = 32'd0;
        for (int i = 0; i < count; i++) begin
          automatic int x = dir ? (x0 - i) : (x0 + i);
          automatic logic [15:0] pb = ref_fb[0 * 320 + x]; // $8 (row 0)
          automatic logic [15:0] pa = ref_fb[1 * 320 + x]; // $9 (row 1, dst)
          case (wacc[15:14])
            2'b00: ;
            2'b01: ref_fb[1 * 320 + x] = pa - ((pa >> 2) & 16'h1ce7) + ((pb >> 2) & 16'h1ce7);
            2'b10: ref_fb[1 * 320 + x] = ((pa >> 1) & 16'h3def) + ((pb >> 1) & 16'h3def);
            2'b11: ref_fb[1 * 320 + x] = pb - ((pb >> 2) & 16'h1ce7) + ((pa >> 2) & 16'h1ce7);
          endcase
          wacc = wacc + dw;
        end
      end
      cpu_write32(32'h1000_0248, dw,                           "aah: dw");
      cpu_write32(32'h1000_025c, 32'h8003_4000 + x0 * 2,       "aah: pb VA");
      cpu_write32(32'h1000_0260, 32'h8003_4000 + 640 + x0 * 2, "aah: pa VA");
      cpu_write32(32'h1000_0268, count,                        "aah: count");
      cpu_write32(32'h1000_027c, dir ? 32'd9 : 32'd8,          "aah: enqueue");
      repeat (2) @(negedge clk);
      timeout = 0;
      while ((dut.bg_tri_active || dut.bg_busy) && (timeout < 200_000)) begin
        @(negedge clk);
        timeout++;
      end
      check(dir ? "aah R->L: completes" : "aah L->R: completes", !dut.bg_tri_active && !dut.bg_busy);
      bad = 0;
      for (int r = 0; r < 2; r++)
        for (int c = 0; c < 320; c++) begin
          automatic logic [15:0] got = mem[(32'h34000 + r * 640 + c * 2) >> 1];
          if (got !== ref_fb[r * 320 + c]) begin
            if (bad < 8)
              $display("      aah dir=%0d (%0d,%0d): got %04h want %04h", dir, r, c, got, ref_fb[r*320+c]);
            bad++;
          end
        end
      $display("---- aah dir=%0d: %0d cycles, %0d pixels differ", dir, timeout, bad);
      check(dir ? "aah R->L: pixel-exact" : "aah L->R: pixel-exact", bad == 0);
    end

    // ---- Mode 10: 3-byte/run RLE background decompressor (0x8800C920) ------
    begin
      logic [15:0] ref_rle [0:4*320-1];
      logic [7:0]  rle_bytes [0:511];
      automatic int nb = 0, bad, timeout;
      // Build 4 rows (1280 px) of RLE with runs spanning across row boundaries!
      begin
        automatic int p = 0;
        while (p < 4 * 320) begin
          automatic int len = ((p * 7 + 53) % 190) + 1;
          automatic logic [15:0] col = 16'((p * 33 + 16'h0a1b) & 16'h7fff);
          if (p + len > 4 * 320) len = 4 * 320 - p;
          rle_bytes[nb++] = len - 1;
          rle_bytes[nb++] = col[15:8];
          rle_bytes[nb++] = col[7:0];
          for (int k = 0; k < len; k++) ref_rle[p + k] = col;
          p += len;
        end
      end
      // Write rle_bytes into main RAM starting at byte 0x0814_0003 (unaligned!)
      for (int i = 0; i < nb; i++) begin
        automatic int pa = 32'h0814_0003 + i;
        automatic int wi = ki_board_pkg::ki_storage_address(pa) >> 1;
        if (pa[0]) mem[wi][15:8] = rle_bytes[i];
        else       mem[wi][7:0]  = rle_bytes[i];
      end
      cpu_write32(32'h1000_025c, 32'h8814_0003, "rle: src VA");
      cpu_write32(32'h1000_0260, 32'h8003_5004, "rle: dst VA");
      cpu_write32(32'h1000_0268, 32'd4,         "rle: rows");
      cpu_write32(32'h1000_027c, 32'd10,        "rle: enqueue");
      repeat (2) @(negedge clk);
      timeout = 0;
      while ((dut.bg_tri_active || dut.bg_busy) && (timeout < 200_000)) begin
        @(negedge clk);
        timeout++;
      end
      check("rle: completes", !dut.bg_tri_active && !dut.bg_busy);
      bad = 0;
      for (int r = 0; r < 4; r++)
        for (int c = 0; c < 320; c++) begin
          automatic logic [15:0] got = mem[(32'h35004 + r * 640 + c * 2) >> 1];
          if (got !== ref_rle[r * 320 + c]) begin
            if (bad < 8)
              $display("      rle (%0d,%0d): got %04h want %04h", r, c, got, ref_rle[r*320+c]);
            bad++;
          end
        end
      $display("---- rle: %0d cycles, %0d pixels differ", timeout, bad);
      check("rle: pixel-exact 3-byte/run decompressor", bad == 0);
    end

    // ---- Mode 11: Solid 32-bit FB fill (0x88018BC0) ------------------------
    begin
      automatic int bad = 0, timeout = 0;
      automatic logic [31:0] fill32 = 32'h5a3c_1f09;
      cpu_write32(32'h1000_025c, fill32,         "fill: 32-bit pattern");
      cpu_write32(32'h1000_0260, 32'h8003_6000,  "fill: dst VA");
      cpu_write32(32'h1000_0268, 32'd4,          "fill: rows");
      cpu_write32(32'h1000_027c, 32'd11,         "fill: enqueue");
      repeat (2) @(negedge clk);
      while ((dut.bg_tri_active || dut.bg_busy) && (timeout < 200_000)) begin
        @(negedge clk);
        timeout++;
      end
      check("fill: completes", !dut.bg_tri_active && !dut.bg_busy);
      for (int r = 0; r < 4; r++)
        for (int c = 0; c < 320; c++) begin
          automatic logic [15:0] want = c[0] ? fill32[31:16] : fill32[15:0];
          automatic logic [15:0] got  = mem[(32'h36000 + r * 640 + c * 2) >> 1];
          if (got !== want) begin
            if (bad < 8)
              $display("      fill (%0d,%0d): got %04h want %04h", r, c, got, want);
            bad++;
          end
        end
      $display("---- fill: %0d cycles, %0d pixels differ", timeout, bad);
      check("fill: pixel-exact solid 32-bit fill", bad == 0);
    end

    // ---- Mode 12: Repeat-row copy (0x8800C988) -----------------------------
    begin
      automatic int bad = 0, timeout = 0;
      for (int c = 0; c < 320; c++)
        mem[(32'h37000 + c * 2) >> 1] = 16'((c * 137 + 16'h1234) & 16'h7fff);
      cpu_write32(32'h1000_025c, 32'h8003_7000, "cpy: src row VA");
      cpu_write32(32'h1000_0260, 32'h8003_7280, "cpy: dst VA");
      cpu_write32(32'h1000_0268, 32'd3,         "cpy: repeat rows");
      cpu_write32(32'h1000_027c, 32'd12,        "cpy: enqueue");
      repeat (2) @(negedge clk);
      while ((dut.bg_tri_active || dut.bg_busy) && (timeout < 200_000)) begin
        @(negedge clk);
        timeout++;
      end
      check("cpy: completes", !dut.bg_tri_active && !dut.bg_busy);
      for (int r = 0; r < 3; r++)
        for (int c = 0; c < 320; c++) begin
          automatic logic [15:0] want = 16'((c * 137 + 16'h1234) & 16'h7fff);
          automatic logic [15:0] got  = mem[(32'h37280 + r * 640 + c * 2) >> 1];
          if (got !== want) begin
            if (bad < 8)
              $display("      cpy (%0d,%0d): got %04h want %04h", r, c, got, want);
            bad++;
          end
        end
      $display("---- cpy: %0d cycles, %0d pixels differ", timeout, bad);
      check("cpy: pixel-exact repeat-row copy", bad == 0);
    end

    // ---- Mode 13: Additive RGB555 glow blit (0x88016790) -------------------
    begin
      automatic int bad = 0, timeout = 0;
      automatic int W = 44; // 11 qwords = 44 px (tests 16 + 16 + 12 partial chunk + row boundary!)
      automatic int H = 4;
      logic [15:0] ref_add [0:4*44-1];
      for (int r = 0; r < H; r++)
        for (int c = 0; c < W; c++) begin
          automatic logic [15:0] d = 16'((r * 913 + c * 211 + 16'h2108) & 16'h7fff);
          // Make middle 16-px chunk all zeros to exercise fast-skip!
          automatic logic [15:0] s = (c >= 16 && c < 32) ? 16'h0000 :
                                     16'((r * 1331 + c * 389 + 16'h4210) & 16'h7fff);
          automatic int rr = int'(s[14:10]) + int'(d[14:10]);
          automatic int gg = int'(s[9:5])   + int'(d[9:5]);
          automatic int bb = int'(s[4:0])   + int'(d[4:0]);
          automatic int si = ki_board_pkg::ki_storage_address(32'h0815_03f8 + r * 128 + c * 2) >> 1;
          automatic int di = (32'h383f0 + r * 640 + c * 2) >> 1;
          mem[si] = s;
          mem[di] = d;
          ref_add[r * W + c] = {1'b0, (rr > 31) ? 5'd31 : rr[4:0],
                                      (gg > 31) ? 5'd31 : gg[4:0],
                                      (bb > 31) ? 5'd31 : bb[4:0]};
        end
      cpu_write32(32'h1000_0248, 32'd128,       "add: src stride");
      cpu_write32(32'h1000_024c, 32'd640,       "add: dst stride");
      cpu_write32(32'h1000_025c, 32'h8815_03f8, "add: src VA");
      cpu_write32(32'h1000_0260, 32'h8003_83f0, "add: dst VA");
      cpu_write32(32'h1000_0264, 32'(W),        "add: width words");
      cpu_write32(32'h1000_0268, 32'(H),        "add: rows");
      cpu_write32(32'h1000_027c, 32'd13,        "add: enqueue");
      repeat (2) @(negedge clk);
      while ((dut.bg_tri_active || dut.bg_busy) && (timeout < 200_000)) begin
        @(negedge clk);
        timeout++;
      end
      check("add: completes", !dut.bg_tri_active && !dut.bg_busy);
      for (int r = 0; r < H; r++)
        for (int c = 0; c < W; c++) begin
          automatic logic [15:0] got = mem[(32'h383f0 + r * 640 + c * 2) >> 1];
          if (got !== ref_add[r * W + c]) begin
            if (bad < 8)
              $display("      add (%0d,%0d): got %04h want %04h", r, c, got, ref_add[r*W+c]);
            bad++;
          end
        end
      $display("---- add: %0d cycles, %0d pixels differ", timeout, bad);
      check("add: pixel-exact RGB555 saturated blit", bad == 0);
    end

    $display("== %0s (%0d failure(s))",
             (errors == 0) ? "ALL PASS" : "FAILURES", errors);
    $finish;
  end

endmodule

`default_nettype wire
