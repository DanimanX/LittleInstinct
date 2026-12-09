// SPDX-License-Identifier: GPL-3.0-only
`default_nettype none

// V241: a small Perf overlay for release-sized builds.
//
// ki_debug_screen no longer fits beside ki_bg_accel (106 % of the 5CEBA4's
// ALMs with both), so this draws only the accelerator census and the frame
// rate, over the game, in the top-left corner: four rows of two fields,
// hex, the same 5x7 font doubled as ki_fps_overlay and the debug screen.
//
//   CY  game frame length, units of 256 cycles (one vblank ~0CEF at 50 MHz)
//   FP  game frames per 5.37 s window (013C = 60 fps, 009E = 30 fps)
//   BB  cycles ki_bg_accel was busy this frame, x256
//   BW  cycles the CPU sat on the stub's WAIT load, x256
//   BM  of BB, cycles with an accelerator SDRAM request outstanding, x256
//   BN  accelerator starts this frame (a count)
//   WB  CPU dirty-line write-backs this frame (a count)
//
// V242 probe rows, one 32-bit field each - ki_bg_accel's parameters for the
// last call, as the stub wrote them:
//
//   DS  dst_base ($k0): where the background starts in the framebuffer
//   SF  src_fb ($f5)     TB  tile_base ($f2)     MD  mode ($f4, bit 31 raw)
//   KY  {yscroll, k}: bits [6:4] yscroll, [3:0] k
//   FB  the scanout's framebuffer_base, for comparing against DS
//   SG  V244: the last word read at 0x0803_0B9C, the signature slot
//       (27BDFFF8 on KI1 v1.5D)
//   AR  V244: [31:24] fills of line 0x0803_0B80, [23:16] SDRAM fills of
//       0x0803_0BA0, [15:8] stub line 0 served, [1] armed by 0BA0, [0] armed
//
// See ki_memory_bridge_pocket.sv's perf_bg port for the exact definitions.
module ki_perf_mini (
  input  wire         clk,
  input  wire         show,
  input  wire   [9:0] h_count,
  input  wire   [9:0] v_count,
  input  wire  [95:0] perf_bg,   // {BW, CY, WB, BN, BM, BB}
  input  wire [135:0] bg_params, // {dst, src_fb, tile_base, mode, y, k}
  input  wire  [18:0] fb_base,
  input  wire  [63:0] bg_arm,
  input  wire  [15:0] fp,
  output logic        box_pixel   = 1'b0,
  output logic        glyph_pixel = 1'b0
);
  function automatic [7:0] hex_ascii(input logic [3:0] n);
    hex_ascii = (n < 4'd10) ? (8'h30 + {4'd0, n}) : (8'h37 + {4'd0, n});
  endfunction

  function automatic [34:0] glyph_bits(input logic [7:0] c);
    case (c)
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
      "C": glyph_bits={5'b01110,5'b10001,5'b10000,5'b10000,5'b10000,5'b10001,5'b01110};
      "G": glyph_bits={5'b01110,5'b10001,5'b10000,5'b10111,5'b10001,5'b10001,5'b01111};
      "R": glyph_bits={5'b11110,5'b10001,5'b10001,5'b11110,5'b10100,5'b10010,5'b10001};
      "D": glyph_bits={5'b11110,5'b10001,5'b10001,5'b10001,5'b10001,5'b10001,5'b11110};
      "E": glyph_bits={5'b11111,5'b10000,5'b10000,5'b11110,5'b10000,5'b10000,5'b11111};
      "F": glyph_bits={5'b11111,5'b10000,5'b10000,5'b11110,5'b10000,5'b10000,5'b10000};
      "M": glyph_bits={5'b10001,5'b11011,5'b10101,5'b10101,5'b10001,5'b10001,5'b10001};
      "N": glyph_bits={5'b10001,5'b11001,5'b10101,5'b10011,5'b10001,5'b10001,5'b10001};
      "P": glyph_bits={5'b11110,5'b10001,5'b10001,5'b11110,5'b10000,5'b10000,5'b10000};
      "K": glyph_bits={5'b10001,5'b10010,5'b10100,5'b11000,5'b10100,5'b10010,5'b10001};
      "S": glyph_bits={5'b01111,5'b10000,5'b10000,5'b01110,5'b00001,5'b00001,5'b11110};
      "T": glyph_bits={5'b11111,5'b00100,5'b00100,5'b00100,5'b00100,5'b00100,5'b00100};
      "W": glyph_bits={5'b10001,5'b10001,5'b10001,5'b10101,5'b10101,5'b11011,5'b10001};
      "Y": glyph_bits={5'b10001,5'b10001,5'b01010,5'b00100,5'b00100,5'b00100,5'b00100};
      ":": glyph_bits={5'b00000,5'b00100,5'b00100,5'b00000,5'b00100,5'b00100,5'b00000};
      default: glyph_bits=35'd0;
    endcase
  endfunction

  // Rows 0-3: two 16-bit fields "LL:hhhh " per row. Rows 4-9: one 32-bit
  // field "LL:hhhhhhhh". 16x16 cells.
  wire  [3:0] row  = v_count[7:4];
  wire  [4:0] col  = h_count[8:4];
  wire        wide = (row >= 4'd4);
  logic [15:0] label;
  logic [31:0] value;
  always_comb begin
    label = "  ";
    value = 32'd0;
    case ({row, wide ? 1'b0 : col[3]})
      {4'd0, 1'b0}: begin label = "CY"; value = {16'd0, perf_bg[79:64]}; end
      {4'd0, 1'b1}: begin label = "FP"; value = {16'd0, fp};             end
      {4'd1, 1'b0}: begin label = "BB"; value = {16'd0, perf_bg[15:0]};  end
      {4'd1, 1'b1}: begin label = "BW"; value = {16'd0, perf_bg[95:80]}; end
      {4'd2, 1'b0}: begin label = "BM"; value = {16'd0, perf_bg[31:16]}; end
      {4'd2, 1'b1}: begin label = "BN"; value = {16'd0, perf_bg[47:32]}; end
      {4'd3, 1'b0}: begin label = "WB"; value = {16'd0, perf_bg[63:48]}; end
      // V245: rows 4-11 (DS .. AR) moved to the SD log, ki_perf_log.sv:
      // the 32-bit muxes did not fit beside it.
      default: ;
    endcase
  end

  // Position inside the field: narrow fields start every 8 cells, wide ones
  // at cell 0 and run 11 cells.
  wire [3:0] pos    = wide ? col[3:0] : {1'b0, col[2:0]};
  wire [3:0] ndig   = wide ? 4'd8 : 4'd4;
  wire       blank  = (label == "  ") || (wide && col[4]);
  logic [7:0] character;
  always_comb begin
    if (blank)
      character = " ";
    else if (pos == 4'd0)
      character = label[15:8];
    else if (pos == 4'd1)
      character = label[7:0];
    else if (pos == 4'd2)
      character = ":";
    else if (pos < 4'd3 + ndig)
      character = hex_ascii(value[(4'd3 + ndig - 4'd1 - pos) * 4 +: 4]);
    else
      character = " ";
  end

  wire        in_box  = show && (h_count < 10'd256) && (v_count < 10'd64);
  wire [34:0] glyph   = glyph_bits(character);
  wire  [2:0] font_x  = h_count[3:1];
  wire  [2:0] font_y  = v_count[3:1];
  wire  [4:0] row_bits = (font_y < 3'd7) ? glyph[(6 - font_y) * 5 +: 5] : 5'd0;

  // Registered: the picture shifts one pixel right, which nobody will see,
  // and the font ROM stays off the video mux's timing path.
  always_ff @(posedge clk) begin
    box_pixel   <= in_box;
    glyph_pixel <= in_box && (font_x < 3'd5) && row_bits[3'd4 - font_x];
  end
endmodule

`default_nettype wire
