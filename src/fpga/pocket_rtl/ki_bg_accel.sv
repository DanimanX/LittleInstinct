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
  (* ramstyle = "M10K" *) logic [31:0] tq [0:1023];  // 64 entries x 16 words
  logic  [6:0] tq_wr = 7'd0, tq_rd = 7'd0;
  logic  [9:0] tq_raddr;
  logic [31:0] tq_q;
  always_ff @(posedge clk) begin
    if (mmio_wr && mmio_tri)
      tq[{tq_wr[5:0], mmio_addr}] <= mmio_wdata;
    tq_q <= tq[tq_raddr];
  end
  wire   [6:0] tq_count = tq_wr - tq_rd;
  logic        t_run = 1'b0;        // the running job is a queued job
  assign tri_full   = tq_count[6];
  assign tri_active = (tq_count != 7'd0) || t_run;

  logic signed [31:0] t_xl, t_xr, t_dxl, t_dxr, t_u, t_du, t_dur;
  logic signed [31:0] t_v, t_dv, t_dvr, t_v4, t_vstep;
  logic [31:0] t_gp, t_row;
  logic signed [15:0] t_y;
  logic [15:0] t_rows;
  logic        t_dir, t_is_tex;
  logic  [3:0] t_fp;
  logic  [4:0] t_k;                 // queue word being loaded (0..16)
  // 64x64 16-bit texture cache (2048 x 32-bit = 8 KiB = 8 M10Ks) for 0x8801B9AC/BAEC
  (* ramstyle = "M10K, no_rw_check" *) logic [31:0] tex_buf [0:2047];
  logic [10:0] tex_waddr;
  logic [31:0] tex_q;
  logic        tex_valid = 1'b0;
  logic [31:0] tex_gp;
  logic  [3:0] tex_fp;
  logic  [6:0] tex_r, tex_got;
  // The ramp, read from SDRAM: 128 colours from gp - 32 entries, as 64
  // pairs from an even word; pal_par is 1 if gp - 32 is odd. Kept while the
  // next triangle has the same gp and the queue has not run dry.
  (* ramstyle = "M10K, no_rw_check" *) logic [31:0] pal [0:63];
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
  logic  [2:0] t_mph;               // multiply phase
  logic        t_mph_v;             // 0: u (t_du), 1: v (t_dv)
  // One multiplier: the ramp / (u,v) at a clipped row's first drawn pixel.
  logic signed [16:0] t_ma, t_ma_clip;
  wire  signed [31:0] t_mb = t_mph_v ? t_dv : t_du;
  wire  signed [48:0] t_mp = t_ma * t_mb;
  logic        [31:0] t_mpr;        // the product, registered

  assign dbg_params = {r_dst_base, r_src_fb, r_tile_base, r_mode,
                       pano, r_yscroll, r_k};

  // Only 4'h9 (busy) and 4'h0 (r_bit_ptr, tb_bg_stub) are ever read back;
  // keeping a 2:1 mux instead of 10:1 saves ~10 LABs on Cyclone V 5CEBA4.
  assign mmio_rdata = (mmio_addr == 4'h9) ? {31'd0, busy} : r_bit_ptr;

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
  (* ramstyle = "M10K, no_rw_check" *) logic signed [7:0] dmap_buf [0:63];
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
  (* ramstyle = "M10K, no_rw_check" *) logic [31:0] bs_line [0:7];
  logic [31:0] bs_rd_w;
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
    S_T_NEXT,
    S_TEX_ROW,
    S_TEX_RD,
    S_TEX_WAIT,
    S_TV_ROW,
    S_TV_ROW2,
    S_TV_RD,
    S_TV_RD_WAIT,
    S_TV_WPREP,
    S_TV_WLOAD,
    S_TV_WR,
    S_TV_WR_WAIT,
    S_AA_ROW,
    S_AAH_ROW2,
    S_AA_RD_WAIT,
    S_AA_WR,
    S_AA_WR_WAIT,
    S_RLE_INIT,
    S_RLE_ROW,
    S_RLE_STEP,
    S_RLE_RD_WAIT,
    S_RLE_WR,
    S_RLE_WR_WAIT
  } state_t;

  // Mode 3 (Orchid TV), Mode 4/5/8/9 (Polygon AA), Mode 10 (RLE 0x8800C920) regs
  logic [24:0] add_sw;
  logic  [8:0] tv_w, tv_t0, tv_need;
  logic  [5:0] tv_idx;
  logic [15:0] tv_p0, aa_p1;
  logic        aa_odd, aa_split, aa_beat, aa_horiz, aa_p1_odd, aa_init;
  logic  [7:0] rle_cnt;
  logic  [1:0] rle_ph;
  logic  [4:0] rle_bi;
  logic        rle_vld, rle_fill, rle_cpy, rle_add, add_nz, add_skip;

  state_t state = S_IDLE;

  // The ramp entry of the pixel S_T_BLK reads this cycle: t_s4 >> 20,
  // offset into the window, as a pair and a half.
  logic signed [31:0] t_s4;
  wire   [7:0] t_e = t_s4[27:20] + 8'd32 + {7'd0, pal_par};
  wire         pal_we = (state == S_T_PAL_WAIT) && mem_rvalid;
  wire         tex_we = (state == S_TEX_WAIT)   && mem_rvalid;
  always_ff @(posedge clk) begin
    if (pal_we) pal[pal_waddr] <= mem_rdata;
    pal_q <= pal[t_e[6:1]];
    if (tex_we) tex_buf[tex_waddr] <= mem_rdata;
    tex_q <= tex_buf[{t_v4[25:20], t_s4[25:21]}];
  end

  logic [31:0] dst_cur;
  logic [31:0] dst_end;

  // Fence active for both panorama (row-by-row) and FMV/parallax (band-by-band
  // via dst_cur, releasing 8 rows / 5120 B per band top-to-bottom).
  assign fence_on = busy && !t_run;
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
  // One address translation for the whole accelerator, driven directly from
  // registers (no pre-adders before va_to_word, keeping 50 MHz setup clean).
  wire  [31:0] bs_want_va = bs_need_w1 ? (r_bit_ptr + 32'd4) : r_bit_ptr;
  wire   [2:0] bs_rd_idx  =
      (state == S_BS_CHECK) ? bs_want_va[4:2] :
      (state == S_RLE_STEP && rle_add) ? ((rle_ph == 2'd2) ? 3'd0 : (t_sh[0] ? (t_sh[3:1] + 3'd1) : t_sh[3:1])) :
      (state == S_RLE_STEP && !rle_add && (rle_ph != 2'd3) && rle_vld && (rle_bi[1:0] == 2'd3)) ? (rle_bi[4:2] + 3'd1) :
      rle_bi[4:2];
  always_ff @(posedge clk) begin
    if (mem_rvalid && ((state == S_BS_READ_WAIT) || (state == S_RLE_RD_WAIT)))
      bs_line[bs_beat] <= mem_rdata;
    bs_rd_w <= bs_line[bs_rd_idx];
  end
  wire   [2:0] va_row     = (state == S_COMP_STREAM)    ? comp_ty :
                            (state == S_UNCOMP_ISSUE)   ? unc_row :
                            (state == S_TILE_ROW_ISSUE) ? {1'b0, tile_row} : 3'd0;
  wire   [4:0] va_blk     = (state == S_UNCOMP_ISSUE)   ? unc_blk :
                            (state == S_TILE_ROW_ISSUE) ? 5'd0 : comp_burst_col;
  wire  [11:0] grid_woff  = {1'b0, va_row, 8'd0} + {3'd0, va_row, 6'd0} + {3'd0, va_blk, 4'd0};
  wire  [31:0] pano_va = (state == S_P_WR_PREP || state == S_COMP_STREAM) ? dst_cur :
                         (state == S_UNCOMP_ISSUE)   ? t_u :
                         (state == S_TILE_ROW_ISSUE) ? tile_base_cur :
                         (state == S_BS_CHECK)       ? {bs_want_va[31:5], 5'd0} :
                         (state == S_DMAP_ISSUE)     ? {dmap_cur_va[31:5], 5'd0} :
                         (state == S_P_ROW)          ? r_bit_ptr :
                         (state == S_TEX_ROW)        ? t_v4 :
                         (state == S_T_PAL || state == S_TV_ROW || state == S_RLE_INIT || (state == S_AA_ROW && aa_horiz)) ? t_gp :
                         (state == S_T_ROW || state == S_TV_ROW2 || state == S_RLE_ROW || state == S_AA_ROW || state == S_AAH_ROW2) ? t_row :
                         r_tile_base;
  wire  [24:0] pano_w      = va_to_word(pano_va);
  wire  [24:0] pano_grid_w = pano_w + {13'd0, grid_woff};

  // Shared 16-word SDRAM burst-length clamp (no 512-word row crossings).
  wire  [24:0] rle_nw     = t_roww + {20'd0, pal_n};
  wire  [24:0] pal_rp     = {pano_w[24:1] - 24'd16, 1'b0} + {17'd0, pal_got};
  wire   [8:0] bcap_w     = (state == S_TEX_RD)      ? add_sw[8:0] :
                            (state == S_T_PAL)       ? pal_rp[8:0] :
                            (state == S_RLE_STEP)    ? ((add_sw[8:0] > t_roww[8:0]) ? add_sw[8:0] : t_roww[8:0]) :
                            (state == S_RLE_WR_WAIT) ? rle_nw[8:0] : pano_w[8:0];
  wire   [8:0] bcap_rem   = (state == S_TEX_RD)      ? {2'd0, 7'd64 - tex_got} :
                            (state == S_T_PAL)       ? {1'b0, 8'd128 - pal_got} :
                            (state == S_RLE_STEP)    ? (t_y[8:0] - tv_w) :
                            (state == S_RLE_WR_WAIT) ? (9'd320 - tv_w) : 9'd16;
  wire   [9:0] bcap_room  = 10'd512 - {1'b0, bcap_w};
  wire   [4:0] bcap_n0    = (bcap_rem < 9'd16) ? bcap_rem[4:0] : 5'd16;
  wire   [4:0] bcap_n     = (bcap_room < {5'd0, bcap_n0}) ? bcap_room[4:0] : bcap_n0;

  // RGB555 saturated add for Mode 13 (0x88016790 additive glow blit)
  wire  [15:0] add_spx = t_sh[0] ? bs_rd_w[31:16] : bs_rd_w[15:0];
  wire  [15:0] add_dpx = mem_wdata[15:0];
  wire   [5:0] add_r   = {1'b0, add_spx[14:10]} + {1'b0, add_dpx[14:10]};
  wire   [5:0] add_g   = {1'b0, add_spx[9:5]}   + {1'b0, add_dpx[9:5]};
  wire   [5:0] add_b   = {1'b0, add_spx[4:0]}   + {1'b0, add_dpx[4:0]};
  wire  [15:0] add_sat = {1'b0, add_r[5] ? 5'd31 : add_r[4:0],
                                add_g[5] ? 5'd31 : add_g[4:0],
                                add_b[5] ? 5'd31 : add_b[4:0]};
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

  task automatic launch_tile_row(input logic [24:0] waddr);
    logic [24:0] aligned;
    begin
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
      tq_rd         <= 7'd0;
      tq_wr         <= 7'd0;
      pal_valid     <= 1'b0;
      tex_valid     <= 1'b0;
    end else begin
      if (mmio_wr && mmio_tri && (mmio_addr == 4'hF))
        tq_wr <= tq_wr + 7'd1;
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
            automatic logic [31:0] dst_start =
                r_dst_base + {20'd0, r_yscroll, 9'd0} + {22'd0, r_yscroll, 7'd0};
            busy          <= 1'b1;
            pano          <= 1'b0;
            bs_line_valid <= 1'b0;
            dst_cur       <= dst_start;
            // 30 bands x 8 rows x 640 B = 0x25800; matches exact last row even
            // when r_yscroll > 0 so fence_hi covers all written scanlines.
            dst_end       <= dst_start + 32'h0002_5800;
            state         <= S_BAND_START;
          end
          default: ;
        endcase
      end

      case (state)
        S_IDLE: begin
          mem_req <= 1'b0;
          mem_wr  <= 1'b0;
          if (tq_count != 7'd0) begin
            busy     <= 1'b1;
            t_run    <= 1'b1;
            t_k      <= 5'd0;
            tq_raddr <= {tq_rd[5:0], 4'd0};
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
            rle_cpy <= 1'b0;
            rle_add <= 1'b0;
            t_u     <= r_tile_base + (dst_cur - r_src_fb);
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
          if (bs_line_valid && (bs_line_tag == bs_want_va[31:5])) begin
            state <= S_BS_EXTRACT;
          end else begin
            bs_fetch_tag  <= bs_want_va[31:5];
            mem_req       <= 1'b1;
            mem_wr        <= 1'b0;
            mem_word_addr <= pano_w;
            mem_burst     <= 5'd16;
            bs_beat       <= 3'd0;
            state         <= S_BS_READ_WAIT;
          end
        end

        S_BS_READ_WAIT: begin
          if (mem_rvalid) begin
            bs_beat <= bs_beat + 3'd1;
          end
          if (mem_done) begin
            bs_line_tag   <= bs_fetch_tag;
            bs_line_valid <= 1'b1;
            state         <= S_BS_CHECK;
          end
        end

        S_BS_EXTRACT: begin
          if (!bs_need_w1 && (r_bit_off >= 5'd15)) begin
            bs_w0      <= bs_rd_w;
            bs_need_w1 <= 1'b1;
            state      <= S_BS_CHECK;
          end else begin
            automatic logic [31:0] s0      = (bs_need_w1 ? bs_w0 : bs_rd_w) << r_bit_off;
            automatic logic [5:0]  rsh     = 6'd46 - {1'b0, r_bit_off};
            automatic logic [31:0] s1      = bs_rd_w >> rsh[4:0];
            automatic logic [17:0] idx18   = bs_need_w1 ? (s0[31:14] | s1[17:0]) : s0[31:14];
            automatic logic [5:0]  next_bo = {1'b0, r_bit_off} + 6'd18;
            bs_need_w1    <= 1'b0;
            tile_base_cur <= r_tile_base + {13'd0, idx18, 1'b0};
            r_bit_off     <= next_bo[4:0];
            if (next_bo >= 6'd32)
              r_bit_ptr <= r_bit_ptr + 32'd4;
            tile_row <= 2'd0;
            state    <= S_TILE_ROW_ISSUE;
          end
        end

        S_TILE_ROW_ISSUE: begin
          launch_tile_row(pano_grid_w);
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
                state    <= S_TILE_ROW_ISSUE;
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
          mem_req       <= 1'b1;
          mem_wr        <= 1'b0;
          mem_word_addr <= pano_grid_w;
          mem_burst     <= 5'd16;
          state         <= S_UNCOMP_WAIT;
        end

        S_UNCOMP_WAIT: begin
          if (mem_rvalid) begin
            mem_wdata <= {mem_rdata, mem_wdata[255:32]};
          end
          if (mem_done) begin
            if (rle_cpy) begin
              add_sw <= add_sw + 25'd16;
              tv_w   <= tv_w + 9'd16;
              t_sh   <= 5'd16;
              state  <= S_RLE_WR;
            end else if (rle_add) begin
              t_sh   <= pal_n;
              rle_ph <= 2'd2;
              state  <= S_RLE_STEP;
            end else begin
              unc_wr_idx <= 4'd0;
              state      <= S_UNCOMP_WRITE;
            end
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
          mem_word_addr <= pano_w;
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
            dmap_wdata <= $signed(dmap_uidx[0] ? mem_wdata[15:8] : mem_wdata[7:0]);
            next_got    = dmap_got + 6'd1;
            dmap_got   <= next_got;
          end
          if (dmap_uidx[0])
            mem_wdata <= {16'd0, mem_wdata[255:16]};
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
                mem_req       <= 1'b1;
                mem_wr        <= 1'b1;
                mem_word_addr <= pano_grid_w;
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
                mem_req       <= 1'b1;
                mem_wr        <= 1'b1;
                mem_word_addr <= pano_grid_w;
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
          mem_word_addr <= pano_grid_w;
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
          tq_raddr <= {tq_rd[5:0], t_k[3:0] + 4'd1};
          t_k      <= t_k + 5'd1;
          case (t_k)
            5'd1:  t_xl   <= tq_q;
            5'd2:  t_xr   <= tq_q;
            5'd3:  t_dxl  <= tq_q;
            5'd4:  t_dxr  <= tq_q;
            5'd5:  t_dur  <= tq_q;
            5'd6:  t_du   <= tq_q;
            5'd7:  t_u    <= tq_q;
            5'd8:  t_gp   <= tq_q;
            5'd9:  t_row  <= tq_q;
            5'd10: t_y    <= tq_q[15:0];
            5'd11: t_rows <= tq_q[15:0];
            5'd12: t_dvr  <= tq_q;
            5'd13: t_dv   <= tq_q;
            5'd14: t_v    <= tq_q;
            5'd15: t_fp   <= tq_q[3:0];
            default: ;
          endcase
          if (t_k == 5'd16) begin
            tq_rd <= tq_rd + 7'd1;
            case (tq_q[3:0])
              4'd3: begin
                t_rows    <= 16'd39;
                tex_valid <= 1'b0;
                state     <= S_TV_ROW;
              end
              4'd4, 4'd5: begin
                aa_horiz <= 1'b0;
                t_dir    <= tq_q[0];
                state    <= S_AA_ROW;
              end
              4'd8, 4'd9: begin
                aa_horiz <= 1'b1;
                aa_init  <= 1'b1;
                t_dir    <= tq_q[0];
                t_xl     <= 32'd0;
                state    <= S_AA_ROW;
              end
              4'd10: begin
                rle_fill <= 1'b0;
                rle_cpy  <= 1'b0;
                rle_add  <= 1'b0;
                state    <= S_RLE_INIT;
              end
              4'd11: begin
                rle_fill <= 1'b1;
                rle_cpy  <= 1'b0;
                rle_add  <= 1'b0;
                rle_vld  <= 1'b0;
                state    <= S_RLE_ROW;
              end
              4'd12: begin
                rle_fill <= 1'b0;
                rle_cpy  <= 1'b1;
                rle_add  <= 1'b0;
                state    <= S_RLE_INIT;
              end
              4'd13: begin
                rle_fill <= 1'b0;
                rle_cpy  <= 1'b0;
                rle_add  <= 1'b1;
                add_skip <= 1'b0;
                state    <= S_RLE_INIT;
              end
              4'd6, 4'd7: begin
                t_is_tex <= 1'b1;
                t_dir    <= tq_q[0];
                tex_r    <= 7'd0;
                t_v4     <= t_gp;
                state    <= S_TEX_ROW;
              end
              default: begin
                t_is_tex <= 1'b0;
                t_dir    <= tq_q[0];
                state    <= S_T_PAL;
              end
            endcase
          end
        end

        // ---------------------------------------------------------------------
        // Mode 6/7: 64x64 texture cache fetch (0x8801B9AC / 0x8801BAEC).
        // ---------------------------------------------------------------------
        S_TEX_ROW: begin
          if (tex_valid && (tex_gp == t_gp) && (tex_fp == t_fp)) begin
            state <= S_T_ROW;
          end else if (tex_r == 7'd64) begin
            tex_valid <= 1'b1;
            tex_gp    <= t_gp;
            tex_fp    <= t_fp;
            state     <= S_T_ROW;
          end else begin
            add_sw    <= {pano_w[24:1], 1'b0};
            tex_got   <= 7'd0;
            tex_waddr <= {tex_r[5:0], 5'd0};
            state     <= S_TEX_RD;
          end
        end

        S_TEX_RD: begin
          if (tex_got == 7'd64) begin
            tex_r <= tex_r + 7'd1;
            t_v4  <= t_v4 + (32'd1 << t_fp);
            state <= S_TEX_ROW;
          end else begin
            pal_n         <= bcap_n;
            mem_req       <= 1'b1;
            mem_wr        <= 1'b0;
            mem_word_addr <= add_sw;
            mem_burst     <= bcap_n;
            state         <= S_TEX_WAIT;
          end
        end

        S_TEX_WAIT: begin
          if (mem_rvalid)
            tex_waddr <= tex_waddr + 11'd1;
          if (mem_done) begin
            add_sw  <= add_sw  + {20'd0, pal_n};
            tex_got <= tex_got + {2'd0, pal_n};
            state   <= S_TEX_RD;
          end
        end

        S_T_PAL: begin
          // pano_w is gp - 64 bytes here. A ramp not in yet is fetched in
          // bursts of up to 16 words that do not cross an SDRAM row.
          if (pal_valid && (pal_gp == t_gp)) begin
            state <= S_T_ROW;
          end else begin
            pal_valid     <= 1'b0;
            pal_par       <= pano_w[0];
            pal_waddr     <= pal_got[6:1];
            pal_n         <= bcap_n;
            mem_req       <= 1'b1;
            mem_wr        <= 1'b0;
            mem_word_addr <= pal_rp;
            mem_burst     <= bcap_n;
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
              t_ma      <= (L < 16'sd0) ? -$signed({L[15], L}) : 17'sd0;
              t_ma_clip <= (L < 16'sd0) ? -$signed({L[15], L}) : 17'sd0;
            end else begin
              vis = (R <= 16'sd319) && (L >= 16'sd0);
              lo  = (R < 16'sd0)   ? 17'sd0   : R;
              hi  = (L > 16'sd319) ? 17'sd319 : L;
              t_ma      <= (L > 16'sd319) ? ($signed({L[15], L}) - 17'sd319) : 17'sd0;
              t_ma_clip <= (L > 16'sd319) ? ($signed({L[15], L}) - 17'sd319) : 17'sd0;
            end
            t_lo    <= lo[8:0];
            t_hi    <= hi[8:0];
            t_mph   <= 3'd0;
            t_mph_v <= 1'b0;
            if (t_y[15] || !vis || (lo > hi))
              state <= S_T_NEXT;
            else
              state <= S_T_MUL;
          end
        end

        S_T_MUL: begin
          t_mph <= t_mph + 3'd1;
          if (!t_is_tex) begin
            case (t_mph[1:0])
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
          end else begin
            // Textured 64x64 triangle: clip_n + sub-pixel frac + (hi-lo) for u then v.
            case (t_mph)
              3'd0: begin
                t_mpr <= t_mp[31:0];            // clip_n * t_du
                t_ma  <= {1'b0, t_xl[15:0]};    // unsigned 16-bit frac
              end
              3'd1: begin
                t_s4  <= t_u + t_mpr;
                t_mpr <= t_mp[47:16];           // (frac * t_du) >>> 16
                t_ma  <= {8'd0, t_hi - t_lo};
              end
              3'd2: begin
                t_s4    <= t_dir ? (t_s4 + t_mpr) : (t_s4 - t_mpr);
                t_mpr   <= t_mp[31:0];          // (hi - lo) * t_du
                t_ma    <= t_ma_clip;
                t_mph_v <= 1'b1;
              end
              3'd3: begin
                if (t_dir) begin
                  t_s4   <= t_s4 + t_mpr;
                  t_step <= -t_du;
                end else begin
                  t_step <= t_du;
                end
                t_mpr <= t_mp[31:0];            // clip_n * t_dv
                t_ma  <= {1'b0, t_xl[15:0]};
              end
              3'd4: begin
                t_v4  <= t_v + t_mpr;
                t_mpr <= t_mp[47:16];           // (frac * t_dv) >>> 16
                t_ma  <= {8'd0, t_hi - t_lo};
              end
              3'd5: begin
                t_v4  <= t_dir ? (t_v4 + t_mpr) : (t_v4 - t_mpr);
                t_mpr <= t_mp[31:0];            // (hi - lo) * t_dv
              end
              default: begin
                if (t_dir) begin
                  t_v4    <= t_v4 + t_mpr;
                  t_vstep <= -t_dv;
                end else begin
                  t_vstep <= t_dv;
                end
                t_blk <= t_lo[8:4];
                t_x   <= {t_lo[8:4], 4'd0};
                t_sh  <= 5'd0;
                state <= S_T_BLK;
              end
            endcase
          end
        end

        S_T_BLK: begin
          automatic logic in_now = (t_sh != 5'd16) && (t_x >= t_lo) && (t_x <= t_hi);
          automatic logic [31:0] pq = t_is_tex ? tex_q : pal_q;
          t_half_d <= t_is_tex ? t_s4[20] : t_e[0];
          t_in_d   <= in_now;
          if (in_now) begin
            t_s4 <= t_s4 + t_step;
            if (t_is_tex) t_v4 <= t_v4 + t_vstep;
          end
          if (t_sh != 5'd16) t_x <= t_x + 9'd1;
          if (t_sh != 5'd0) begin
            mem_wdata <= {(t_in_d ? (t_half_d ? pq[31:16] : pq[15:0]) : 16'd0),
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
          if (t_is_tex) t_v <= t_v + t_dvr;
          t_row  <= t_row + 32'd640;
          t_y    <= t_y + 16'sd1;
          t_rows <= t_rows - 16'd1;
          state  <= S_T_ROW;
        end

        // ---------------------------------------------------------------------
        // Mode 3: Orchid rooftop TV / Jumbotron 39x58 downsample (0x88016140).
        // t_gp = src FB VA, t_row = dst texture VA.
        // ---------------------------------------------------------------------
        S_TV_ROW: begin
          if (t_rows == 16'd0) begin
            t_run <= 1'b0;
            busy  <= 1'b0;
            state <= S_IDLE;
          end else begin
            add_sw  <= {pano_w[24:1], 1'b0};
            tv_t0   <= {8'd0, pano_w[0]};
            tv_w    <= 9'd0;
            tv_idx  <= 6'd0;
            tv_need <= pano_w[0] ? 9'd290 : 9'd288;
            state   <= S_TV_ROW2;
          end
        end

        S_TV_ROW2: begin
          t_roww <= pano_w;
          state  <= S_TV_RD;
        end

        S_TV_RD: begin
          if (tv_w >= tv_need) begin
            tv_idx <= 6'd0;
            state  <= S_TV_WPREP;
          end else begin
            automatic logic [8:0] rem  = tv_need - tv_w;
            automatic logic [9:0] room = 10'd512 - {1'b0, add_sw[8:0]};
            automatic logic [4:0] n    = 5'd16;
            if (rem < 9'd16)       n = rem[4:0];
            if (room < {5'd0, n})  n = room[4:0];
            pal_n         <= n;
            mem_req       <= 1'b1;
            mem_wr        <= 1'b0;
            mem_word_addr <= add_sw;
            mem_burst     <= n;
            state         <= S_TV_RD_WAIT;
          end
        end

        S_TV_RD_WAIT: begin
          if (mem_rvalid) begin
            automatic logic [8:0] t1 = tv_t0 + 9'd2;
            tv_w <= tv_w + 9'd2;
            if (tv_idx < 6'd58) begin
              if (tv_t0[8:1] == tv_w[8:1])
                tv_p0 <= tv_t0[0] ? mem_rdata[31:16] : mem_rdata[15:0];
              if (t1[8:1] == tv_w[8:1]) begin
                automatic logic [15:0] p1 = t1[0] ? mem_rdata[31:16] : mem_rdata[15:0];
                band_we    <= 1'b1;
                band_waddr <= {6'd0, tv_idx};
                band_wdata <= {2'b00, (tv_p0[14:1] & 14'h3def)} + {2'b00, (p1[14:1] & 14'h3def)};
                tv_idx     <= tv_idx + 6'd1;
                tv_t0      <= tv_t0 + 9'd5;
              end
            end
          end
          if (mem_done) begin
            add_sw <= add_sw + {20'd0, pal_n};
            state  <= S_TV_RD;
          end
        end

        S_TV_WPREP: begin
          if (tv_idx == 6'd58) begin
            t_gp   <= t_gp  + 32'd3840;
            t_row  <= t_row + 32'd1928;
            t_rows <= t_rows - 16'd1;
            state  <= S_TV_ROW;
          end else begin
            automatic logic [5:0] rem  = 6'd58 - tv_idx;
            automatic logic [9:0] room = 10'd512 - {1'b0, t_roww[8:0]};
            automatic logic [4:0] n    = 5'd16;
            if (rem < 6'd16)      n = rem[4:0];
            if (room < {5'd0, n}) n = room[4:0];
            pal_n      <= n;
            t_sh       <= 5'd0;
            band_raddr <= {6'd0, tv_idx};
            state      <= S_TV_WLOAD;
          end
        end

        S_TV_WLOAD: begin
          if (t_sh < pal_n)
            band_raddr <= {6'd0, tv_idx} + {7'd0, t_sh} + 12'd1;
          if (t_sh != 5'd0)
            mem_wdata <= {((t_sh <= pal_n) ? band_rdata : 16'd0), mem_wdata[255:16]};
          t_sh <= t_sh + 5'd1;
          if (t_sh == 5'd16) state <= S_TV_WR;
        end

        S_TV_WR: begin
          mem_req       <= 1'b1;
          mem_wr        <= 1'b1;
          mem_word_addr <= t_roww;
          mem_burst     <= pal_n;
          mem_wbe       <= 32'hffff_ffff;
          state         <= S_TV_WR_WAIT;
        end

        S_TV_WR_WAIT: begin
          if (mem_done) begin
            t_roww <= t_roww + {20'd0, pal_n};
            tv_idx <= tv_idx + {1'b0, pal_n};
            state  <= S_TV_WPREP;
          end
        end

        // ---------------------------------------------------------------------
        // Mode 4/5: Polygon Left (0x8801CF80) & Right (0x8801D2A0) AA edges.
        // t_xl = x (16.16), t_dxl = dx (16.16), t_row = row0 FB VA,
        // t_y = y_start, t_rows = rows, t_dir = 0 (Left) / 1 (Right).
        // ---------------------------------------------------------------------
        S_AA_ROW: begin
          if (t_rows == 16'd0) begin
            t_run <= 1'b0;
            busy  <= 1'b0;
            state <= S_IDLE;
          end else if (aa_horiz) begin
            if (aa_init) begin
              add_sw  <= pano_w;
              aa_init <= 1'b0;
              state   <= S_AAH_ROW2;
            end else if (t_xl[15:14] == 2'b00) begin
              add_sw <= t_dir ? (add_sw - 25'd1) : (add_sw + 25'd1);
              t_roww <= t_dir ? (t_roww - 25'd1) : (t_roww + 25'd1);
              t_xl   <= t_xl + t_dxl;
              t_rows <= t_rows - 16'd1;
            end else begin
              aa_odd        <= add_sw[0];
              aa_p1_odd     <= t_roww[0];
              aa_split      <= 1'b1;
              aa_beat       <= 1'b0;
              mem_req       <= 1'b1;
              mem_wr        <= 1'b0;
              mem_word_addr <= {add_sw[24:1], 1'b0};
              mem_burst     <= 5'd2;
              state         <= S_AA_RD_WAIT;
            end
          end else begin
            automatic logic signed [15:0] ix = t_xl[31:16];
            automatic logic vis = (!t_y[15] && (t_y != 16'd0)) &&
                                  (ix >= 16'sd1) && (ix <= 16'sd318) &&
                                  (t_dir || (t_xl[15:14] != 2'b00));
            if (!vis) begin
              t_y    <= t_y + 16'sd1;
              t_xl   <= t_xl + t_dxl;
              t_row  <= t_row + 32'd640;
              t_rows <= t_rows - 16'd1;
            end else begin
              automatic logic [24:0] px_w = pano_w + {16'd0, ix[8:0]};
              automatic logic [24:0] lo_w = t_dir ? px_w : (px_w - 25'd1);
              automatic logic [24:0] rd_w = {lo_w[24:1], 1'b0};
              automatic logic        spl  = lo_w[0] && (rd_w[8:0] == 9'd510);
              t_roww        <= px_w;
              aa_odd        <= lo_w[0];
              aa_split      <= spl;
              aa_beat       <= 1'b0;
              add_sw        <= rd_w + 25'd2;
              mem_req       <= 1'b1;
              mem_wr        <= 1'b0;
              mem_word_addr <= rd_w;
              mem_burst     <= (lo_w[0] && !spl) ? 5'd4 : 5'd2;
              state         <= S_AA_RD_WAIT;
            end
          end
        end

        S_AAH_ROW2: begin
          t_roww <= pano_w;
          state  <= S_AA_ROW;
        end

        S_AA_RD_WAIT: begin
          if (mem_rvalid) begin
            if (!aa_beat) begin
              if (aa_horiz) begin
                tv_p0   <= aa_odd ? mem_rdata[31:16] : mem_rdata[15:0];
                aa_beat <= 1'b1;
              end else if (!aa_odd) begin
                tv_p0 <= mem_rdata[15:0];
                aa_p1 <= mem_rdata[31:16];
              end else begin
                tv_p0   <= mem_rdata[31:16];
                aa_beat <= 1'b1;
              end
            end else begin
              aa_p1 <= (aa_horiz && aa_p1_odd) ? mem_rdata[31:16] : mem_rdata[15:0];
            end
          end
          if (mem_done) begin
            if (aa_split) begin
              aa_split      <= 1'b0;
              mem_req       <= 1'b1;
              mem_wr        <= 1'b0;
              mem_word_addr <= aa_horiz ? {t_roww[24:1], 1'b0} : add_sw;
              mem_burst     <= 5'd2;
            end else begin
              state <= S_AA_WR;
            end
          end
        end

        S_AA_WR: begin
          // tv_p0 = pixel at lo_w, aa_p1 = pixel at lo_w + 1.
          // Right (t_dir=1): pa = nb (aa_p1), pb = self (tv_p0).
          // Left  (t_dir=0): pa = self (aa_p1), pb = nb (tv_p0).
          // Both share the exact same pa/pb assignment!
          automatic logic [15:0] pa = aa_p1;
          automatic logic [15:0] pb = tv_p0;
          automatic logic [15:0] pa2 = {2'b00, pa[15:2]} & 16'h1ce7;
          automatic logic [15:0] pb2 = {2'b00, pb[15:2]} & 16'h1ce7;
          automatic logic [15:0] pa1 = {1'b0,  pa[15:1]} & 16'h3def;
          automatic logic [15:0] pb1 = {1'b0,  pb[15:1]} & 16'h3def;
          automatic logic [15:0] out;
          case (t_xl[15:14])
            2'b00:   out = pa;
            2'b01:   out = pa - pa2 + pb2;
            2'b10:   out = pa1 + pb1;
            default: out = pb - pb2 + pa2;
          endcase
          mem_wdata[15:0] <= out;
          mem_wbe         <= 32'h0000_0003;
          mem_req         <= 1'b1;
          mem_wr          <= 1'b1;
          mem_word_addr   <= t_roww;
          mem_burst       <= 5'd1;
          state           <= S_AA_WR_WAIT;
        end

        S_AA_WR_WAIT: begin
          if (mem_done) begin
            if (aa_horiz) begin
              add_sw <= t_dir ? (add_sw - 25'd1) : (add_sw + 25'd1);
              t_roww <= t_dir ? (t_roww - 25'd1) : (t_roww + 25'd1);
            end else begin
              t_y   <= t_y + 16'sd1;
              t_row <= t_row + 32'd640;
            end
            t_xl   <= t_xl + t_dxl;
            t_rows <= t_rows - 16'd1;
            state  <= S_AA_ROW;
          end
        end

        // ---------------------------------------------------------------------
        // Mode 10: 3-byte/run RLE background decompressor (0x8800C920).
        // t_gp = RLE byte stream VA, t_row = dst FB VA, t_rows = rows (320 px/row).
        // ---------------------------------------------------------------------
        S_RLE_INIT: begin
          add_sw        <= rle_add ? pano_w : {pano_w[24:4], 4'd0};
          rle_bi        <= t_gp[4:0];
          rle_vld       <= 1'b0;
          bs_line_valid <= 1'b0;
          rle_ph        <= 2'd0;
          state         <= S_RLE_ROW;
        end

        S_RLE_ROW: begin
          if (t_rows == 16'd0) begin
            t_run <= 1'b0;
            busy  <= 1'b0;
            state <= S_IDLE;
          end else begin
            t_roww   <= pano_w;
            pal_n    <= bcap_n;
            tv_w     <= 9'd0;
            rle_ph   <= rle_add ? 2'd0 : rle_ph;
            add_skip <= 1'b0;
            t_sh     <= (rle_fill && rle_vld) ? 5'd16 : 5'd0;
            state    <= (rle_fill && rle_vld) ? S_RLE_WR : S_RLE_STEP;
          end
        end

        S_RLE_STEP: begin
          if (rle_cpy) begin
            mem_req       <= 1'b1;
            mem_wr        <= 1'b0;
            mem_word_addr <= add_sw;
            mem_burst     <= 5'd16;
            state         <= S_UNCOMP_WAIT;
          end else if (rle_add && (rle_ph == 2'd0)) begin
            pal_n         <= bcap_n;
            bs_beat       <= 3'd0;
            add_nz        <= 1'b0;
            mem_req       <= 1'b1;
            mem_wr        <= 1'b0;
            mem_word_addr <= add_sw;
            mem_burst     <= bcap_n;
            state         <= S_RLE_RD_WAIT;
          end else if (rle_add && (rle_ph == 2'd1)) begin
            if (!add_nz) begin
              tv_w     <= tv_w + {4'd0, pal_n};
              add_skip <= 1'b1;
              state    <= S_RLE_WR_WAIT;
            end else begin
              mem_req       <= 1'b1;
              mem_wr        <= 1'b0;
              mem_word_addr <= t_roww;
              mem_burst     <= pal_n;
              state         <= S_UNCOMP_WAIT;
            end
          end else if (!rle_fill && !rle_add && (rle_ph != 2'd3)) begin
            if (!rle_vld) begin
              bs_beat       <= 3'd0;
              mem_req       <= 1'b1;
              mem_wr        <= 1'b0;
              mem_word_addr <= add_sw;
              mem_burst     <= 5'd16;
              state         <= S_RLE_RD_WAIT;
            end else begin
              automatic logic [7:0] b = bs_rd_w[{rle_bi[1:0], 3'b000} +: 8];
              case (rle_ph)
                2'd0: begin rle_cnt     <= b; rle_ph <= 2'd1; end
                2'd1: begin tv_p0[15:8] <= b; rle_ph <= 2'd2; end
                default: begin tv_p0[7:0] <= b; rle_ph <= 2'd3; end
              endcase
              rle_bi <= rle_bi + 5'd1;
              if (rle_bi == 5'd31) begin
                add_sw  <= add_sw + 25'd16;
                rle_vld <= 1'b0;
              end
            end
          end else if (rle_add && (rle_ph == 2'd2) && (t_sh == 5'd16)) begin
            t_sh   <= 5'd0;
            rle_ph <= 2'd3;
          end else begin
            automatic logic [15:0] rle_px = (rle_add && (rle_ph == 2'd2)) ? 16'd0 :
                                            rle_add  ? add_sat :
                                            rle_fill ? (t_sh[0] ? t_gp[31:16] : t_gp[15:0]) : tv_p0;
            mem_wdata <= {rle_px, mem_wdata[255:16]};
            t_sh      <= t_sh + 5'd1;
            if (rle_add && (rle_ph == 2'd2)) begin
              // shifting dst right by (16 - pal_n) words before blending
            end else if (rle_fill) begin
              if (t_sh == 5'd15) begin
                rle_vld <= 1'b1;
                state   <= S_RLE_WR;
              end
            end else begin
              tv_w <= tv_w + 9'd1;
              if (!rle_add) begin
                if (rle_cnt == 8'd0)
                  rle_ph <= 2'd0;
                else
                  rle_cnt <= rle_cnt - 8'd1;
              end
              if ((t_sh + 5'd1) == pal_n)
                state <= S_RLE_WR;
            end
          end
        end

        S_RLE_RD_WAIT: begin
          if (mem_rvalid) begin
            bs_beat <= bs_beat + 3'd1;
            if (mem_rdata != 32'd0)
              add_nz <= 1'b1;
          end
          if (mem_done) begin
            rle_vld <= 1'b1;
            if (rle_add)
              rle_ph <= 2'd1;
            state <= S_RLE_STEP;
          end
        end

        S_RLE_WR: begin
          if (t_sh < 5'd16) begin
            mem_wdata <= {16'd0, mem_wdata[255:16]};
            t_sh      <= t_sh + 5'd1;
          end else begin
            if (rle_fill)
              tv_w <= tv_w + {4'd0, pal_n};
            mem_req       <= 1'b1;
            mem_wr        <= 1'b1;
            mem_word_addr <= t_roww;
            mem_burst     <= pal_n;
            mem_wbe       <= 32'hffff_ffff;
            state         <= S_RLE_WR_WAIT;
          end
        end

        S_RLE_WR_WAIT: begin
          if (mem_done || add_skip) begin
            add_skip <= 1'b0;
            if (tv_w == (rle_add ? t_y[8:0] : 9'd320)) begin
              if (rle_add)
                t_gp <= t_gp + t_dxl;
              t_row  <= t_row + 32'd640;
              t_rows <= t_rows - 16'd1;
              state  <= (rle_cpy || rle_add) ? S_RLE_INIT : S_RLE_ROW;
            end else begin
              if (rle_add) begin
                add_sw <= add_sw + {20'd0, pal_n};
                rle_ph <= 2'd0;
              end
              t_roww <= rle_nw;
              pal_n  <= bcap_n;
              t_sh   <= rle_fill ? 5'd16 : 5'd0;
              state  <= rle_fill ? S_RLE_WR : S_RLE_STEP;
            end
          end
        end

        default: state <= S_IDLE;
      endcase
    end
  end
endmodule

`default_nettype wire
