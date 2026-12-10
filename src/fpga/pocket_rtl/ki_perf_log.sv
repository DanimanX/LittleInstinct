// SPDX-License-Identifier: GPL-3.0-only
`default_nettype none

// V245: the Perf overlay's numbers, logged to the SD card.
//
// Every 2^26 clk_core cycles (1.34 s at 50 MHz) one 32-byte record of the
// accelerator census and the stub's arming state goes into a 64-record ring
// (2 KiB, one M10K pair). APF reads the ring back through the bridge at
// LOG_BRIDGE_BASE when the core is exited and writes it to the nonvolatile
// data slot declared in data.json (Saves/), so a test run needs no photo.
//
// Record, little-endian 32-bit words (tools/read_perf_log.py decodes it):
//   w0 {seq[15:0], FP}        seq counts records since reset, from 1
//   w1 {CY, BB}               w2 {BW, BM}             w3 {BN, WB}
//   w4 {AR[7:0], DS[23:0]}    w5 MD (mode)     (AR[7:4] disarms, AR[1:0] flags)
//   w6 {armed, y[2:0], k[3:0], fills 0B80, fills 0BA0, stub served}
//   w7 SG (word read at 0x0803_0B9C)
// A record whose seq is 0 was never written.
//
// V247: a PC sample ring beside it. Every 2^(TIMER_BITS-8) clocks the PC of
// the last instruction the CPU retired is stored at sample {slot, timer's top
// 8 bits}: the 256 samples taken while record `slot` accumulates sit with it,
// so a decoder can profile exactly the records it picks (a stage, a fight).
// 16 K samples x 32 bits, 52 M10K. Read at bridge offset 0x10000 + 4*i.
// A time sample, not an instruction count: a stalled instruction is weighted
// by its stall, which is what a frame's time is spent on.
module ki_perf_log #(
  parameter int TIMER_BITS = 26   // a record every 2^TIMER_BITS clocks
) (
  input  wire         clk,          // clk_core
  input  wire         reset,
  input  wire  [95:0] perf_bg,      // {BW, CY, WB, BN, BM, BB}
  input  wire [135:0] bg_params,    // {dst, src_fb, tile_base, mode, y, k}
  input  wire  [63:0] bg_arm,       // {SG, AR}
  input  wire  [15:0] fp,
  input  wire  [31:0] prof_pc,

  input  wire         clk_74a,
  input  wire  [31:0] bridge_addr,
  input  wire         bridge_rd,
  output wire  [31:0] bridge_rd_data
);
  (* ramstyle = "M10K, no_rw_check" *) logic [31:0] ring [0:511];
  (* ramstyle = "M10K, no_rw_check" *) logic [31:0] pcs  [0:16383];

  // Unwritten records read as zero, so the decoder can tell them apart.
  initial for (int i = 0; i < 512; i++) ring[i] = 32'd0;

  logic [TIMER_BITS-1:0] timer = '0;
  logic  [5:0] slot  = 6'd0;
  logic [15:0] seq   = 16'd0;
  logic  [3:0] word  = 4'd8;      // 8 = idle

  // No snapshot register (the design is at 100 % of the LABs): each word is
  // taken from the census as it is written. The census is latched once per
  // game frame, so the eight words of a record are one frame's but for the
  // rare record whose eight cycles straddle a page flip.
  logic [31:0] wdata;
  always_comb begin
    case (word[2:0])
      3'd0: wdata = {seq, fp};
      3'd1: wdata = {perf_bg[79:64], perf_bg[15:0]};
      3'd2: wdata = {perf_bg[95:80], perf_bg[31:16]};
      3'd3: wdata = {perf_bg[47:32], perf_bg[63:48]};
      3'd4: wdata = {bg_arm[7:0], bg_params[127:104]};
      3'd5: wdata = bg_params[39:8];
      3'd6: wdata = {bg_arm[0], bg_params[6:0], bg_arm[31:8]};
      default: wdata = bg_arm[63:32];
    endcase
  end

  always_ff @(posedge clk) begin
    if (timer[TIMER_BITS-9:0] == '0)
      pcs[{slot, timer[TIMER_BITS-1 -: 8]}] <= prof_pc;
  end

  always_ff @(posedge clk) begin
    timer <= timer + 1'b1;
    if (reset) begin
      slot <= 6'd0;
      seq  <= 16'd0;
      word <= 4'd8;
    end else if (word != 4'd8) begin
      ring[{slot, word[2:0]}] <= wdata;
      if (word == 4'd7) begin
        word <= 4'd8;
        slot <= slot + 6'd1;
      end else begin
        word <= word + 4'd1;
      end
    end else if (&timer) begin
      seq  <= seq + 16'd1;
      word <= 4'd0;
    end
  end

  // Latched on bridge_rd, as pk_io answers the disk window (see its wr_buf):
  // the host samples rd_data after it has moved bridge_addr on.
  // One read register per RAM, so each infers as a plain M10K port; the
  // window bit picks between them after.
  logic [31:0] ring_q = 32'd0, pcs_q = 32'd0;
  logic        sel_pcs = 1'b0;
  always_ff @(posedge clk_74a) begin
    if (bridge_rd) begin
      ring_q  <= ring[bridge_addr[10:2]];
      pcs_q   <= pcs[bridge_addr[15:2]];
      sel_pcs <= bridge_addr[16];
    end
  end
  assign bridge_rd_data = sel_pcs ? pcs_q : ring_q;
endmodule

`default_nettype wire
