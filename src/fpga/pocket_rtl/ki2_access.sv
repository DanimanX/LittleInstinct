// SPDX-License-Identifier: GPL-3.0-only
`default_nettype none

// ki2_access: memory side of the KI2 background accelerator (v6, area-lean).
//
// * VRAM window: the renderer only touches the rows around the one it is
//   decoding, so VRAM is held as a rolling window of 6 frame rows (3840 bytes,
//   120 lines of 32 bytes) in four 16-bit pixel banks (pixel index mod 4),
//   addressed as a ring. The engine moves the window one row down per row
//   (SV_WINDOW); the row that drops out has already been written back by the
//   row flusher. No address tags: a line's address is its place in the window.
//   Per line: valid (holds the memory's or the frame's data); every valid line is
//   written back when its row is flushed (unchanged lines rewrite the same data).
// * VRAM writes outside the window (the colour table at VRAM 0, the frame-end
//   clear after SV_FLUSH) go straight to memory, one burst each, 8-byte aligned.
// * RAM read streams (0x0800_0000..0x088F_FFFF, read-only here): line slots per
//   stream with read-ahead, as in v5.
// * One SDRAM burst port shaped like ki_bg_accel's (16-bit word address,
//   16-word bursts, 32-bit read beats, 256-bit write data + byte enables).
//   mem_wdata is the only 256-bit buffer, filled 64 bits at a time.
// * Writes to RAM (the renderer's globals at frame end) also go straight to
//   memory, 8 bytes per burst. RAM slots are not updated: the next frame starts
//   with SV_INVAL.
module ki2_access (
  input  wire          clk,
  input  wire          reset,

  input  wire          rd_valid,
  input  wire  [24:0]  rd_va,
  input  wire   [2:0]  rd_stream,
  input  wire   [3:0]  rd_mask,
  input  wire          hint_valid,    // a stream will read from hint_va soon
  input  wire   [2:0]  hint_stream,   // layer 0 or layer 1
  input  wire  [24:0]  hint_va,
  output wire          rd_ready,
  output logic         rd_dv = 1'b0,
  output wire  [63:0]  rd_data,

  input  wire          wr_valid,
  input  wire  [24:0]  wr_va,
  input  wire  [63:0]  wr_data,
  input  wire   [7:0]  wr_be,        // byte enables (window writes use pixel pairs)
  output wire          wr_ready,

  input  wire          sv_valid,
  input  wire   [2:0]  sv_op,         // (address: wr_va, which the engine holds)
  input  wire  [15:0]  sv_mask,
  output wire          sv_ready,
  output logic         sv_done    = 1'b0,
  output logic [19:0]  sv_pmask   = 20'd0,   // SV_ALLOCROW: line i was already present

  input  wire          fl_valid,      // write back window row 1
  output wire          fl_ready,
  output wire          fl_idle,
  output wire          all_idle,     // nothing queued or in flight

  output logic         mem_req       = 1'b0,
  output logic         mem_wr        = 1'b0,
  output logic [24:0]  mem_word_addr = 25'd0,
  output wire   [4:0]  mem_burst,          // driven below: always a 16-word line
  output logic [255:0] mem_wdata     = 256'd0,
  output logic [31:0]  mem_wbe       = 32'hffff_ffff,
  input  wire          mem_ready,
  input  wire  [31:0]  mem_rdata,
  input  wire          mem_rvalid,
  input  wire          mem_done,

  output logic         err_addr = 1'b0,
  // overlap fence: the window's first line; everything below it in the frame
  // has been written back and is not touched again (the window only slides
  // once the row leaving it is written back)
  output wire          win_on,
  output wire  [13:0]  win_line
`ifdef KI2_STATS
  , output wire [1:0]  dbg_miss   // {RAM read waiting on a fetch already under way, new RAM miss}
  , output wire [2:0]  dbg_wst    // write stall: {window line missing, unit busy, write-through}
  , output wire [3:0]  dbg_st
`endif
);
  // Quartus does not take a port's initialiser as its driver (Warning 10034:
  // it left this at 0 on hardware, so every engine burst asked for 0 words).
  assign mem_burst = 5'd16;

  localparam logic [2:0] SV_SKIPFILL = 3'd1;  // VRAM line: merge masked pixels from memory
  localparam logic [2:0] SV_FLUSH    = 3'd3;  // write back the window, then close it
  localparam logic [2:0] SV_INVAL    = 3'd4;  // forget everything
  localparam logic [2:0] SV_ALLOCROW = 3'd5;  // claim one 20-line row without fetching
  localparam logic [2:0] SV_WINDOW   = 3'd6;  // window starts at sv_va (row aligned)
  localparam int NRS = 27;
  localparam int NL  = 120;                   // window lines

  // ---------------------------------------------------------------------------
  // address decode (pure functions of their arguments)
  // ---------------------------------------------------------------------------
  // addresses arrive as {ram, 24 bits}: VRAM offset (< 0x8_0000), or the low
  // 24 bits of a 0x88xx_xxxx RAM pointer (< 0x90_0000)
  function automatic logic [1:0] space_of(input logic [24:0] p);  // 0 VRAM, 1 RAM, 2 bad
    if (!p[24]) space_of = (p[23:19] == 5'd0) ? 2'd0 : 2'd2;
    else        space_of = (p[23:20] <= 4'h8) ? 2'd1 : 2'd2;
  endfunction
  function automatic logic [22:0] off_of(input logic [24:0] p);
    if (!p[24])     off_of = {4'd0, p[18:0]};
    else if (p[23]) off_of = {3'd0, p[19:0]};                 // 1 MiB alias
    else            off_of = p[22:0];
  endfunction
  // layer 0, layer 1, special: 4 slots each (line[1:0]); command, displacement,
  // RLE: 2 slots each (line[0]); misc: 1
  function automatic logic [4:0] rslot(input logic [2:0] st, input logic [17:0] line);
    // layers 0 and 1: 8 lines each (the decode reads up to 4 lines either
    // side of its position); special layer 4; command, displacement, RLE 2
    if (st < 3'd2)       rslot = {1'b0, st[0], line[2:0]};
    else if (st == 3'd2) rslot = {3'b100, line[1:0]};
    else if (st < 3'd6)  rslot = 5'd20 + {1'b0, st - 3'd3, 1'b0} + {4'd0, line[0]};
    else                 rslot = 5'd26;
  endfunction
  function automatic logic [24:0] word_of_vram(input logic [13:0] line);
    word_of_vram = {7'd0, line, 4'd0};                 // KI_STORE_LOW = 0
  endfunction
  function automatic logic [24:0] word_of_ram(input logic [17:0] line);
    logic [27:0] s28;
    begin
      s28 = 28'h010_0000 + {5'd0, line, 5'd0};          // KI_STORE_MAIN
      word_of_ram = s28[25:1];
    end
  endfunction
  // ring position of window row r (0..5) in pixels / lines
  function automatic logic [10:0] row_px(input logic [2:0] r);
    row_px = {r, 8'd0} + {2'd0, r, 6'd0};               // r * 320
  endfunction
  function automatic logic [6:0] row_line(input logic [2:0] r);
    row_line = {r, 4'd0} + {2'd0, r, 2'd0};             // r * 20
  endfunction
  function automatic logic [2:0] inc6(input logic [2:0] r);
    inc6 = (r == 3'd5) ? 3'd0 : r + 3'd1;
  endfunction
  function automatic logic [6:0] inc120(input logic [6:0] l);
    inc120 = (l == 7'd119) ? 7'd0 : l + 7'd1;
  endfunction

  // ---------------------------------------------------------------------------
  // window state
  // ---------------------------------------------------------------------------
  logic         win_en  = 1'b0;
  assign win_on = win_en;
  logic  [13:0] wb_line = 14'd0;      // VRAM line number of window row 0
  logic   [2:0] rs0     = 3'd0;       // ring row holding window row 0
  logic [NL-1:0] vt_valid = '0;
  wire   [10:0] base_q  = row_px(rs0);

  // where a VRAM byte offset falls in the window
  //   p: pixel offset from the window start, q: ring pixel, rl: window line
  function automatic logic [10:0] ring_of(input logic [10:0] p, input logic [10:0] bq);
    logic [11:0] s;
    begin
      s = {1'b0, p} + {1'b0, bq};
      ring_of = (s >= 12'd1920) ? s[10:0] - 11'd1920 : s[10:0];
    end
  endfunction

  // ---------------------------------------------------------------------------
  // RAM slots
  // ---------------------------------------------------------------------------
  // line tags: one write port, read three ways (MLAB copies)
  // (three copies of a 1-write 1-read MLAB, one per lookup)
  logic        rtw_en;
  logic  [4:0] rtw_idx;
  logic [17:0] rtw_line;
  wire [17:0] rtq_A, rtq_B, rtq_P;
  logic [NRS-1:0] rt_valid = '0;
  logic [NRS-1:0] rt_fly   = '0;    // a fetch into the slot is under way

  // ---------------------------------------------------------------------------
  // pixel banks
  // ---------------------------------------------------------------------------
  logic  [8:0] vb_raddr [0:3];
  logic [15:0] vb_rdata [0:3];
  logic        vb_we    [0:3];
  logic  [8:0] vb_waddr [0:3];
  logic [15:0] vb_wdata [0:3];
  logic  [6:0] rb_raddr [0:3];
  logic [15:0] rb_rdata [0:3];
  logic        rb_we    [0:3];
  logic  [6:0] rb_waddr [0:3];
  logic [15:0] rb_wdata [0:3];

  genvar gb;
  generate
    for (gb = 0; gb < 4; gb++) begin : g_banks
      (* ramstyle = "M10K, no_rw_check" *) logic [15:0] vmem [0:511];
      (* ramstyle = "M10K, no_rw_check" *) logic [15:0] rmem [0:127];
      always_ff @(posedge clk) begin
        if (vb_we[gb]) vmem[vb_waddr[gb]] <= vb_wdata[gb];
        vb_rdata[gb] <= vmem[vb_raddr[gb]];
        if (rb_we[gb]) rmem[rb_waddr[gb]] <= rb_wdata[gb];
        rb_rdata[gb] <= rmem[rb_raddr[gb]];
      end
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // read channel
  // ---------------------------------------------------------------------------
  wire  [1:0] rd_sp   = space_of(rd_va);
  wire [22:0] rd_off  = off_of(rd_va);
  wire [21:0] rd_px   = rd_off[22:1];
  // lanes falling into the next 16-pixel line
  wire  [3:0] rd_inB;
  assign rd_inB[0] = 1'b0;
  assign rd_inB[1] = (rd_px[3:0] == 4'd15);
  assign rd_inB[2] = (rd_px[3:0] >= 4'd14);
  assign rd_inB[3] = (rd_px[3:0] >= 4'd13);
  wire rd_needA = |(rd_mask & ~rd_inB);
  wire rd_needB = |(rd_mask & rd_inB);

  // VRAM: window position
  wire [18:0] rd_woff = rd_off[18:0] - {wb_line, 5'd0};
  wire [10:0] rd_p    = rd_woff[11:1];
  wire        rd_inw  = win_en && (rd_woff < 19'd3840) &&
                        !(rd_needB && rd_p[10:4] == 7'd119);
  wire [10:0] rd_q    = ring_of(rd_p, base_q);
  wire  [6:0] rd_vlA  = rd_q[10:4];
  wire  [6:0] rd_vlB  = inc120(rd_vlA);
  wire vh_rdA = vt_valid[rd_vlA];
  wire vh_rdB = vt_valid[rd_vlB];

  // RAM: slots
  wire [17:0] rd_lA = rd_px[21:4];
  wire [17:0] rd_lB = rd_lA + 18'd1;
  wire  [4:0] rs_A  = rslot(rd_stream, rd_lA);
  wire  [4:0] rs_B  = rslot(rd_stream, rd_lB);
  ki2_mlab #(.W(18), .AW(5)) u_rtA (.clk(clk), .we(rtw_en), .wa(rtw_idx), .wd(rtw_line), .ra(rs_A), .q(rtq_A));
  ki2_mlab #(.W(18), .AW(5)) u_rtB (.clk(clk), .we(rtw_en), .wa(rtw_idx), .wd(rtw_line), .ra(rs_B), .q(rtq_B));
  wire rh_rdA = rt_valid[rs_A] && (rtq_A == rd_lA);
  wire rh_rdB = rt_valid[rs_B] && (rtq_B == rd_lB);

  wire rd_hitA = (rd_sp == 2'd0) ? vh_rdA : rh_rdA;
  wire rd_hitB = (rd_sp == 2'd0) ? vh_rdB : rh_rdB;
  wire rd_bad  = (rd_sp == 2'd2) || (rd_sp == 2'd0 && !rd_inw);
  wire rd_res  = rd_bad || ((!rd_needA || rd_hitA) && (!rd_needB || rd_hitB));
  wire rd_missA = rd_needA && !rd_hitA;    // else the miss is line B
  wire [17:0] rd_miss_line = rd_missA ? rd_lA : rd_lB;
  wire  [4:0] rm_slot      = rd_missA ? rs_A : rs_B;

  // ---------------------------------------------------------------------------
  // write channel (VRAM)
  // ---------------------------------------------------------------------------
  wire  [1:0] wr_sp   = space_of(wr_va);
  wire [22:0] wr_off  = off_of(wr_va);
  wire [21:0] wr_px   = wr_off[22:1];
  wire  [3:0] wr_inB;
  assign wr_inB[0] = 1'b0;
  assign wr_inB[1] = (wr_px[3:0] == 4'd15);
  assign wr_inB[2] = (wr_px[3:0] >= 4'd14);
  assign wr_inB[3] = (wr_px[3:0] >= 4'd13);
  wire  [3:0] wr_mask = {wr_be[6], wr_be[4], wr_be[2], wr_be[0]};
  wire wr_needA = |(wr_mask & ~wr_inB);
  wire wr_needB = |(wr_mask & wr_inB);
  wire [18:0] wr_woff = wr_off[18:0] - {wb_line, 5'd0};
  wire [10:0] wr_p    = wr_woff[11:1];
  wire        wr_inw  = win_en && (wr_woff < 19'd3840) &&
                        !(wr_needB && wr_p[10:4] == 7'd119);
  wire [10:0] wr_q    = ring_of(wr_p, base_q);
  wire  [6:0] wr_vlA  = wr_q[10:4];
  wire  [6:0] wr_vlB  = inc120(wr_vlA);
  wire vh_wrA = vt_valid[wr_vlA];
  wire vh_wrB = vt_valid[wr_vlB];
  wire wr_res  = wr_inw && (!wr_needA || vh_wrA) && (!wr_needB || vh_wrB);
  wire wr_thru = ((wr_sp == 2'd0) && !wr_inw) || (wr_sp == 2'd1);    // straight to memory
  wire wr_missA = wr_needA && !vh_wrA;
  // demand fetch: the missing line's VRAM line number (line A, or the next)
  wire        dm_rd    = rd_valid && !rd_res;
  wire [13:0] dm_vline = (dm_rd ? rd_off[18:5] : wr_off[18:5]) +
                         {13'd0, dm_rd ? !rd_missA : !wr_missA};

  // ---------------------------------------------------------------------------
  // memory port ownership
  // ---------------------------------------------------------------------------
  // 0 none, 1 service, 2 read-ahead, 3 flusher
  logic  [1:0] mp_own   = 2'd0;
  logic        tx_vram  = 1'b0;      // read into the window (else a RAM slot)
  // (a window fill's ring line and pixel mask are j_vl / j_mask, which hold
  // while it lands: only A_IDLE changes them)
  logic  [4:0] tx_rslot = 5'd0;
  logic  [3:0] beat     = 4'd0;
  logic        tx_rd    = 1'b0;
  // free from the cycle the current transaction ends (its done), so the next
  // request goes out one cycle sooner; whatever starts then names its address
  // itself (ma_word still describes the transaction that is ending)
  wire         port_free = ((mp_own == 2'd0) || mem_done) && !mem_req;

  // ---------------------------------------------------------------------------
  // service state machine
  // ---------------------------------------------------------------------------
  typedef enum logic [3:0] {
    A_IDLE, A_VFETCH, A_VFETCH_TX, A_RFETCH, A_RFETCH_TX,
    A_WT, A_WT_TX, A_FLUSH, A_FLUSH_W, A_INVAL, A_WIN
  } astate_t;
  astate_t st = A_IDLE;

  wire idle = (st == A_IDLE) && !sv_done;
  // a read outside the window / RAM is answered (with junk) and flagged
  assign rd_ready = idle && rd_valid && rd_res;
  wire wr_acc_win = idle && wr_valid && wr_res;
  logic  [1:0] wt_k = 2'd0;
  assign wr_ready = wr_acc_win || ((st == A_WT) && (mp_own == 2'd1) && (wt_k == 2'd3));
  assign sv_ready = idle && sv_valid && !rd_valid && !wr_valid;
  wire rd_fire   = rd_ready;
  wire rd_fire_v = rd_fire && (rd_sp == 2'd0);

  logic        j_keep  = 1'b0;      // SKIPFILL: merge only, validity unchanged
  logic        j_rep   = 1'b0;      // report sv_done when the fetch lands
  logic  [6:0] j_vl    = 7'd0;      // ring line to fill
  logic [17:0] j_line  = 18'd0;     // the line to fetch: VRAM ([13:0]) or RAM
  logic  [4:0] j_rslot = 5'd0;
  logic [15:0] j_mask  = 16'hffff;
  logic  [2:0] fr      = 3'd0;      // SV_FLUSH: window row being queued
  logic [13:0] j_nb    = 14'd0;     // SV_WINDOW: new window start

  // ---------------------------------------------------------------------------
  // row flusher: queue of (ring line start, VRAM line start); 20 lines each
  // ---------------------------------------------------------------------------
  logic  [1:0] fq_n = 2'd0;
  logic  [6:0] fq_rl0 = 7'd0, fq_rl1 = 7'd0;
  logic [13:0] fq_vl0 = 14'd0, fq_vl1 = 14'd0;
  typedef enum logic [2:0] { F_IDLE, F_CHECK, F_RDY, F_READ, F_TX, F_NEXT } fstate_t;
  fstate_t fs = F_IDLE;
  logic  [6:0] f_rl   = 7'd0;       // ring line
  logic [13:0] f_vl   = 14'd0;      // VRAM line
  logic  [4:0] f_l    = 5'd0;       // line within the row
  logic  [2:0] f_k    = 3'd0;       // reads issued
  logic  [2:0] f_g    = 3'd0;       // reads captured
  logic        f_pend = 1'b0;
  wire         f_gnt  = (fs == F_READ) && (f_k < 3'd4) && !rd_fire_v;
  // The flusher gathers a line into mem_wdata before it asks for the port, so
  // the write goes out the moment the port is free (gathering after the claim
  // left the port idle 8-10 cycles per line). mem_wdata is the flusher's while
  // it gathers or waits (f_hold); a write-through, its only other user, waits.
  wire         f_hold  = (fs == F_READ) || (fs == F_RDY);
  logic        f_iss   = 1'b0;      // the port logic issued the gathered line
  // service-side queue pushes (SV_FLUSH) take precedence over the engine's
  wire         sq_push = (st == A_FLUSH) && (fq_n != 2'd2);
  assign fl_ready = (fq_n != 2'd2) && !(st == A_FLUSH);
  assign fl_idle  = (fq_n == 2'd0) && (fs == F_IDLE);
  // first line not known to be written back: the window's start. The window
  // only jumps when it is first opened (nothing queued yet); after that it
  // slides a row at a time, and only once the row leaving it is written back.
  assign win_line = wb_line;
  assign all_idle = fl_idle && (st == A_IDLE) && (mp_own == 2'd0) && !mem_req;

  // rows queued for write-back: window row fr (SV_FLUSH) or, for the
  // engine's row flush, window row 1 (the row above the staging row)
  wire [2:0]  pr_row  = sq_push ? fr : 3'd1;
  wire [3:0]  fr_sum  = {1'b0, rs0} + {1'b0, pr_row};
  wire [2:0]  fr_ring = (fr_sum >= 4'd6) ? fr_sum[2:0] - 3'd6 : fr_sum[2:0];
  wire [13:0] fr_vline = wb_line + {7'd0, row_line(pr_row)};

  // ---------------------------------------------------------------------------
  // bank address muxing
  // ---------------------------------------------------------------------------
  logic [1:0] rd_rot_q = 2'd0;
  logic       rd_sp_q  = 1'b0;
  wire  [8:0] rd_w0 = rd_q[10:2];
  wire  [8:0] rd_w1 = (rd_w0 == 9'd479) ? 9'd0 : rd_w0 + 9'd1;
  wire  [8:0] wr_w0 = wr_q[10:2];
  wire  [8:0] wr_w1 = (wr_w0 == 9'd479) ? 9'd0 : wr_w0 + 9'd1;
  wire  [1:0] rd_g  = rd_px[3:2];
  generate
    for (gb = 0; gb < 4; gb++) begin : g_bmux
      localparam logic [1:0] GB  = gb;
      localparam logic       GB1 = gb % 2;
      wire        r_nx   = (GB < rd_px[1:0]);          // bank holds a pixel of the next group
      wire        w_nx   = (GB < wr_px[1:0]);
      wire  [1:0] w_lane = GB - wr_px[1:0];
      wire  [3:0] f_pix  = {beat[2:0], 1'b0} + {3'd0, GB1};
      wire        f_mine = tx_rd && mem_rvalid && (f_pix[1:0] == GB);
      wire [15:0] f_data = (gb & 1) ? mem_rdata[31:16] : mem_rdata[15:0];
      wire  [1:0] r_word = rd_g + {1'b0, r_nx};
      wire        r_lnB  = r_nx && (rd_g == 2'd3);

      always_comb begin
        if (rd_fire_v) vb_raddr[gb] = r_nx ? rd_w1 : rd_w0;
        else           vb_raddr[gb] = {f_rl, f_k[1:0]};
        rb_raddr[gb] = {r_lnB ? rs_B : rs_A, r_word};
        if (f_mine && tx_vram) begin
          vb_we[gb]    = j_mask[f_pix];
          vb_waddr[gb] = {j_vl, f_pix[3:2]};
          vb_wdata[gb] = f_data;
        end else begin
          vb_we[gb]    = wr_acc_win && wr_mask[w_lane];
          vb_waddr[gb] = w_nx ? wr_w1 : wr_w0;
          vb_wdata[gb] = wr_data[16*w_lane +: 16];
        end
        rb_we[gb]    = f_mine && !tx_vram;
        rb_waddr[gb] = {tx_rslot, f_pix[3:2]};
        rb_wdata[gb] = f_data;
      end
    end
  endgenerate

  genvar gl;
  generate
    for (gl = 0; gl < 4; gl++) begin : g_lanes
      localparam logic [1:0] GL = gl;
      wire [1:0] bk = rd_rot_q + GL;
      assign rd_data[16*gl +: 16] = rd_sp_q ? rb_rdata[bk] : vb_rdata[bk];
    end
  endgenerate

  // ---------------------------------------------------------------------------
  // read-ahead: three request registers, newest wins
  //   0: the line after the one a read just used (when not resident)
  //   1, 2: the next row's layer 0 / layer 1 records (engine hints)
  // checked against the slot's tag when issued
  // ---------------------------------------------------------------------------
  logic  [2:0] pq_v = 3'd0;
  logic [17:0] pq_line [0:2];
  logic  [4:0] pq_slot0;            // (entries 1, 2: streams 0, 1, slot from the line)
  wire   [1:0] pq_i  = pq_v[0] ? 2'd0 : pq_v[1] ? 2'd1 : 2'd2;
  wire  [17:0] pa_line = pq_line[pq_i];
  wire   [4:0] pa_slot = (pq_i == 2'd0) ? pq_slot0 : {1'b0, pq_i[1], pa_line[2:0]};
  ki2_mlab #(.W(18), .AW(5)) u_rtP (.clk(clk), .we(rtw_en), .wa(rtw_idx), .wd(rtw_line), .ra(pa_slot), .q(rtq_P));
  wire         pa_res  = rt_valid[pa_slot] && (rtq_P == pa_line);
  // the word address of whichever transaction starts this cycle (one at a time):
  // flusher (port held, 3), write-through (port held, 1), demand fetch, read-ahead
  wire         ma_wt   = (mp_own == 2'd1) && (st == A_WT);
  wire         ma_ram  = (mp_own == 2'd3) ? 1'b0 : ma_wt ? (wr_sp == 2'd1) : (st != A_VFETCH);
  wire  [17:0] ma_line = (mp_own == 2'd3) ? {4'd0, f_vl} : ma_wt ? wr_off[22:5] :
                         (st == A_VFETCH || st == A_RFETCH) ? j_line : pa_line;
  wire  [24:0] ma_word = ma_ram ? word_of_ram(ma_line) : word_of_vram(ma_line[13:0]);
  wire         pa_any  = |pq_v;
  wire         pa_skip = pa_any && (pa_res || rt_fly[pa_slot]);   // nothing to do
  wire         pa_go   = pa_any && !pa_skip && st != A_INVAL;
  wire hint_l_ok = (space_of(hint_va) == 2'd1);
  wire [22:0] hint_off = off_of(hint_va);
  wire  dm_rmiss = (st == A_IDLE) && !sv_ready && rd_valid && !rd_res && rd_sp == 2'd1;
  wire  dm_rnew  = dm_rmiss && !rt_fly[rm_slot];
`ifdef KI2_STATS
  assign dbg_miss = {rd_valid && rd_sp == 2'd1 && !rd_res && rt_fly[rm_slot],
                     rd_valid && rd_sp == 2'd1 && !rd_res && !rt_fly[rm_slot]};
  assign dbg_st = st;
  assign dbg_wst = {wr_valid && !wr_ready && wr_inw && !wr_res,
                    wr_valid && !wr_ready && wr_res && !idle,
                    wr_valid && !wr_ready && !wr_inw};
`endif
  wire  pa_issue = port_free && (st == A_IDLE) && pa_go && !(pq0_set && pq_i == 2'd0) &&
                   !hint_valid && !(rd_valid && !rd_res);
  always_comb begin
    rtw_en   = dm_rnew || pa_issue;
    rtw_idx  = dm_rnew ? rm_slot : pa_slot;
    rtw_line = dm_rnew ? rd_miss_line : pa_line;
  end
  // command, displacement, RLE streams: the line after the one just used
  wire  rd_pf = rd_fire && rd_sp == 2'd1 && rd_stream >= 3'd2 && rd_stream < 3'd6 &&
                !rd_needB && !rh_rdB && !rt_fly[rs_B];
  // layers 0 and 1: keep fetching up to 3 lines past the furthest line read
  // so far. Per layer: pf_nx, the next line to request, and pf_c = pf_nx -
  // (furthest line read), 1..4. A read more than 16 lines from pf_nx (12-bit
  // distance; a miss of that only costs speed) starts the layer again there.
  // Requests go through read-ahead entry 0, which drops lines already present.
  logic [17:0] pf_nx [0:1];
  logic  [2:0] pf_c  [0:1];
  wire  [17:0] rd_top  = rd_needB ? rd_lB : rd_lA;
  wire         pf_rd   = rd_fire && rd_sp == 2'd1 && rd_stream < 3'd2;
  wire         pf_r    = rd_stream[0];
  wire  [11:0] pf_e    = rd_top[11:0] - pf_nx[pf_r][11:0];  // read line - next request
  wire  [11:0] pf_ne   = 12'd0 - pf_e;                      // > 0: lines short of pf_nx
  wire         pf_jump = !((pf_e[11:4] == 8'd0) || (&pf_e[11:4]));
  wire         pf_past = pf_jump || !pf_e[11];              // at or beyond pf_nx: restart
  wire         pf_adv  = !pf_past && (pf_ne[11:3] == 9'd0) && (pf_ne[2:0] < pf_c[pf_r]);
  wire  [17:0] pf_top1 = rd_top + 18'd1;
  wire pf_w0 = (pf_c[0] <= 3'd3);
  wire pf_w1 = (pf_c[1] <= 3'd3);
  wire       pf_s    = !pf_w0;
  wire [17:0] pf_line = pf_nx[pf_s];
  wire [17:0] pf_inc  = pf_line + 18'd1;
  wire       pf_go = !pq_v[0] && !rd_pf && (pf_w0 || pf_w1);
  wire       pq0_set = rd_pf || pf_go;

  // window row masks for SV_WINDOW / SV_ALLOCROW (ring row r = lines 20r..20r+19)
  function automatic logic [NL-1:0] rowmask(input logic [2:0] r);
    rowmask = {{(NL-20){1'b0}}, 20'hFFFFF} << row_line(r);
  endfunction
  // service ops: the address is on the write channel (wr_va), idle then
  wire  [6:0] sv_vl  = wr_vlA;
  wire  [2:0] sv_rr  = (sv_vl >= 7'd100) ? 3'd5 : (sv_vl >= 7'd80) ? 3'd4 :
                       (sv_vl >= 7'd60)  ? 3'd3 : (sv_vl >= 7'd40) ? 3'd2 :
                       (sv_vl >= 7'd20)  ? 3'd1 : 3'd0;
  wire        sv_inw  = win_en && (wr_woff < 19'd3840);
  wire [13:0] sv_vline = wr_off[18:5];
  logic [19:0] sv_rowvalid;
  always_comb
    case (sv_rr)
      3'd0: sv_rowvalid = vt_valid[19:0];
      3'd1: sv_rowvalid = vt_valid[39:20];
      3'd2: sv_rowvalid = vt_valid[59:40];
      3'd3: sv_rowvalid = vt_valid[79:60];
      3'd4: sv_rowvalid = vt_valid[99:80];
      default: sv_rowvalid = vt_valid[119:100];
    endcase

  // ---------------------------------------------------------------------------
  // sequential logic
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk) begin
    rd_dv    <= rd_fire;
    sv_done  <= 1'b0;
    if (rd_fire) begin
      rd_rot_q <= rd_px[1:0];          // the ring keeps pixel index mod 4
      rd_sp_q  <= (rd_sp == 2'd1);
      if (rd_bad) err_addr <= 1'b1;
    end
    if (wr_valid && wr_sp == 2'd2) err_addr <= 1'b1;
    // read-ahead requests
    if (pa_skip) pq_v[pq_i] <= 1'b0;
    if (rd_pf) begin
      pq_v[0] <= 1'b1; pq_line[0] <= rd_lB; pq_slot0 <= rs_B;
    end else if (pf_go) begin
      pq_v[0] <= 1'b1; pq_line[0] <= pf_line; pq_slot0 <= rslot({2'b00, pf_s}, pf_line);
    end
    for (int q = 0; q < 2; q++) begin
      if (pf_rd && pf_r == q[0] && pf_past) begin
        pf_nx[q] <= pf_top1;                       // start again past this read
        pf_c[q]  <= 3'd1;
      end else if (pf_rd && pf_r == q[0] && pf_adv) begin
        pf_c[q]  <= pf_ne[2:0] + ((pf_go && pf_s == q[0]) ? 3'd1 : 3'd0);
        if (pf_go && pf_s == q[0]) pf_nx[q] <= pf_inc;
      end else if (pf_go && pf_s == q[0]) begin
        pf_nx[q] <= pf_inc;
        pf_c[q]  <= pf_c[q] + 3'd1;
      end
    end
    if (reset) for (int q = 0; q < 2; q++) begin
      pf_nx[q] <= 18'd0;
      pf_c[q]  <= 3'd7;                           // nothing to fetch yet
    end
    if (hint_valid && hint_l_ok) begin
      pq_v[hint_stream[0] ? 2 : 1] <= 1'b1;
      pq_line[hint_stream[0] ? 2 : 1] <= hint_off[22:5];
    end

    // ---- memory port -------------------------------------------------------
    if (mem_ready) mem_req <= 1'b0;
    f_iss <= 1'b0;
    if (mp_own != 2'd0) begin
      if (mem_rvalid) beat <= beat + 4'd1;
      if (mem_done) begin
        tx_rd  <= 1'b0;
        mp_own <= 2'd0;
        if (mp_own == 2'd2) begin
          rt_fly[tx_rslot]   <= 1'b0;
          rt_valid[tx_rslot] <= 1'b1;
        end
      end
    end
    if (port_free) begin
      // services start their own transactions (A_* states below)
      if (pa_issue) begin
        mp_own  <= 2'd2;
        tx_rd   <= 1'b1;
        tx_vram <= 1'b0;
        tx_rslot <= pa_slot;
        beat    <= 4'd0;
        rt_valid[pa_slot] <= 1'b0;
        rt_fly[pa_slot]   <= 1'b1;
        pq_v[pq_i]        <= 1'b0;
        mem_req <= 1'b1;
        mem_wr  <= 1'b0;
        mem_word_addr <= word_of_ram(pa_line);
      end else if (fs == F_RDY &&
                   ((st == A_IDLE && !(rd_valid && !rd_res) && !(wr_valid && !wr_res) && !sv_valid) ||
                    st == A_WIN || st == A_FLUSH || st == A_FLUSH_W)) begin
        mp_own  <= 2'd3;
        mem_req <= 1'b1;
        mem_wr  <= 1'b1;
        mem_word_addr <= word_of_vram(f_vl);
        mem_wbe <= 32'hffff_ffff;
        tx_rd   <= 1'b0;
        f_iss   <= 1'b1;
      end
    end

    // ---- flusher -----------------------------------------------------------
    case (fs)
      F_IDLE: begin
        if (fq_n != 2'd0) begin
          f_rl <= fq_rl0;
          f_vl <= fq_vl0;
          f_l  <= 5'd0;
          fs   <= F_CHECK;
        end
      end
      F_CHECK: begin
        if (st == A_VFETCH_TX && j_vl == f_rl) begin
          // a merge into this line is landing: wait for it
        end else if (vt_valid[f_rl]) begin
          // mem_wdata is free unless a write is waiting to be taken or a
          // write-through is shifting its data in
          if (!(mem_req && mem_wr) && st != A_WT) begin
            f_k <= 3'd0; f_g <= 3'd0; f_pend <= 1'b0;
            fs  <= F_READ;
          end
        end else begin
          fs <= F_NEXT;
        end
      end
      F_RDY: begin
        if (f_iss) fs <= F_TX;                   // issued by the port logic above
        // a merge into this line started after it was gathered: gather again
        else if ((st == A_VFETCH || st == A_VFETCH_TX) && j_vl == f_rl) fs <= F_CHECK;
      end
      F_READ: begin
        if (f_pend) begin
          mem_wdata <= {vb_rdata[3], vb_rdata[2], vb_rdata[1], vb_rdata[0], mem_wdata[255:64]};
          f_g <= f_g + 3'd1;
        end
        f_pend <= f_gnt;
        if (f_gnt) f_k <= f_k + 3'd1;
        if ((st == A_VFETCH || st == A_VFETCH_TX) && j_vl == f_rl) fs <= F_CHECK;
        else if (f_g == 3'd4) fs <= F_RDY;
      end
      F_TX: begin
        // the bridge copies the data when it takes the request: start on the
        // next line while this one is still being written
        if (!mem_req) fs <= F_NEXT;
      end
      default: begin  // F_NEXT
        f_rl <= inc120(f_rl);
        f_vl <= f_vl + 14'd1;
        if (f_l == 5'd19) begin
          fs <= F_IDLE;
        end else begin
          f_l <= f_l + 5'd1;
          fs  <= F_CHECK;
        end
      end
    endcase
    // queue bookkeeping
    begin
      logic push, pop;
      logic  [6:0] p_rl;
      logic [13:0] p_vl;
      push = sq_push || (fl_valid && fl_ready);
      p_rl = row_line(fr_ring);
      p_vl = fr_vline;
      pop  = (fs == F_IDLE) && (fq_n != 2'd0);
      if (pop) begin
        fq_rl0 <= fq_rl1; fq_vl0 <= fq_vl1;
      end
      if (push) begin
        if ((fq_n == 2'd0) || (fq_n == 2'd1 && pop)) begin
          fq_rl0 <= p_rl; fq_vl0 <= p_vl;
        end else begin
          fq_rl1 <= p_rl; fq_vl1 <= p_vl;
        end
      end
      fq_n <= fq_n + (push ? 2'd1 : 2'd0) - (pop ? 2'd1 : 2'd0);
    end

    // ---- services and demand ----------------------------------------------
    if (reset) begin
      st      <= A_IDLE;
      fs      <= F_IDLE;
      fq_n    <= 2'd0;
      mem_req <= 1'b0;
      mp_own  <= 2'd0;
      tx_rd   <= 1'b0;
      err_addr <= 1'b0;
      win_en   <= 1'b0;
      vt_valid <= '0;
      rt_valid <= '0;
      rt_fly   <= '0;
      pq_v     <= 3'd0;
    end else begin
      case (st)
        A_IDLE: begin
          if (sv_ready) begin
            j_rep  <= 1'b1;
            j_keep <= 1'b0;
            case (sv_op)
              SV_ALLOCROW: begin
                // one whole row: report which lines held data, claim the rest
                sv_pmask <= sv_rowvalid;
                vt_valid <= vt_valid | rowmask(sv_rr);
                if (!sv_inw || wr_woff[4:0] != 5'd0) err_addr <= 1'b1;
                sv_done <= 1'b1;
              end
              SV_SKIPFILL: begin
                j_vl    <= sv_vl;
                j_line  <= {4'd0, sv_vline};
                j_mask  <= sv_mask;
                j_keep  <= 1'b1;
                if (!sv_inw) err_addr <= 1'b1;
                st <= A_VFETCH;
              end
              SV_FLUSH: begin
                fr <= 3'd0;
                st <= win_en ? A_FLUSH : A_FLUSH_W;
              end
              SV_WINDOW: begin
                j_nb <= sv_vline;
                st   <= A_WIN;
              end
              default: st <= A_INVAL;               // SV_INVAL
            endcase
          end else if (rd_valid && !rd_res) begin
            j_rep  <= 1'b0;
            j_keep <= 1'b0;
            j_mask <= 16'hffff;
            if (rd_sp == 2'd0) begin
              j_vl    <= rd_missA ? rd_vlA : rd_vlB;
              j_line  <= {4'd0, dm_vline};
              st      <= A_VFETCH;
            end else if (dm_rnew) begin
              // (a read-ahead already under way into that slot is waited out)
              rt_valid[rm_slot] <= 1'b0;
              rt_fly[rm_slot]   <= 1'b1;
              j_line  <= rd_miss_line;
              j_rslot <= rm_slot;
              st <= A_RFETCH;
            end
          end else if (wr_valid && !wr_res) begin
            j_rep  <= 1'b0;
            j_keep <= 1'b0;
            j_mask <= 16'hffff;
            if (wr_thru) begin
              st <= A_WT;
            end else begin
              j_vl    <= wr_missA ? wr_vlA : wr_vlB;
              j_line  <= {4'd0, dm_vline};
              st      <= A_VFETCH;
            end
          end
        end

        // fetch one window line (all pixels, or the masked ones for SKIPFILL)
        A_VFETCH: if (port_free) begin
          mp_own  <= 2'd1;
          tx_rd   <= 1'b1;
          tx_vram <= 1'b1;
          beat    <= 4'd0;
          mem_req <= 1'b1;
          mem_wr  <= 1'b0;
          mem_word_addr <= word_of_vram(j_line[13:0]);
          st <= A_VFETCH_TX;
        end
        A_VFETCH_TX: if (mem_done) begin
          if (!j_keep) vt_valid[j_vl] <= 1'b1;
          if (j_rep) sv_done <= 1'b1;
          st <= A_IDLE;
        end

        A_RFETCH: if (port_free) begin
          mp_own  <= 2'd1;
          tx_rd   <= 1'b1;
          tx_vram <= 1'b0;
          tx_rslot <= j_rslot;
          beat    <= 4'd0;
          mem_req <= 1'b1;
          mem_wr  <= 1'b0;
          mem_word_addr <= word_of_ram(j_line);
          st <= A_RFETCH_TX;
        end
        A_RFETCH_TX: if (mem_done) begin
          rt_fly[j_rslot]   <= 1'b0;
          rt_valid[j_rslot] <= 1'b1;
          st <= A_IDLE;
        end

        // write outside the window: one masked burst (8-byte aligned); the
        // data is shifted in four times while the engine holds it
        A_WT: begin
          if (mp_own == 2'd0 && port_free && !f_hold) begin
            mp_own <= 2'd1;
            tx_rd  <= 1'b0;
            wt_k   <= 2'd0;
          end else if (mp_own == 2'd1) begin
            mem_wdata <= {wr_data, mem_wdata[255:64]};
            wt_k <= wt_k + 2'd1;
            if (wt_k == 2'd3) begin
              mem_req <= 1'b1;
              mem_wr  <= 1'b1;
              mem_word_addr <= ma_word;
              for (int q = 0; q < 4; q++)
                mem_wbe[q * 8 +: 8] <= (wr_off[4:3] == q[1:0]) ? wr_be : 8'd0;
              if (wr_off[0]) err_addr <= 1'b1;      // (lanes and byte enables say which bytes)
              st <= A_WT_TX;
            end
          end
        end
        A_WT_TX: if (mem_done) st <= A_IDLE;

        // queue every window row for write-back, wait, close the window
        A_FLUSH: begin
          if (sq_push) begin
            if (fr == 3'd5) st <= A_FLUSH_W;
            fr <= fr + 3'd1;
          end
        end
        A_FLUSH_W: if (fl_idle) begin
          win_en   <= 1'b0;
          vt_valid <= '0;
              sv_done  <= 1'b1;
          st <= A_IDLE;
        end

        // move the window: one row down keeps the overlap, anything else starts afresh
        A_WIN: begin
`ifdef KI2_DBG
          if ($time % 1 == 0) ;
          $display("WIN en=%0d nb=%0d wb=%0d rs0=%0d fq_n=%0d rl0=%0d rl1=%0d fs=%0d f_rl=%0d", win_en, j_nb, wb_line, rs0, fq_n, fq_rl0, fq_rl1, fs, f_rl);
`endif
          if (win_en && j_nb == wb_line) begin
            sv_done <= 1'b1;
            st <= A_IDLE;
          end else if (win_en && j_nb == wb_line + 14'd20) begin
            // the row dropping out must be written back first
            if (!((fq_n != 2'd0 && fq_rl0 == row_line(rs0)) ||
                  (fq_n == 2'd2 && fq_rl1 == row_line(rs0)) ||
                  (fs != F_IDLE && f_rl >= row_line(rs0) && f_rl < row_line(rs0) + 7'd20))) begin
              vt_valid <= vt_valid & ~rowmask(rs0);
              rs0      <= inc6(rs0);
              wb_line  <= j_nb;
              sv_done  <= 1'b1;
              st <= A_IDLE;
            end
          end else begin
            win_en   <= 1'b1;
            wb_line  <= j_nb;
            rs0      <= 3'd0;
            vt_valid <= '0;
                  sv_done  <= 1'b1;
            st <= A_IDLE;
          end
        end

        A_INVAL: begin
          // wait out a read-ahead still landing, then forget everything
          if (mp_own == 2'd0 && !mem_req) begin
            win_en   <= 1'b0;
            vt_valid <= '0;
                  rt_valid <= '0;
            rt_fly   <= '0;
            pq_v     <= 3'd0;
            sv_done  <= 1'b1;
            st <= A_IDLE;
          end
        end

        default: st <= A_IDLE;
      endcase
    end
  end
endmodule

// Small memory with one write port and one asynchronous read port (Cyclone V
// MLAB). Several lookups of the same table use several copies.
module ki2_mlab #(
  parameter int W  = 16,
  parameter int AW = 5
) (
  input  wire          clk,
  input  wire          we,
  input  wire [AW-1:0] wa,
  input  wire  [W-1:0] wd,
  input  wire [AW-1:0] ra,
  output wire  [W-1:0] q
);
  (* ramstyle = "MLAB, no_rw_check" *) logic [W-1:0] mem [0:(1 << AW) - 1];
  always_ff @(posedge clk) if (we) mem[wa] <= wd;
  assign q = mem[ra];
endmodule

`default_nettype wire
