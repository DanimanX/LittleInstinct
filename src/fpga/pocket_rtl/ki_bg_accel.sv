// SPDX-License-Identifier: GPL-3.0-only
`default_nettype none

// Hardware accelerator for Killer Instinct 1 background FMV/parallax engine
// (replaces f_88030b9c + f_8803108c, which consume ~73% of CPU instructions
// during fights).
//
// Area-optimized for Cyclone V 5CEBA4:
//   - On-chip M10K band buffer (2560 x 16-bit = 5 KB) replaces 0x8002_CE00
//   - mem_wdata acts as a shift register (eliminates 16-way 16-bit write demux
//     and shares storage with uncompressed-mode buffering)
//   - dmap_buf written 1 byte/cycle from a 32-bit holding register (eliminates
//     4-way parallel byte-index demux into 40 bytes)
//   - Tile row writes to M10K overlap with the next SDRAM read burst (0 cycles)
//   - Compose runs at 1 pixel/cycle for both even and odd (half-pixel) blocks
module ki_bg_accel (
  input  wire          clk,
  input  wire          reset,

  // MMIO control port (0x1000_0200 .. 0x1000_023F, word-addressed by [5:2])
  input  wire          mmio_wr,
  // V250: the write is to the triangle window (0x1000_0240..0x1000_027F)
  // instead of the registers above it.
  input  wire          mmio_tri,
  input  wire   [3:0]  mmio_addr,
  input  wire  [31:0]  mmio_wdata,
  output logic [31:0]  mmio_rdata,

  // Status
  output logic         busy = 1'b0,
  // V242 probe: the call's parameters as the stub wrote them, for the
  // Perf overlay. {dst_base, src_fb, tile_base, mode, 1'b0, yscroll, k}.
  output wire  [135:0] dbg_params,
  // V249: while a panorama copy runs on its own (the CPU does not wait for
  // it), the bridge holds every CPU access to [fence_lo, fence_hi): the rows
  // of the framebuffer the copy has not finished. Physical byte addresses.
  output wire          fence_on,
  output wire   [31:0] fence_lo,
  output wire   [31:0] fence_hi,
  // V250: triangles are queued or being drawn: the bridge holds every CPU
  // access to the framebuffer pages, and every write to the registers.
  output wire          tri_active,
  // The triangle queue has no free entry: the bridge holds a write to the
  // triangle window until it has.
  output wire          tri_full,

  // SDRAM burst master port (to ki_memory_bridge_pocket arbiter)
  output logic         mem_req       = 1'b0,
  output logic         mem_wr        = 1'b0,
  output logic [24:0]  mem_word_addr = 25'd0,
  output logic  [4:0]  mem_burst     = 5'd0,
  output logic [255:0] mem_wdata     = 256'd0,
  output logic [31:0]  mem_wbe       = 32'hffff_ffff,
  input  wire          mem_ready,
  input  wire  [31:0]  mem_rdata,
  input  wire          mem_rvalid,
  input  wire          mem_done
);
  import ki_board_pkg::*;

  // ---------------------------------------------------------------------------
  // MMIO registers
  // ---------------------------------------------------------------------------
  logic [31:0] r_bit_ptr   = 32'd0; // 0x00: $f0
  logic  [4:0] r_bit_off   = 5'd0;  // 0x04: $f1
  logic [31:0] r_tile_base = 32'd0; // 0x08: $f2
  logic [31:0] r_mode      = 32'd0; // 0x0C: $f4 (bit 31 = uncompressed)
  logic [31:0] r_src_fb    = 32'd0; // 0x10: $f5
  logic [31:0] r_dmap_ptr  = 32'd0; // 0x14: $r23
  logic [31:0] r_dst_base  = 32'd0; // 0x18: $r26
  logic  [3:0] r_k         = 4'd0;  // 0x1C: min($r27, 8)
  logic  [2:0] r_yscroll   = 3'd0;  // 0x20: $r2[2:0]
  // V249 panorama copy (KI1's sky, 0x88018C98). It reuses the registers above:
  //   0x00 P1  first run's source (byte VA)   0x08 P2  second run's source
  //   0x10 S1  bytes added to P1 after a row  0x0C S2  (written by GO)
  //   0x14 rows                               0x18 destination (VA, 640/row)
  //   0x28 N1  first run, qwords (4 px)       0x2C N2  second run, qwords
  //   0x3C S2 and GO: start, and return at once (no WAIT).
  // Each row: N1 qwords from P1 then N2 from P2 into one 320-pixel row.
  logic  [6:0] r_n1        = 7'd0;
  logic  [6:0] r_n2        = 7'd0;
  logic        pano        = 1'b0;   // the running job is a panorama copy

  // V250 triangles: KI1's floor span routines 0x8801C740 (left to right) and
  // 0x8801C820 (right to left), queued by the stub that replaces them and
  // drawn here while the CPU goes on. A queue entry is the routine's live
  // registers, as the stub writes them to the triangle window:
  //   0 a0  left x, 16.16         4 s1  ramp per row (>>20 = index)
  //   1 a2  right x, 16.16        5 s2  ramp per pixel
  //   2 t0  left x per row        6 s3  ramp at the first row
  //   3 t1  right x per row       7 gp  the ramp: 16-bit colours (VA)
  //   8 v1  the first row's framebuffer VA (x = 0)
  //   9 a1  the first row         10 rows (a3 + 1, clamped, - a1; > 0)
  //  15 direction (0: C740, 1: C820), and the entry is queued.
  // Rows above the screen step without drawing; a row draws from
  // max(left, 0) to min(right, 319) (C740) or from min(left, 319) down to
  // max(right, 0) (C820), pixel = gp[ramp >> 20] with the ramp stepping by
  // s2 from the first pixel the routine draws, exactly as the routine does.
  (* ramstyle = "M10K" *) logic [31:0] tq [0:511];   // 32 entries x 16 words
  logic  [5:0] tq_wr = 6'd0, tq_rd = 6'd0;
  logic  [8:0] tq_raddr;
  logic [31:0] tq_q;
  always_ff @(posedge clk) begin
    if (mmio_wr && mmio_tri)
      tq[{tq_wr[4:0], mmio_addr}] <= mmio_wdata;
    tq_q <= tq[tq_raddr];
  end
  wire   [5:0] tq_count = tq_wr - tq_rd;
  logic        t_run = 1'b0;        // the running job is a triangle
  assign tri_full   = tq_count[5];
  assign tri_active = (tq_count != 6'd0) || t_run;

  logic signed [31:0] t_xl, t_xr, t_dxl, t_dxr, t_u, t_du, t_dur;
  logic [31:0] t_gp, t_row;
  logic signed [15:0] t_y;
  logic [15:0] t_rows;
  logic        t_dir;
  logic  [3:0] t_k;                 // queue word being loaded
  // The ramp, read from SDRAM: 128 colours from gp - 32 entries, as 64
  // pairs from an even word; pal_par is 1 if gp - 32 is odd. Kept while the
  // next triangle has the same gp and the queue has not run dry.
  (* ramstyle = "MLAB, no_rw_check" *) logic [31:0] pal [0:63];
  logic  [5:0] pal_waddr;
  logic [31:0] pal_q;
  logic        pal_valid = 1'b0;
  logic [31:0] pal_gp;
  logic        pal_par;
  logic  [7:0] pal_got;             // words in so far (of 128)
  logic  [4:0] pal_n;               // words in the burst in flight
  // Row: pixels t_lo..t_hi (screen x), the ramp at t_lo and its step.
  logic  [8:0] t_lo, t_hi, t_x;
  logic signed [31:0] t_step;
  logic  [4:0] t_blk;
  logic  [4:0] t_sh;                // pixels shifted into the block so far
  logic        t_in_d, t_half_d;    // the pixel read last cycle is drawn / its half
  logic [24:0] t_roww;              // the row's word address
  logic  [1:0] t_mph;               // multiply phase
  // One multiplier: the ramp at a clipped row's first drawn pixel.
  logic signed [16:0] t_ma;
  wire  signed [48:0] t_mp = t_ma * t_du;
  logic        [31:0] t_mpr;        // the product, registered

  assign dbg_params = {r_dst_base, r_src_fb, r_tile_base, r_mode,
                       pano, r_yscroll, r_k};

  always_comb begin
    case (mmio_addr)
      4'h0: mmio_rdata = r_bit_ptr;
      4'h1: mmio_rdata = {27'd0, r_bit_off};
      4'h2: mmio_rdata = r_tile_base;
      4'h3: mmio_rdata = r_mode;
      4'h4: mmio_rdata = r_src_fb;
      4'h5: mmio_rdata = r_dmap_ptr;
      4'h6: mmio_rdata = r_dst_base;
      4'h7: mmio_rdata = {28'd0, r_k};
      4'h8: mmio_rdata = {29'd0, r_yscroll};
      4'h9: mmio_rdata = {31'd0, busy};
      default: mmio_rdata = 32'd0;
    endcase
  end

  function automatic logic [24:0] va_to_word(input logic [31:0] va);
    logic [31:0] pa;
    logic [27:0] st;
    begin
      pa = {3'b000, va[28:0]};
      st = ki_storage_address(pa);
      va_to_word = st[25:1];
    end
  endfunction

  function automatic logic [11:0] row_off320(input logic [2:0] ty);
    row_off320 = ({1'b0, ty, 8'd0}) + ({3'd0, ty, 6'd0});
  endfunction

  // ---------------------------------------------------------------------------
  // On-chip M10K band buffer: 8 lines x 320 pixels = 2560 x 16-bit
  // ---------------------------------------------------------------------------
  (* ramstyle = "M10K" *) logic [15:0] band_buf [0:2559];
  logic        band_we;
  logic [11:0] band_waddr;
  logic [15:0] band_wdata;
  logic [11:0] band_raddr;
  logic [15:0] band_rdata;

  always_ff @(posedge clk) begin
    if (band_we)
      band_buf[band_waddr] <= band_wdata;
    band_rdata <= band_buf[band_raddr];
  end

  // Depth map stored in M10K/MLAB (64 x 8-bit, single write port, single read port)
  (* ramstyle = "MLAB" *) logic signed [7:0] dmap_buf [0:63];
  logic        dmap_we;
  logic  [5:0] dmap_waddr;
  logic signed [7:0] dmap_wdata;
  logic  [5:0] dmap_raddr;
  logic signed [7:0] dmap_rdata;

  always_ff @(posedge clk) begin
    if (dmap_we)
      dmap_buf[dmap_waddr] <= dmap_wdata;
    dmap_rdata <= dmap_buf[dmap_raddr];
  end

  // Bitstream 32-byte line cache (8 x 32-bit)
  logic [31:0] bs_line [0:7];
  logic [26:0] bs_line_tag   = 27'd0;
  logic        bs_line_valid = 1'b0;

  // Background 4-pixel drain buffer into M10K (overlaps next SDRAM read)
  logic [15:0] drain_pix [0:3];
  logic [11:0] drain_addr;
  logic  [2:0] drain_rem = 3'd0;

  // ---------------------------------------------------------------------------
  // FSM
  // ---------------------------------------------------------------------------
  typedef enum logic [5:0] {
    S_IDLE,
    S_BAND_START,
    S_BS_CHECK,
    S_BS_READ_WAIT,
    S_BS_EXTRACT,
    S_TILE_ROW_ISSUE,
    S_TILE_ROW_WAIT,
    S_UNCOMP_ISSUE,
    S_UNCOMP_WAIT,
    S_UNCOMP_WRITE,
    S_DMAP_ISSUE,
    S_DMAP_WAIT,
    S_DMAP_UNPACK,
    S_COMP_BLK_WAIT,
    S_COMP_BLK_START,
    S_COMP_STREAM,
    S_FB_WRITE_WAIT,
    S_P_ROW,
    S_P_RD_ISSUE,
    S_P_RD_WAIT,
    S_P_RUN_END,
    S_P_WR_PREP,
    S_P_WR_WAIT,
    S_T_LOAD,
    S_T_PAL,
    S_T_PAL_WAIT,
    S_T_ROW,
    S_T_MUL,
    S_T_BLK,
    S_T_WR,
    S_T_WR_WAIT,
    S_T_NEXT
  } state_t;

  state_t state = S_IDLE;

  // The ramp entry of the pixel S_T_BLK reads this cycle: t_s4 >> 20,
  // offset into the window, as a pair and a half.
  logic signed [31:0] t_s4;
  wire   [7:0] t_e = t_s4[27:20] + 8'd32 + {7'd0, pal_par};
  wire         pal_we = (state == S_T_PAL_WAIT) && mem_rvalid;
  always_ff @(posedge clk) begin
    if (pal_we) pal[pal_waddr] <= mem_rdata;
    pal_q <= pal[t_e[6:1]];
  end

  logic [31:0] dst_cur;
  logic [31:0] dst_end;

  assign fence_on = busy && pano;
  assign fence_lo = {3'b000, dst_cur[28:0]};
  assign fence_hi = {3'b000, dst_end[28:0]};

  // Panorama copy. The source is read at its own 16-bit word address, an
  // even number of words from an even word, so a run that starts on an odd
  // pixel reads one word ahead and pairs each beat's low pixel with the last
  // beat's high one. Pixel pairs drop straight into their lane of the
  // 16-pixel destination block in mem_wdata; a full block is one write.
  logic        p_run;          // 0: the N1 run from P1, 1: the N2 run from P2
  logic [24:0] p_rp;           // next source word to read (even)
  logic        p_odd;          // the run starts on an odd word
  logic        p_primed;       // p_prev holds the run's first pixel
  logic [15:0] p_prev;         // high pixel of the last beat
  logic  [7:0] p_beats;        // beats this run still has to read
  logic  [3:0] p_cb;           // beats in the burst in flight
  logic  [3:0] p_lane;         // pairs in the destination block so far (0..8)

  // Tile decode
  logic        tile_half;
  logic  [6:0] tile_col;
  logic  [1:0] tile_row;
  logic [31:0] tile_base_cur;
  logic [31:0] bs_w0;
  logic        bs_need_w1;
  logic [26:0] bs_fetch_tag;
  logic  [2:0] bs_beat;

  logic [15:0] row_words [0:7];
  logic  [2:0] row_beat;
  logic  [1:0] row_woff;
  logic        row_split;
  logic [24:0] row_next_waddr;

  // Uncompressed copy (reuses mem_wdata as 16-pixel shift buffer!)
  logic  [2:0] unc_row;
  logic  [4:0] unc_blk;
  logic  [3:0] unc_wr_idx;

  // Depth map fetch & 1-byte/cycle unpack (reuses mem_wdata as 32-byte line buffer!)
  logic  [5:0] dmap_got;
  logic [31:0] dmap_cur_va;
  logic  [4:0] dmap_skip;
  logic  [4:0] dmap_uidx;

  // 1-pixel/cycle streaming composer
  logic  [2:0] comp_ty;
  logic  [4:0] comp_burst_col;
  // One address translation for the whole panorama path, its input picked by
  // state: each va_to_word is a set of range compares, and the device is full.
  wire  [31:0] pano_va = (state == S_P_WR_PREP) ? (dst_cur + {22'd0, comp_burst_col, 5'd0}) :
                         (state == S_P_ROW)     ? r_bit_ptr :
                         (state == S_T_PAL)     ? (t_gp - 32'd64) :
                         (state == S_T_ROW)     ? t_row : r_tile_base;
  wire  [24:0] pano_w  = va_to_word(pano_va);
  logic        comp_sub;
  logic  [3:0] comp_step;
  logic        comp_is_odd;
  logic signed [12:0] comp_rd_idx;
  logic        comp_rd_oob_d1;
  logic        comp_rd_oob_d2;
  logic [15:0] comp_prev_px;

  wire signed [12:0] dk_prod  = dmap_rdata * $signed({1'b0, r_k});
  wire signed [9:0]  cur_disp = dk_prod[12:3];

  wire [15:0] cur_px  = comp_rd_oob_d2 ? 16'd0 : band_rdata;
  wire [15:0] p0_rnd  = (comp_prev_px + 16'h0421) & 16'h7bde;
  wire [15:0] p1_msk  = cur_px & 16'h7bde;
  wire [16:0] p_sum   = {1'b0, p0_rnd} + {1'b0, p1_msk};
  wire [15:0] p_avg   = p_sum[16:1];

  task automatic launch_tile_row(
    input logic [31:0] tbase,
    input logic  [1:0] trow
  );
    logic [31:0] row_va;
    logic [24:0] waddr;
    logic [24:0] aligned;
    begin
      row_va  = tbase + {21'd0, trow, 9'd0} + {23'd0, trow, 7'd0};
      waddr   = va_to_word(row_va);
      aligned = {waddr[24:2], 2'b00};
      row_woff      <= waddr[1:0];
      row_beat      <= 3'd0;
      mem_req       <= 1'b1;
      mem_wr        <= 1'b0;
      mem_word_addr <= aligned;
      if (waddr[1:0] == 2'b00) begin
        mem_burst <= 5'd4;
        row_split <= 1'b0;
      end else if (aligned[8:2] == 7'd127) begin
        mem_burst      <= 5'd4;
        row_split      <= 1'b1;
        row_next_waddr <= aligned + 25'd4;
      end else begin
        mem_burst <= 5'd8;
        row_split <= 1'b0;
      end
    end
  endtask

  always_ff @(posedge clk) begin
    if (reset) begin
      busy          <= 1'b0;
      mem_req       <= 1'b0;
      mem_wr        <= 1'b0;
      band_we       <= 1'b0;
      dmap_we       <= 1'b0;
      bs_line_valid <= 1'b0;
      drain_rem     <= 3'd0;
      state         <= S_IDLE;
      r_bit_ptr     <= 32'd0;
      r_bit_off     <= 5'd0;
      r_tile_base   <= 32'd0;
      r_mode        <= 32'd0;
      r_src_fb      <= 32'd0;
      r_dmap_ptr    <= 32'd0;
      r_dst_base    <= 32'd0;
      r_k           <= 4'd0;
      r_yscroll     <= 3'd0;
      r_n1          <= 7'd0;
      r_n2          <= 7'd0;
      pano          <= 1'b0;
      t_run           <= 1'b0;
      tq_rd         <= 6'd0;
      tq_wr         <= 6'd0;
      pal_valid     <= 1'b0;
    end else begin
      if (mmio_wr && mmio_tri && (mmio_addr == 4'hF))
        tq_wr <= tq_wr + 6'd1;
      band_we <= 1'b0;
      dmap_we <= 1'b0;

      // Background 4-pixel drain into M10K
      if (drain_rem != 3'd0) begin
        band_we    <= 1'b1;
        band_waddr <= drain_addr;
        band_wdata <= drain_pix[3'd4 - drain_rem];
        drain_addr <= drain_addr + 12'd1;
        drain_rem  <= drain_rem - 3'd1;
      end

      if (mem_req && mem_ready) begin
        mem_req <= 1'b0;
        mem_wr  <= 1'b0;
      end

      if (mmio_wr && !mmio_tri && !busy) begin
        case (mmio_addr)
          4'h0: r_bit_ptr   <= mmio_wdata;
          4'h1: r_bit_off   <= mmio_wdata[4:0];
          4'h2: r_tile_base <= mmio_wdata;
          4'h3: r_mode      <= mmio_wdata;
          4'h4: r_src_fb    <= mmio_wdata;
          4'h5: r_dmap_ptr  <= mmio_wdata;
          4'h6: r_dst_base  <= mmio_wdata;
          4'h7: r_k         <= (mmio_wdata[31:3] != 29'd0) ? 4'd8 : {1'b0, mmio_wdata[2:0]};
          4'h8: r_yscroll   <= mmio_wdata[2:0];
          4'hA: r_n1 <= mmio_wdata[6:0];
          4'hB: r_n2 <= mmio_wdata[6:0];
          4'hF: begin
            r_mode  <= mmio_wdata;     // S2
            busy    <= 1'b1;
            pano    <= 1'b1;
            dst_cur <= r_dst_base;
            // Only the fence reads it, and only its low 19 bits.
            dst_end[19:0] <= r_dst_base[19:0] + {r_dmap_ptr[10:0], 9'd0} + {r_dmap_ptr[12:0], 7'd0};
            state   <= S_P_ROW;
          end
          4'h9: begin
            busy          <= 1'b1;
            pano          <= 1'b0;
            bs_line_valid <= 1'b0;
            dst_end       <= r_dst_base + 32'h0002_5800;
            dst_cur       <= r_dst_base + {20'd0, r_yscroll, 9'd0} + {22'd0, r_yscroll, 7'd0};
            state         <= S_BAND_START;
          end
          default: ;
        endcase
      end

      case (state)
        S_IDLE: begin
          mem_req <= 1'b0;
          mem_wr  <= 1'b0;
          if (tq_count != 6'd0) begin
            busy     <= 1'b1;
            t_run      <= 1'b1;
            t_k      <= 4'd0;
            tq_raddr <= {tq_rd[4:0], 4'd0};
            state    <= S_T_LOAD;
          end else begin
            // Run dry: the ramp in SDRAM may change before the next one.
            pal_valid <= 1'b0;
          end
        end

        S_BAND_START: begin
          if (dst_cur >= dst_end) begin
            busy  <= 1'b0;
            state <= S_IDLE;
          end else if (r_mode[31]) begin
            unc_row <= 3'd0;
            unc_blk <= 5'd0;
            state   <= S_UNCOMP_ISSUE;
          end else begin
            tile_half  <= 1'b0;
            tile_col   <= 7'd0;
            bs_need_w1 <= 1'b0;
            state      <= S_BS_CHECK;
          end
        end

        S_BS_CHECK: begin
          automatic logic [31:0] want_va = bs_need_w1 ? (r_bit_ptr + 32'd4) : r_bit_ptr;
          if (bs_line_valid && (bs_line_tag == want_va[31:5])) begin
            state <= S_BS_EXTRACT;
          end else begin
            bs_fetch_tag  <= want_va[31:5];
            mem_req       <= 1'b1;
            mem_wr        <= 1'b0;
            mem_word_addr <= va_to_word({want_va[31:5], 5'd0});
            mem_burst     <= 5'd16;
            bs_beat       <= 3'd0;
            state         <= S_BS_READ_WAIT;
          end
        end

        S_BS_READ_WAIT: begin
          if (mem_rvalid) begin
            bs_line[bs_beat] <= mem_rdata;
            bs_beat <= bs_beat + 3'd1;
          end
          if (mem_done) begin
            bs_line_tag   <= bs_fetch_tag;
            bs_line_valid <= 1'b1;
            state         <= S_BS_EXTRACT;
          end
        end

        S_BS_EXTRACT: begin
          if (!bs_need_w1) begin
            automatic logic [31:0] w0 = bs_line[r_bit_ptr[4:2]];
            if (r_bit_off >= 5'd15) begin
              bs_w0      <= w0;
              bs_need_w1 <= 1'b1;
              state      <= S_BS_CHECK;
            end else begin
              automatic logic [31:0] shifted = w0 << r_bit_off;
              automatic logic [17:0] idx18   = shifted[31:14];
              automatic logic [5:0]  next_bo = {1'b0, r_bit_off} + 6'd18;
              automatic logic [31:0] tbase   = r_tile_base + {13'd0, idx18, 1'b0};
              tile_base_cur <= tbase;
              if (next_bo >= 6'd32) begin
                r_bit_off <= next_bo[4:0];
                r_bit_ptr <= r_bit_ptr + 32'd4;
              end else begin
                r_bit_off <= next_bo[4:0];
              end
              tile_row <= 2'd0;
              state <= S_TILE_ROW_ISSUE;
            end
          end else begin
            automatic logic [31:0] va1     = r_bit_ptr + 32'd4;
            automatic logic [31:0] w1      = bs_line[va1[4:2]];
            automatic logic [31:0] s0      = bs_w0 << r_bit_off;
            automatic logic [5:0]  rsh     = 6'd46 - {1'b0, r_bit_off};
            automatic logic [31:0] s1      = w1 >> rsh[4:0];
            automatic logic [17:0] idx18   = s0[31:14] | s1[17:0];
            automatic logic [5:0]  next_bo = {1'b0, r_bit_off} + 6'd18;
            automatic logic [31:0] tbase   = r_tile_base + {13'd0, idx18, 1'b0};
            bs_need_w1    <= 1'b0;
            tile_base_cur <= tbase;
            if (next_bo >= 6'd32) begin
              r_bit_off <= next_bo[4:0];
              r_bit_ptr <= r_bit_ptr + 32'd4;
            end else begin
              r_bit_off <= next_bo[4:0];
            end
            tile_row <= 2'd0;
            state <= S_TILE_ROW_ISSUE;
          end
        end

        S_TILE_ROW_ISSUE: begin
          launch_tile_row(tile_base_cur, tile_row);
          state <= S_TILE_ROW_WAIT;
        end

        S_TILE_ROW_WAIT: begin
          automatic logic [15:0] rw [0:7];
          for (int i = 0; i < 8; i++) rw[i] = row_words[i];
          if (mem_rvalid) begin
            rw[{row_beat[1:0], 1'b0}] = mem_rdata[15:0];
            rw[{row_beat[1:0], 1'b1}] = mem_rdata[31:16];
            row_words[{row_beat[1:0], 1'b0}] <= mem_rdata[15:0];
            row_words[{row_beat[1:0], 1'b1}] <= mem_rdata[31:16];
            row_beat <= row_beat + 3'd1;
          end
          if (mem_done) begin
            if (row_split) begin
              row_split     <= 1'b0;
              mem_req       <= 1'b1;
              mem_wr        <= 1'b0;
              mem_word_addr <= row_next_waddr;
              mem_burst     <= 5'd4;
            end else begin
              drain_pix[0] <= rw[{1'b0, row_woff} + 3'd0];
              drain_pix[1] <= rw[{1'b0, row_woff} + 3'd1];
              drain_pix[2] <= rw[{1'b0, row_woff} + 3'd2];
              drain_pix[3] <= rw[{1'b0, row_woff} + 3'd3];
              drain_addr   <= row_off320({tile_half, tile_row}) + {3'd0, tile_col, 2'b00};
              drain_rem    <= 3'd4;

              if (tile_row != 2'd3) begin
                tile_row <= tile_row + 2'd1;
                launch_tile_row(tile_base_cur, tile_row + 2'd1);
                state <= S_TILE_ROW_WAIT;
              end else if (tile_col != 7'd79) begin
                tile_col <= tile_col + 7'd1;
                state    <= S_BS_CHECK;
              end else if (tile_half == 1'b0) begin
                tile_half <= 1'b1;
                tile_col  <= 7'd0;
                state     <= S_BS_CHECK;
              end else begin
                dmap_got    <= 6'd0;
                dmap_cur_va <= r_dmap_ptr;
                state       <= S_DMAP_ISSUE;
              end
            end
          end
        end

        // ---------------------------------------------------------------------
        // Uncompressed mode (shifts 32-bit beats into mem_wdata, then drains)
        // ---------------------------------------------------------------------
        S_UNCOMP_ISSUE: begin
          automatic logic [31:0] src_base = r_tile_base + (dst_cur - r_src_fb);
          automatic logic [31:0] src_va   = src_base +
                                            {20'd0, unc_row, 9'd0} + {22'd0, unc_row, 7'd0} +
                                            {22'd0, unc_blk, 5'd0};
          mem_req       <= 1'b1;
          mem_wr        <= 1'b0;
          mem_word_addr <= va_to_word(src_va);
          mem_burst     <= 5'd16;
          state         <= S_UNCOMP_WAIT;
        end

        S_UNCOMP_WAIT: begin
          if (mem_rvalid) begin
            mem_wdata <= {mem_rdata, mem_wdata[255:32]};
          end
          if (mem_done) begin
            unc_wr_idx <= 4'd0;
            state      <= S_UNCOMP_WRITE;
          end
        end

        S_UNCOMP_WRITE: begin
          band_we    <= 1'b1;
          band_waddr <= row_off320(unc_row) + {3'd0, unc_blk, unc_wr_idx};
          band_wdata <= mem_wdata[15:0];
          mem_wdata  <= {16'd0, mem_wdata[255:16]};
          if (unc_wr_idx == 4'd15) begin
            if (unc_blk == 5'd19) begin
              if (unc_row == 3'd7) begin
                dmap_got    <= 6'd0;
                dmap_cur_va <= r_dmap_ptr;
                state       <= S_DMAP_ISSUE;
              end else begin
                unc_row <= unc_row + 3'd1;
                unc_blk <= 5'd0;
                state   <= S_UNCOMP_ISSUE;
              end
            end else begin
              unc_blk <= unc_blk + 5'd1;
              state   <= S_UNCOMP_ISSUE;
            end
          end else begin
            unc_wr_idx <= unc_wr_idx + 4'd1;
          end
        end

        // ---------------------------------------------------------------------
        // Depth map fetch: shift 32 bytes into mem_wdata, then unpack 1 B/cyc
        // ---------------------------------------------------------------------
        S_DMAP_ISSUE: begin
          mem_req       <= 1'b1;
          mem_wr        <= 1'b0;
          mem_word_addr <= va_to_word({dmap_cur_va[31:5], 5'd0});
          mem_burst     <= 5'd16;
          dmap_skip     <= dmap_cur_va[4:0];
          state         <= S_DMAP_WAIT;
        end

        S_DMAP_WAIT: begin
          if (mem_rvalid) begin
            mem_wdata <= {mem_rdata, mem_wdata[255:32]};
          end
          if (mem_done) begin
            dmap_uidx <= 5'd0;
            state     <= S_DMAP_UNPACK;
          end
        end

        S_DMAP_UNPACK: begin
          automatic logic [5:0] next_got = dmap_got;
          if ((dmap_uidx >= dmap_skip) && (dmap_got < 6'd40)) begin
            dmap_we    <= 1'b1;
            dmap_waddr <= dmap_got;
            dmap_wdata <= $signed(mem_wdata[7:0]);
            next_got    = dmap_got + 6'd1;
            dmap_got   <= next_got;
          end
          mem_wdata <= {8'd0, mem_wdata[255:8]};
          if ((next_got >= 6'd40) || (dmap_uidx == 5'd31)) begin
            if (next_got >= 6'd40) begin
              r_dmap_ptr     <= r_dmap_ptr + 32'd40;
              comp_ty        <= 3'd0;
              comp_burst_col <= 5'd0;
              comp_sub       <= 1'b0;
              dmap_raddr     <= 6'd0;
              state          <= S_COMP_BLK_WAIT;
            end else begin
              dmap_cur_va <= {dmap_cur_va[31:5], 5'd0} + 32'd32;
              state       <= S_DMAP_ISSUE;
            end
          end else begin
            dmap_uidx <= dmap_uidx + 5'd1;
          end
        end

        // ---------------------------------------------------------------------
        // 1-pixel/cycle streaming composer (shifts pixels into mem_wdata!)
        // ---------------------------------------------------------------------
        S_COMP_BLK_WAIT: begin
          // 1 cycle for synchronous dmap_buf read (dmap_rdata ready next cycle)
          if (drain_rem == 3'd0) begin
            state <= S_COMP_BLK_START;
          end
        end

        S_COMP_BLK_START: begin
          automatic logic signed [12:0] base_lin = $signed({1'b0, row_off320(comp_ty)}) +
                                                   $signed({4'd0, comp_burst_col, comp_sub, 3'b000});
          automatic logic signed [12:0] i0 = base_lin + $signed({{5{cur_disp[8]}}, cur_disp[8:1]});
          comp_is_odd    <= cur_disp[0];
          band_raddr     <= i0[11:0];
          comp_rd_oob_d1 <= (i0 < 13'sd0) || (i0 >= 13'sd2560);
          comp_rd_idx    <= i0 + 13'sd1;
          comp_step      <= 4'd0;
          state          <= S_COMP_STREAM;
        end

        S_COMP_STREAM: begin
          band_raddr     <= comp_rd_idx[11:0];
          comp_rd_oob_d1 <= (comp_rd_idx < 13'sd0) || (comp_rd_idx >= 13'sd2560);
          comp_rd_oob_d2 <= comp_rd_oob_d1;
          comp_rd_idx    <= comp_rd_idx + 13'sd1;

          if (comp_step == 4'd0) begin
            comp_step <= 4'd1;
          end else if (!comp_is_odd) begin
            // Shift new pixel into MSB of 256-bit mem_wdata (16 shifts -> px0 at [15:0], px15 at [255:240])
            mem_wdata <= {cur_px, mem_wdata[255:16]};
            if (comp_step == 4'd8) begin
              if (comp_sub == 1'b0) begin
                comp_sub   <= 1'b1;
                dmap_raddr <= {comp_burst_col, 1'b1};
                state      <= S_COMP_BLK_WAIT;
              end else begin
                automatic logic [31:0] fb_va = dst_cur +
                                               {20'd0, comp_ty, 9'd0} + {22'd0, comp_ty, 7'd0} +
                                               {22'd0, comp_burst_col, 5'd0};
                mem_req       <= 1'b1;
                mem_wr        <= 1'b1;
                mem_word_addr <= va_to_word(fb_va);
                mem_burst     <= 5'd16;
                mem_wbe       <= 32'hffff_ffff;
                state         <= S_FB_WRITE_WAIT;
              end
            end else begin
              comp_step <= comp_step + 4'd1;
            end
          end else begin
            comp_prev_px <= cur_px;
            if (comp_step >= 4'd2) begin
              mem_wdata <= {p_avg, mem_wdata[255:16]};
            end
            if (comp_step == 4'd9) begin
              if (comp_sub == 1'b0) begin
                comp_sub   <= 1'b1;
                dmap_raddr <= {comp_burst_col, 1'b1};
                state      <= S_COMP_BLK_WAIT;
              end else begin
                automatic logic [31:0] fb_va = dst_cur +
                                               {20'd0, comp_ty, 9'd0} + {22'd0, comp_ty, 7'd0} +
                                               {22'd0, comp_burst_col, 5'd0};
                mem_req       <= 1'b1;
                mem_wr        <= 1'b1;
                mem_word_addr <= va_to_word(fb_va);
                mem_burst     <= 5'd16;
                mem_wbe       <= 32'hffff_ffff;
                state         <= S_FB_WRITE_WAIT;
              end
            end else begin
              comp_step <= comp_step + 4'd1;
            end
          end
        end

        S_FB_WRITE_WAIT: begin
          if (mem_done) begin
            if (comp_burst_col == 5'd19) begin
              if (comp_ty == 3'd7) begin
                dst_cur <= dst_cur + 32'd5120;
                state   <= S_BAND_START;
              end else begin
                comp_ty        <= comp_ty + 3'd1;
                comp_burst_col <= 5'd0;
                comp_sub       <= 1'b0;
                dmap_raddr     <= 6'd0;
                state          <= S_COMP_BLK_WAIT;
              end
            end else begin
              comp_burst_col <= comp_burst_col + 5'd1;
              comp_sub       <= 1'b0;
              dmap_raddr     <= {comp_burst_col + 5'd1, 1'b0};
              state          <= S_COMP_BLK_WAIT;
            end
          end
        end

        // ---------------------------------------------------------------------
        // V249 panorama copy: each row is gathered into band_buf row 0 one
        // pixel a cycle from 32-byte source blocks (any 2-byte alignment),
        // then written out as twenty 32-byte bursts.
        // ---------------------------------------------------------------------
        S_P_ROW: begin
          if (r_dmap_ptr == 32'd0) begin
            busy  <= 1'b0;
            pano  <= 1'b0;
            state <= S_IDLE;
          end else begin
            automatic logic [24:0] w = pano_w;
            p_run          <= 1'b0;
            p_lane         <= 4'd0;
            comp_burst_col <= 5'd0;
            p_rp           <= {w[24:1], 1'b0};
            p_odd          <= w[0];
            p_primed       <= !w[0];
            p_beats        <= {r_n1, 1'b0} + {7'd0, w[0]};
            state          <= (r_n1 == 7'd0) ? S_P_RUN_END : S_P_RD_ISSUE;
          end
        end

        S_P_RD_ISSUE: begin
          automatic logic [9:0] row_room = (10'd512 - {1'b0, p_rp[8:0]}) >> 1;
          automatic logic [3:0] blk_room = (4'd8 - p_lane) + {3'd0, !p_primed};
          automatic logic [7:0] cb = (p_beats < 8'd8) ? p_beats : 8'd8;
          if ({4'd0, blk_room} < cb) cb = {4'd0, blk_room};
          if (row_room < {2'd0, cb}) cb = row_room[7:0];
          p_cb          <= cb[3:0];
          mem_req       <= 1'b1;
          mem_wr        <= 1'b0;
          mem_word_addr <= p_rp;
          mem_burst     <= {cb[3:0], 1'b0};
          state         <= S_P_RD_WAIT;
        end

        S_P_RD_WAIT: begin
          if (mem_rvalid) begin
            p_prev <= mem_rdata[31:16];
            if (!p_primed) begin
              p_primed <= 1'b1;
            end else begin
              // Lanes fill in order, so shift in at the top, the same shape
              // as the uncompressed and depth-map paths' shift: after eight
              // pairs, pair 0 is at [31:0].
              mem_wdata <= {(p_odd ? {mem_rdata[15:0], p_prev} : mem_rdata),
                            mem_wdata[255:32]};
              p_lane <= p_lane + 4'd1;
            end
            p_beats <= p_beats - 8'd1;
          end
          if (mem_done) begin
            p_rp <= p_rp + {20'd0, p_cb, 1'b0};
            if (p_lane == 4'd8)
              state <= S_P_WR_PREP;
            else if (p_beats == 8'd0)
              state <= S_P_RUN_END;
            else
              state <= S_P_RD_ISSUE;
          end
        end

        S_P_WR_PREP: begin
          mem_req       <= 1'b1;
          mem_wr        <= 1'b1;
          mem_word_addr <= pano_w;
          mem_burst     <= 5'd16;
          mem_wbe       <= 32'hffff_ffff;
          state         <= S_P_WR_WAIT;
        end

        S_P_WR_WAIT: begin
          if (mem_done) begin
            p_lane         <= 4'd0;
            comp_burst_col <= comp_burst_col + 5'd1;
            if (comp_burst_col == 5'd19) begin
              // The row is written; the run that filled it has ended too.
              state <= S_P_RUN_END;
            end else if (p_beats == 8'd0) begin
              state <= S_P_RUN_END;
            end else begin
              state <= S_P_RD_ISSUE;
            end
          end
        end

        S_P_RUN_END: begin
          if (!p_run) begin
            automatic logic [24:0] w = pano_w;
            r_bit_ptr <= r_bit_ptr + {22'd0, r_n1, 3'd0} + r_src_fb;
            p_run     <= 1'b1;
            p_rp      <= {w[24:1], 1'b0};
            p_odd     <= w[0];
            p_primed  <= !w[0];
            p_beats   <= {r_n2, 1'b0} + {7'd0, w[0]};
            state     <= (r_n2 == 7'd0) ? S_P_RUN_END : S_P_RD_ISSUE;
          end else begin
            r_tile_base <= r_tile_base + {22'd0, r_n2, 3'd0} + r_mode;
            dst_cur     <= dst_cur + 32'd640;
            r_dmap_ptr  <= r_dmap_ptr - 32'd1;
            state       <= S_P_ROW;
          end
        end

        // ---------------------------------------------------------------------
        // V250 triangles (see the queue above).
        // ---------------------------------------------------------------------
        S_T_LOAD: begin
          // tq_q is word t_k - 1; t_k = 0 only presents word 0.
          tq_raddr <= {tq_rd[4:0], t_k + 4'd1};
          t_k      <= t_k + 4'd1;
          case (t_k)
            4'd1:  t_xl  <= tq_q;
            4'd2:  t_xr  <= tq_q;
            4'd3:  t_dxl <= tq_q;
            4'd4:  t_dxr <= tq_q;
            4'd5:  t_dur <= tq_q;
            4'd6:  t_du  <= tq_q;
            4'd7:  t_u   <= tq_q;
            4'd8:  t_gp  <= tq_q;
            4'd9:  t_row <= tq_q;
            4'd10: t_y   <= tq_q[15:0];
            4'd11: t_rows <= tq_q[15:0];
            default: ;
          endcase
          // Word 15 is read for t_k = 12 (the RAM answers a cycle on).
          if (t_k == 4'd10) tq_raddr <= {tq_rd[4:0], 4'hF};
          if (t_k == 4'd12) begin
            t_dir <= tq_q[0];
            tq_rd <= tq_rd + 6'd1;
            state <= S_T_PAL;
          end
        end

        S_T_PAL: begin
          // pano_w is gp - 64 bytes here. A ramp not in yet is fetched in
          // bursts of up to 16 words that do not cross an SDRAM row.
          if (pal_valid && (pal_gp == t_gp)) begin
            state <= S_T_ROW;
          end else begin
            automatic logic [24:0] w  = pano_w;
            automatic logic [24:0] rp = {w[24:1], 1'b0} + {17'd0, pal_got};
            automatic logic [9:0]  room = 10'd512 - {1'b0, rp[8:0]};
            automatic logic [7:0]  left = 8'd128 - pal_got;
            automatic logic [4:0]  n = 5'd16;
            if (left < 8'd16) n = left[4:0];
            if (room < {5'd0, n}) n = room[4:0];
            pal_valid     <= 1'b0;
            pal_par       <= w[0];
            pal_waddr     <= pal_got[6:1];
            pal_n         <= n;
            mem_req       <= 1'b1;
            mem_wr        <= 1'b0;
            mem_word_addr <= rp;
            mem_burst     <= n;
            state         <= S_T_PAL_WAIT;
          end
        end

        S_T_PAL_WAIT: begin
          if (mem_rvalid)
            pal_waddr <= pal_waddr + 6'd1;
          if (mem_done) begin
            if (pal_got + {3'd0, pal_n} == 8'd128) begin
              pal_got   <= 8'd0;
              pal_valid <= 1'b1;
              pal_gp    <= t_gp;
              state     <= S_T_ROW;
            end else begin
              pal_got <= pal_got + {3'd0, pal_n};
              state   <= S_T_PAL;
            end
          end
        end

        S_T_ROW: begin
          automatic logic signed [15:0] L = t_xl[31:16];
          automatic logic signed [15:0] R = t_xr[31:16];
          automatic logic vis;
          automatic logic signed [16:0] lo, hi;
          t_roww <= pano_w;            // t_row's word address
          if (t_rows == 16'd0) begin
            t_run   <= 1'b0;
            busy  <= 1'b0;
            state <= S_IDLE;
          end else begin
            if (!t_dir) begin
              vis = (L <= 16'sd319) && (R >= 16'sd0);
              lo  = (L < 16'sd0)   ? 17'sd0   : L;
              hi  = (R > 16'sd319) ? 17'sd319 : R;
              t_ma <= (L < 16'sd0) ? -$signed({L[15], L}) : 17'sd0;
            end else begin
              vis = (R <= 16'sd319) && (L >= 16'sd0);
              lo  = (R < 16'sd0)   ? 17'sd0   : R;
              hi  = (L > 16'sd319) ? 17'sd319 : L;
              t_ma <= (L > 16'sd319) ? ($signed({L[15], L}) - 17'sd319) : 17'sd0;
            end
            t_lo  <= lo[8:0];
            t_hi  <= hi[8:0];
            t_mph <= 2'd0;
            if (t_y[15] || !vis || (lo > hi))
              state <= S_T_NEXT;
            else
              state <= S_T_MUL;
          end
        end

        S_T_MUL: begin
          // The ramp at the row's first drawn pixel, two products through
          // one registered multiplier: the pixels clipped off the start
          // (t_ma from S_T_ROW) times s2, then for C820, which steps back,
          // (hi - lo) times s2 more, so the row is drawn left to right.
          t_mph <= t_mph + 2'd1;
          case (t_mph)
            2'd0: t_mpr <= t_mp[31:0];
            2'd1: begin
              t_s4 <= t_u + t_mpr;
              t_ma <= {8'd0, t_hi - t_lo};
            end
            2'd2: t_mpr <= t_mp[31:0];
            2'd3: begin
              if (t_dir) begin
                t_s4   <= t_s4 + t_mpr;
                t_step <= -t_du;
              end else begin
                t_step <= t_du;
              end
              t_blk <= t_lo[8:4];
              t_x   <= {t_lo[8:4], 4'd0};
              t_sh  <= 5'd0;
              state <= S_T_BLK;
            end
          endcase
        end

        S_T_BLK: begin
          // Each cycle reads the colour of pixel t_x (pal_q next cycle, from
          // t_e) and shifts in the one read the cycle before: 17 cycles a
          // block of 16. Pixels outside lo..hi shift in with no byte enables.
          automatic logic in_now = (t_sh != 5'd16) && (t_x >= t_lo) && (t_x <= t_hi);
          t_half_d <= t_e[0];
          t_in_d   <= in_now;
          if (in_now) t_s4 <= t_s4 + t_step;
          if (t_sh != 5'd16) t_x <= t_x + 9'd1;
          if (t_sh != 5'd0) begin
            mem_wdata <= {(t_in_d ? (t_half_d ? pal_q[31:16] : pal_q[15:0]) : 16'd0),
                          mem_wdata[255:16]};
            mem_wbe   <= {{2{t_in_d}}, mem_wbe[31:2]};
          end
          t_sh <= t_sh + 5'd1;
          if (t_sh == 5'd16) state <= S_T_WR;
        end

        S_T_WR: begin
          mem_req       <= 1'b1;
          mem_wr        <= 1'b1;
          mem_word_addr <= t_roww + {16'd0, t_blk, 4'd0};
          mem_burst     <= 5'd16;
          state         <= S_T_WR_WAIT;
        end

        S_T_WR_WAIT: begin
          if (mem_done) begin
            if (t_blk == t_hi[8:4]) begin
              state <= S_T_NEXT;
            end else begin
              t_blk <= t_blk + 5'd1;
              t_sh  <= 5'd0;
              state <= S_T_BLK;
            end
          end
        end

        S_T_NEXT: begin
          t_xl   <= t_xl + t_dxl;
          t_xr   <= t_xr + t_dxr;
          t_u    <= t_u + t_dur;
          t_row  <= t_row + 32'd640;
          t_y    <= t_y + 16'sd1;
          t_rows <= t_rows - 16'd1;
          state  <= S_T_ROW;
        end

        default: state <= S_IDLE;
      endcase
    end
  end
endmodule

`default_nettype wire
