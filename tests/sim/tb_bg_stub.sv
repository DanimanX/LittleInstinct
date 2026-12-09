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
    .video_request(1'b0), .video_address(28'd0), .video_words(3'd0),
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
            64'h34090200_3c088000, 64'h2529ffff_bd010000,
            64'h25080020_1520fffd, 64'h44090000_3c08b000);

    // 3. The stub's last line: proves the line index, not just the first line.
    do_fill(32'h0803_0c00, "stub line 3",
            64'h8d090204_44890000, 64'h8d170214_44890800,
            64'h03e00008_4404a000, 64'h00000000_27bd0008);

    // 4. One line past the stub: real memory, not the overlay.
    do_fill(32'h0803_0c20, "past the stub",
            64'h4444333322221111, 64'h8888777766665555,
            64'hccccbbbbaaaa9999, 64'h1110ffffeeeedddd);  // 16'h1111 * 16 truncates to 16'h1110

    // 5. The MMIO window the stub writes its arguments to. Register 0 is
    //    $f0, the bit-stream pointer: store and read it back.
    cpu_write32(32'h1000_0200, 32'h1234_5678, "mmio store");
    cpu_read32 (32'h1000_0200, rd, "mmio load");
    check("mmio: register 0 reads back what was stored", rd == 32'h1234_5678);
    if (rd != 32'h1234_5678) $display("      got %08h", rd);

    $display("== %0s (%0d failure(s))",
             (errors == 0) ? "ALL PASS" : "FAILURES", errors);
    $finish;
  end

endmodule

`default_nettype wire
