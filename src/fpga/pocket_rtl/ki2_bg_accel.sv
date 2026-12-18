// SPDX-License-Identifier: GPL-3.0-only
`default_nettype none

// ki2_bg_accel: hardware replacement for Killer Instinct 2 v1.4's background
// renderer (0x8802D4C0 and helpers). Specification: analysis/ki2-model/model.py
// (verified byte-exact against the game's code). This engine performs the
// model's memory operations in the model's order through ki2_access, so the
// memory it leaves behind is the same byte for byte.
//
// MMIO (word index): 0 k0 (destination), 1 k1 (scroll), 9 write = start,
// 9 read = busy, 10 read = error flags.
module ki2_bg_accel (
  input  wire          clk,
  input  wire          reset,

  input  wire          mmio_wr,
  input  wire   [3:0]  mmio_addr,
  input  wire  [31:0]  mmio_wdata,
  output logic [31:0]  mmio_rdata,

  output logic         busy = 1'b0,
  output logic  [7:0]  err  = 8'd0,

  output wire          mem_req,
  output wire          mem_wr,
  output wire  [24:0]  mem_word_addr,
  output wire   [4:0]  mem_burst,
  output wire [255:0]  mem_wdata,
  output wire  [31:0]  mem_wbe,
  input  wire          mem_ready,
  input  wire  [31:0]  mem_rdata,
  input  wire          mem_rvalid,
  input  wire          mem_done,

`ifdef KI2_STATS
  output logic [31:0]  stat_cycles = 32'd0,
`endif
  // overlap fence (the bridge holds CPU accesses while busy):
  //   VRAM bytes [fence_lo, fence_hi) of the frame; fence_col: the colour table
  output logic [14:0]  fence_lo  = 15'd0,     // VRAM line numbers (32 bytes)
  output logic [14:0]  fence_hi  = 15'd0,
  output logic         fence_col = 1'b1,
  output wire   [6:0]  dbg_es,
  output wire   [6:0]  dbg_ret
`ifdef KI2_STATS
  , output wire  [2:0]  dbg_w
  , output wire  [3:0]  dbg_ast
  , output wire  [5:0]  dbg_cp   // copy loop: {wr done, rd stall, wr stall, waiting for data}, RAM miss {fly, new}
`endif
);
  // ---------------------------------------------------------------------------
  // constants (virtual addresses as the game uses them)
  // ---------------------------------------------------------------------------
  // Addresses: VRAM as 19-bit offsets (v_t), main RAM as the low 24 bits of the
  // game's 0x88xx_xxxx pointers (r_t). The access unit takes a_t = {ram, 24 bits}.
  // Values the game reads back keep their own top byte (cmd_pre, disp_pre,
  // rle_pre, r_k0).
  typedef logic [24:0] a_t;
  typedef logic [23:0] r_t;
  typedef logic [18:0] v_t;
  function automatic a_t R(input r_t x);
    R = {1'b1, x};
  endfunction
  localparam logic [31:0] G_LIST32   = 32'h887F_F5F8;
  localparam logic [31:0] GBASE      = 32'h8880_0000;
  localparam logic [31:0] G_MODE     = GBASE - 32'h0A40;
  localparam logic [31:0] G_FRAME    = GBASE - 32'h0A3C;
  localparam logic [31:0] G_FLAGA    = GBASE - 32'h0A30;
  localparam logic [31:0] G_FLAGB    = GBASE - 32'h0A2F;
  localparam logic [31:0] G_LIST     = GBASE - 32'h0A08;
  localparam logic [31:0] G_SKIP     = GBASE - 32'h09E4;
  localparam logic [31:0] G_RLE      = GBASE - 32'h09E0;
  localparam logic [31:0] G_OCNT     = GBASE - 32'h09DC;
  localparam logic [31:0] G_OANIM    = GBASE - 32'h09DB;
  localparam logic [31:0] VOFF       = 32'h887F_56F4;
  localparam logic [31:0] FB_GLOBAL  = 32'h8803_7D18;
  localparam logic [31:0] THRESH     = 32'h8803_D170;
  localparam logic [31:0] LAYER_TAB  = 32'h8861_8400;
  localparam logic [31:0] SPEC_BASE  = 32'h8861_8420;
  localparam logic [31:0] CMD_TAB    = 32'h8861_8000;
  localparam logic [31:0] DISP_TAB   = 32'h8861_8200;
  localparam logic [31:0] GLINE0     = 32'h887F_F5C0;   // = G_MODE, 32-byte aligned

  // streams
  localparam logic [2:0] ST_L0 = 3'd0, ST_L1 = 3'd1, ST_SP = 3'd2, ST_CMD = 3'd3,
                         ST_DISP = 3'd4, ST_RLE = 3'd5, ST_MISC = 3'd6;
  // service ops
  localparam logic [2:0] SV_SKIPFILL = 3'd1, SV_FLUSH = 3'd3,
                         SV_INVAL = 3'd4, SV_ALLOCROW = 3'd5, SV_WINDOW = 3'd6;

  // ---------------------------------------------------------------------------
  // access unit
  // ---------------------------------------------------------------------------
  logic         rd_valid;
  a_t           rd_va;
  logic   [2:0] rd_stream;
  logic   [3:0] rd_mask;
  wire          hint_valid;
  wire    [2:0] hint_stream;
  a_t           hint_va;
  wire          rd_ready;
  wire          rd_dv;
  wire   [63:0] rd_data;
  logic         wr_valid;
  a_t           wr_va;
  logic  [63:0] wr_data;
  logic   [7:0] wr_be;
  wire          wr_ready;
  logic         sv_valid;
  logic   [2:0] sv_op;
  logic  [15:0] sv_mask;
  wire          sv_ready;
  wire          sv_done;
  wire   [19:0] sv_pmask;
  wire          err_addr;
  wire          fl_valid;
  wire          fl_ready, fl_idle, all_idle;

`ifdef KI2_STATS
  wire [1:0] dbg_miss;
  wire [2:0] dbg_wst;
  wire [3:0] dbg_st;
`endif
  wire         acc_win_on;
  wire  [13:0] acc_win_line;
  ki2_access u_acc (
    .clk(clk), .reset(reset),
    .rd_valid(rd_valid), .rd_va(rd_va), .rd_stream(rd_stream), .rd_mask(rd_mask),
    .hint_valid(hint_valid), .hint_stream(hint_stream), .hint_va(hint_va),
    .rd_ready(rd_ready), .rd_dv(rd_dv), .rd_data(rd_data),
    .wr_valid(wr_valid), .wr_va(wr_va), .wr_data(wr_data), .wr_be(wr_be),
    .wr_ready(wr_ready),
    .sv_valid(sv_valid), .sv_op(sv_op), .sv_mask(sv_mask),
    .sv_ready(sv_ready),
    .sv_done(sv_done), .sv_pmask(sv_pmask),
    .fl_valid(fl_valid), .fl_ready(fl_ready), .fl_idle(fl_idle),
    .all_idle(all_idle),
    .mem_req(mem_req), .mem_wr(mem_wr), .mem_word_addr(mem_word_addr),
    .mem_burst(mem_burst), .mem_wdata(mem_wdata), .mem_wbe(mem_wbe),
    .mem_ready(mem_ready), .mem_rdata(mem_rdata), .mem_rvalid(mem_rvalid),
    .mem_done(mem_done),
    .win_on(acc_win_on), .win_line(acc_win_line),
    .err_addr(err_addr)
  
`ifdef KI2_STATS
    , .dbg_miss(dbg_miss), .dbg_wst(dbg_wst), .dbg_st(dbg_st)
`endif
  );

  // ---------------------------------------------------------------------------
  // MMIO
  // ---------------------------------------------------------------------------
  logic [31:0] r_k0 = 32'd0;
  logic        go   = 1'b0;
  always_comb begin
    case (mmio_addr)
      4'h9: mmio_rdata = {31'd0, busy};
      4'hA: mmio_rdata = {24'd0, err};
      default: mmio_rdata = 32'd0;
    endcase
  end

  // ---------------------------------------------------------------------------
  // helpers
  // ---------------------------------------------------------------------------
  function automatic logic [15:0] avg2(input logic [15:0] a, input logic [15:0] b);
    avg2 = ({1'b0, a[15:1]} & 16'h3DEF) + ({1'b0, b[15:1]} & 16'h3DEF);
  endfunction
  function automatic logic [63:0] avg_q(input logic [63:0] a, input logic [63:0] b);
    logic [63:0] r;
    begin
      r = ((a + 64'h0421_0421_0421_0421) & 64'h7BDE_7BDE_7BDE_7BDE) +
          (b & 64'h7BDE_7BDE_7BDE_7BDE);
      avg_q = {1'b0, r[63:1]};
    end
  endfunction
  function automatic logic [7:0] shift_of(input logic [3:0] d, input logic [2:0] sub);
    logic signed [9:0] t;
    logic signed [9:0] t2;
    begin
      t = $signed({6'd0, d}) * $signed({7'd0, sub}) - 10'sd2;
      if (t < 0) t = 0;
      t2 = t >>> 2;
      shift_of = t2[7:0];
    end
  endfunction

  // ---------------------------------------------------------------------------
  // engine state
  // ---------------------------------------------------------------------------
  typedef enum logic [6:0] {
    E_IDLE, E_GREAD, E_GREAD_W, E_PRE, E_THR, E_THR_CHK, E_PTRS, E_PTRS_W,
    E_OSET, E_OSET_R1, E_OSET_R2, E_OSET_PAL, E_OSET_PALW, E_OSET_PALN,
    E_FLAGB, E_SV0, E_SV1, E_SHIFT,
    E_SHIFT2, E_SHIFT3, E_ROW, E_ROW2, E_OCHK0, E_OCHK1, E_OCHK2, E_OROW, E_OROW_Z, E_OROW_DRAW, E_OROW_DRAW2, E_OROW_END,
    E_DEC0, E_DECH0, E_DECH1, E_DEC1, E_DEC1A, E_DEC1B,
    E_CMD, E_CMD_OP, E_CMD_AMT, E_CMD_COPY, E_CMD_NEXT,
    E_SP0, E_SP_DIV1, E_SP_DIV2, E_SP1, E_SP_FILL, E_SP_POST, E_SP_EXT1, E_SP_DEF,
    E_SP_SEAM1, E_SP_SEAM2, E_SP_DONE,
    E_SEAMS, E_SEAM0, E_SEAM1, E_SEAM2, E_SEAM3, E_SEAM4, E_SEAM5,
    E_COMP, E_COMP_H1, E_COMP_D, E_COMP_N, E_COMP_GO, E_COMP_ADV,
    E_REND, E_REND_CLR1, E_REND_FL, E_RSW0, E_RSW1, E_REND_NEXT,
    E_ENDWAIT, E_ENDCLR_FILL, E_FLUSH, E_GWRITE, E_GWRITE_N, E_DONE,
    // subroutines
    E_SUB_RD, E_SUB_RDW, E_SUB_WR, E_SUB_SV, E_SUB_COPY, E_SUB_ALLOCROW, E_SUB_DIV
  } estate_t;
  estate_t es = E_IDLE;
  estate_t ret = E_IDLE;
  estate_t ret2 = E_IDLE;
  assign dbg_es = es;
  assign fl_valid = (es == E_REND_FL);
  assign dbg_ret = ret;
`ifdef KI2_STATS
  assign dbg_cp = {wr_valid && wr_ready && es == E_SUB_COPY, c_rd_want && !rd_ready,
                   c_wr_want && !wr_ready, es == E_SUB_COPY && c_wl != 9'd0 && !c_wr_have,
                   dbg_miss & {2{es == E_SUB_COPY}}};
  assign dbg_w = dbg_wst & {3{es == E_SUB_COPY}};
  assign dbg_ast = dbg_st;
`endif

  // globals / frame state
  logic [31:0] frame;
  logic  [7:0] mode, flagA, flagB, skipf, ocnt, oanim, voff;
  logic  [7:0] cmd_pre, disp_pre, rle_pre;
  logic        ow_skip, ow_rle, ow_cnt, ow_anim;
  // k1 (scroll), decoded as the CPU writes it
  logic  [2:0] k1c = 3'd0;          // scroll & 7 (after the clamp)
  logic signed [23:0] step = 24'sd0; // clamped scroll >> 3
  logic  [3:0] thr_i;
  // (the layer records rec0/rec1 and their sources src0/src1 are in the register file)
  logic        sv14_nz;
  logic        rsw_restore, rsw_nz;  // row-end swap of the command/displacement pointers
  v_t          k0;
  wire   [18:0]   dest = r_k0[18:0];
  // overlap fence. Rows below the window are final; the frame's last rows
  // (from 230 down) wait for the end, which may clear two of them; the fence
  // ends 249 rows down (shake moves the destination up to 7 rows).
  logic           g_known = 1'b0;
  wire   [14:0]   f_start = {1'b0, dest[18:5]};
  wire   [14:0]   f_cap   = f_start + 15'd4600;           // 230 rows
  wire   [14:0]   f_win   = {1'b0, acc_win_line};
  wire   [14:0]   f_lo0   = acc_win_on ? f_win : f_start;   // (window opens a row above)
  // registered (one cycle late is the safe side: the edge only moves down
  // when the window closes, over rows already final); the colour table is
  // fenced from the GO write itself
  always_ff @(posedge clk) begin
    fence_lo  <= (f_lo0 > f_cap) ? f_cap : f_lo0;
    fence_hi  <= f_start + 15'd4980;                      // 249 rows
    fence_col <= (mmio_wr && mmio_addr == 4'h9) || !g_known ||
                 (mode != 8'd0) || (flagB != 8'd0);
  end
  logic  [7:0] nrows;               // rows decoded (the frame has 240)
  // while a row composes (VRAM only), let layer 0/1 read ahead into the next
  // row's records
  assign hint_valid  = (es == E_COMP) || (es == E_COMP_H1);
  assign hint_stream = (es == E_COMP) ? ST_L0 : ST_L1;
  assign hint_va     = R(rf_q);      // RF_REC0 / RF_REC1
  logic [15:0] rb;     // G(-A38)
  logic [15:0] ra;     // G(-A34)
  // the 16-entry shift table is shift_of(depth, k1c), worked out where used
  wire  [15:0] pal_q;               // the 16 overlay colours (MLAB)
  logic  [4:0] pj;
  logic  [3:0] lst_n;
  logic  [7:0] lst_w;
  logic  [8:0] x;      // pixels decoded this row
  logic  [9:0] hw;     // highest staging pixel written + 1 (incl. over-copy)
  logic [19:0] stg_alloc;
  logic [15:0] hdr0, hdr1;
  logic        hdr_ok;

  // generic read result
  logic [31:0] rdq;
  // subroutine parameters
  a_t          s_ra;                // read address (the copy loop's source)
  a_t          s_va;                // write / service address (the copy loop's destination)
  logic  [2:0] s_stream;
  logic  [3:0] s_mask;
  logic [15:0] s_w16;               // a write's pixel, in every lane (also the copy's fill pixel)
  logic        s_wg;                // the write is a globals qword (gq_data)
  logic  [7:0] s_be;
  logic  [2:0] s_op;
  logic [15:0] s_svmask;
  // allocate-row subroutine
  logic [19:0] ar_present;
  // copy subroutine (addresses: s_ra, s_va, advanced as groups go)
  logic  [1:0] c_mode;          // 0 copy, 1 blend, 2 fill
  logic        c_odd;           // copy from an odd byte address (read one group more)
  logic  [8:0] c_rl, c_wl;          // groups still to read / write
  logic        c_xr;                // the extra group (c_two) still to read
  wire  [63:0] f_h, f_n;            // copy FIFO head and next (two MLAB copies)
  logic  [1:0] f_head, f_tail;
  logic  [2:0] f_cnt;
  logic        c_inflight;
  // command decode
  logic  [7:0] op;
  logic        amt_hi, amt_neg;     // skip: which source, which way
  logic [10:0] amt11;
  wire   [7:0] rdq_b0 = s_ra[0] ? rdq[15:8] : rdq[7:0];
  logic  [5:0] oset_off;            // 1 + anim >> shift
  logic signed [17:0] v5;           // vertical offset * 5
  logic signed [8:0] cnt;
  logic  [8:0] n;
  // overlay row
  logic signed [8:0] oc;
  // special
  logic signed [10:0] drift;        // |drift| < 320
  logic        drift_ok;
  v_t          sp_p;
  logic [15:0] av_a;                // a seam average's first pixel
  logic  [8:0] sk_a, sk_b;
  logic  [4:0] sk_l;
  // seams
  logic  [3:0] sm_i;
  // compose
  // (the compose destination, one row up of its source, is RF_CPD)
  logic signed [10:0] cp_left;
  logic  [3:0] cp_depth;
  wire   [7:0] cp_sh = shift_of(cp_depth, k1c);   // bytes; bit 0 = blend
  // divider
  logic [31:0] dv_num;              // dividend in, quotient out
  logic [17:0] dv_den, dv_r;        // divisors: |row + 110| or 320
  logic  [5:0] dv_i;
  logic        dv_neg_q, dv_neg_r;
  // globals write-back
  logic  [4:0] gw_i;
  // globals read
  logic  [3:0] gr_i;

  function automatic a_t gr_addr(input logic [3:0] idx);   // all in RAM
    case (idx)
      4'd0:  gr_addr = R(G_FRAME[23:0]);
      4'd1:  gr_addr = R(G_MODE[23:0]);
      4'd2:  gr_addr = R(G_FLAGA[23:0]);
      4'd3:  gr_addr = R(G_FLAGB[23:0]);
      4'd4:  gr_addr = R(G_SKIP[23:0]);
      4'd5:  gr_addr = R(G_RLE[23:0]);
      4'd6:  gr_addr = R(G_OCNT[23:0]);
      4'd7:  gr_addr = R(G_OANIM[23:0]);
      4'd8:  gr_addr = R(VOFF[23:0]);
      4'd9:  gr_addr = R(FB_GLOBAL[23:0]);
      default: gr_addr = R(SPEC_BASE[23:0]);
    endcase
  endfunction

  // byte / halfword / word extraction from a read at s_va
  wire [15:0] rd_h  = rdq[15:0];
  wire [7:0]  rd_b  = s_ra[0] ? rdq[15:8] : rdq[7:0];
  wire [31:0] rd_w  = rdq[31:0];

  // copy pipeline (combinational side)
  wire        c_two   = (c_mode == 2'd1) || c_odd;     // output needs the next group too
  wire        c_rd_want = (es == E_SUB_COPY) && (c_mode != 2'd2) && ((c_rl != 9'd0) || c_xr) &&
                          ((f_cnt + {2'd0, c_inflight}) < 3'd3);
  wire        f_we = (es == E_SUB_COPY) && rd_dv;
  ki2_mlab #(.W(64), .AW(2)) u_fifo_h (.clk(clk), .we(f_we), .wa(f_tail), .wd(rd_data),
                                       .ra(f_head), .q(f_h));
  ki2_mlab #(.W(64), .AW(2)) u_fifo_n (.clk(clk), .we(f_we), .wa(f_tail), .wd(rd_data),
                                       .ra(f_head + 2'd1), .q(f_n));
  ki2_mlab #(.W(16), .AW(4)) u_pal (.clk(clk), .we(es == E_OSET_PALW), .wa(pj[3:0]), .wd(rd_h),
                                    .ra(rd_b[7:4]), .q(pal_q));
  wire        c_wr_have = (c_mode == 2'd2) ? 1'b1 :
                          c_two ? (f_cnt >= 3'd2) : (f_cnt >= 3'd1);
  wire        c_wr_want = (es == E_SUB_COPY) && (c_wl != 9'd0) && c_wr_have;
  wire [63:0] c_wr_data = (c_mode == 2'd1) ? avg_q(f_h, {f_n[15:0], f_h[63:16]}) :
                          c_odd ? {f_n[7:0], f_h[63:8]} : f_h;

  always_comb begin
    // the copy loop drives the channels directly; other states use the regs
    rd_va     = s_ra;
    rd_stream = s_stream;
    wr_va     = s_va;               // (also the service ops' address)
    wr_be     = s_be;
    if (es == E_SUB_COPY) begin
      rd_valid  = c_rd_want;
      rd_mask   = (c_rl == 9'd0) ? 4'b0001 : 4'hf;   // the extra group: its first pixel
      wr_valid  = c_wr_want;
    end else begin
      rd_valid  = (es == E_SUB_RD);
      rd_mask   = s_mask;
      wr_valid  = (es == E_SUB_WR);
    end
    // (a fill writes s_w16 like a single write; s_wg is clear in the copy loop)
    if (es == E_SUB_COPY && c_mode != 2'd2) wr_data = c_wr_data;
    else                                    wr_data = s_wg ? {2{gw32}} : {4{s_w16}};
    sv_valid = (es == E_SUB_SV);
    sv_op    = s_op;
    sv_mask  = s_svmask;
  end

  // globals written back at frame end: 21 words from 0x887FF5C0 (gw_off),
  // values from registers or the register file (rf_q, read in E_SUB_WR)
  logic [31:0] gw32;
  logic  [3:0] gw_be;
  always_comb begin
    gw32  = 32'd0;
    gw_be = 4'hF;
    case (gw_i)
      5'd0:  gw32 = frame;                                       // -A3C
      5'd1:  gw32 = {16'd0, rb};                                 // -A38
      5'd2:  gw32 = {16'd0, ra};                                 // -A34
      5'd3, 5'd4, 5'd5, 5'd6:                                    // -A28..-A19
        for (int t = 0; t < 4; t++) gw32[t * 8 +: 8] = shift_of({gw_i[1:0] + 2'd1, t[1:0]}, k1c);
      5'd7:  gw32 = sv14_nz ? {cmd_pre, rf_q} : 32'd0;           // -A14
      5'd8:  gw32 = {disp_pre, rf_q};                            // -A10
      5'd17: gw32 = G_LIST32 + {26'd0, lst_n, 2'd0};             // -9E8
      5'd18: begin gw32 = {24'd0, skipf};  gw_be = {3'b000, ow_skip}; end          // -9E4
      5'd19: begin gw32 = {rle_pre, rf_q}; gw_be = {4{ow_rle}}; end                // -9E0
      5'd20: begin gw32 = {16'd0, oanim, ocnt}; gw_be = {2'b00, ow_anim, ow_cnt}; end  // -9DC
      default: begin                                             // list -A08..-9EC
        gw32  = {r_k0[31:19], rf_q[18:0]};
        gw_be = {4{lst_w[gw_i[2:0] - 3'd1]}};
      end
    endcase
  end

  // overlay-row and special-source conditions
  wire        late_b   = (flagB != 0) && ($signed(rb) >= 16'sd122);
  wire        ovl_row  = late_b || (mode != 0);
  wire        sp_below = late_b || (mode != 0);
  wire        no_drift = (flagB != 0) && ($signed(rb) >= 16'sd102);

  // ---------------------------------------------------------------------------
  // main sequencer
  // ---------------------------------------------------------------------------
  logic  [8:0] xold;
  logic        ovl_skip_next;

  // ---------------------------------------------------------------------------
  // shared address adder: each state picks its two inputs
  // ---------------------------------------------------------------------------
  function automatic a_t V(input v_t x);
    V = {6'd0, x};
  endfunction
  function automatic a_t SX(input logic [15:0] x);      // signed offset
    SX = {{9{x[15]}}, x};
  endfunction
  // ---------------------------------------------------------------------------
  // register file (MLAB): the address registers that are read through the
  // shared adder, one write and one read per cycle
  // ---------------------------------------------------------------------------
  localparam logic [4:0] RF_SPECIAL = 5'd0,  RF_SPBASE = 5'd1, RF_PALP  = 5'd2,
                         RF_CMDP    = 5'd3,  RF_DISPP  = 5'd4, RF_SV14  = 5'd5,
                         RF_SV10    = 5'd6,  RF_RLEP   = 5'd7, RF_FBG   = 5'd8,
                         RF_SPSRC   = 5'd9,  RF_SMT    = 5'd10, RF_OROW = 5'd11,
                         RF_STG     = 5'd12, RF_LST    = 5'd16,   // 16..23: seam list
                         RF_SRC0    = 5'd24, RF_SRC1   = 5'd25, RF_REC0 = 5'd26, RF_REC1 = 5'd27,
                         RF_CPD     = 5'd28;
  (* ramstyle = "MLAB, no_rw_check" *) logic [23:0] rf [0:31];
  logic  [4:0] rf_ra, rf_wa;
  logic        rf_we;
  logic [23:0] rf_wd;
  wire  [23:0] rf_q = rf[rf_ra];
  always_ff @(posedge clk) if (rf_we) rf[rf_wa] <= rf_wd;

  a_t ag_a, ag_b;
  wire [24:0] ag = ag_a + ag_b;
  wire [9:0] n2 = {n, 1'b0};
  // a copy's source offset from the record base: the op's 2..128 / -124..2 bytes, plus 2 * x
  wire [10:0] cmd_off = {4'd0, op[5:0], 1'b0} + (op[7] ? 11'h782 : 11'd2) + {1'b0, x, 1'b0};
  // the staging high-water mark after a copy or special run (one comparator for all three)
  wire [9:0] hw_new = ((es == E_SP1) ? {1'b0, xold} : {1'b0, x}) +
                      (((es == E_SP1) && skipf != 8'd0) ? {1'b0, n} : {(n >> 2) + 9'd1, 2'd0});
  wire [9:0] hw_max = (hw > hw_new) ? hw : hw_new;
  wire   [24:0] amt25 = {13'd0, amt11, 1'b0};
  wire   [18:0] k0_next = k0 + {9'd0, n2};          // also the special run's end
  // globals write-back items (32-bit words from 0x887FF5C0)
  logic  [6:0] gw_off;
  logic  [4:0] gw_rf;               // register file entry holding the value
  always_comb begin
    gw_rf = RF_SV14;
    case (gw_i)
      5'd0:  gw_off = 7'h04;  5'd1:  gw_off = 7'h08;  5'd2:  gw_off = 7'h0C;
      5'd3:  gw_off = 7'h18;  5'd4:  gw_off = 7'h1C;  5'd5:  gw_off = 7'h20;
      5'd6:  gw_off = 7'h24;  5'd7:  gw_off = 7'h2C;
      5'd8:  begin gw_off = 7'h30; gw_rf = RF_SV10; end
      5'd17: gw_off = 7'h58;  5'd18: gw_off = 7'h5C;
      5'd19: begin gw_off = 7'h60; gw_rf = RF_RLEP; end
      5'd20: gw_off = 7'h64;
      default: begin gw_off = 7'h38 + {gw_i[2:0] - 3'd1, 2'b00}; gw_rf = RF_LST + {2'd0, gw_i[2:0] - 3'd1}; end  // 9..16
    endcase
  end

  always_comb begin
    rf_ra = RF_CMDP;
    case (es)
      E_PRE: rf_ra = RF_SPBASE;
      E_OCHK0, E_DEC0, E_DEC1A, E_COMP: rf_ra = RF_REC0;
      E_OCHK1, E_DECH0, E_DEC1, E_DEC1B, E_COMP_H1: rf_ra = RF_REC1;
      E_CMD_COPY: rf_ra = op[7] ? RF_SRC1 : RF_SRC0;
      E_CMD_AMT:  rf_ra = amt_hi ? RF_SRC1 : RF_SRC0;
      E_OSET_R1: rf_ra = RF_PALP;
      E_OSET_PAL: rf_ra = RF_PALP;
      E_FLAGB: rf_ra = RF_SPECIAL;
      E_SV0: rf_ra = RF_CMDP;
      E_SV1: rf_ra = RF_DISPP;
      E_OROW, E_OROW_Z: rf_ra = RF_OROW;
      E_OROW_DRAW: rf_ra = RF_RLEP;
      E_OROW_DRAW2: rf_ra = RF_OROW;
      E_CMD, E_CMD_NEXT: rf_ra = RF_CMDP;
      E_CMD_OP: rf_ra = RF_CMDP;
      E_SP0: rf_ra = RF_SPECIAL;
      E_SP1: rf_ra = RF_SPSRC;
      E_SP_FILL: rf_ra = RF_STG;
      E_SEAM0: rf_ra = RF_LST + {2'd0, sm_i[2:0]};
      E_SEAM1, E_SEAM3: rf_ra = RF_SMT;
      E_SEAM2, E_SEAM4: rf_ra = RF_SMT;
      E_COMP_D: rf_ra = RF_DISPP;
      E_COMP_N: rf_ra = RF_DISPP;
      E_COMP_GO, E_COMP_ADV: rf_ra = RF_CPD;
      E_REND_FL: rf_ra = RF_SPECIAL;
      E_RSW0: rf_ra = sv14_nz ? RF_SV14 : RF_CMDP;
      E_RSW1: rf_ra = rsw_restore ? RF_SV10 : RF_DISPP;
      E_ENDCLR_FILL: rf_ra = RF_FBG;
      E_SUB_WR: rf_ra = gw_rf;
      default: ;
    endcase
  end

  always_comb begin
    ag_a = 25'd0;
    ag_b = 25'd0;
    case (es)
      E_PRE:        begin ag_a = R(rf_q);  ag_b = 25'd8; end
      E_THR:        begin ag_a = R(THRESH[23:0]);     ag_b = {21'd0, thr_i}; end
      E_PTRS: begin
        case (gr_i)
          4'd0:    begin ag_a = R(LAYER_TAB[23:0]); ag_b = {19'd0, thr_i, 2'b00} - 25'd4; end
          4'd1:    begin ag_a = R(LAYER_TAB[23:0]); ag_b = {19'd0, thr_i, 2'b00}; end
          4'd2:    begin ag_a = R(CMD_TAB[23:0]);   ag_b = {1'b0, step[21:0], 2'b00}; end
          default: begin ag_a = R(DISP_TAB[23:0]);  ag_b = {1'b0, step[21:0], 2'b00}; end
        endcase
      end
      E_OSET:       begin ag_a = R(SPEC_BASE[23:0] + ((flagB != 0) ? 24'd4 : 24'd0));
                          ag_b = {15'd0, oset_off, 2'b00}; end
      E_OSET_R1:    begin ag_a = R(rf_q); end
      E_OSET_PAL:   begin ag_a = R(rf_q);  ag_b = {19'd0, pj, 1'b0}; end
      E_FLAGB:      begin ag_a = R(rf_q);  ag_b = {v5, 7'd0}; end
      E_SV0:        begin ag_a = R(rf_q); end
      E_SV1:        begin ag_a = R(rf_q); end
      E_SHIFT:      begin ag_a = V(dest);             ag_b = -25'h280; end
      E_SHIFT2:     begin ag_a = V(dest); end
      E_SHIFT3:     begin ag_a = V(dest);             ag_b = 25'h280; end
      E_ROW:        begin ag_a = V(k0);               ag_b = -25'h500; end
      E_OCHK2:      begin ag_a = V(k0);               ag_b = (hdr0 == 16'd2 && rd_h == 16'd2) ? 25'd0 : 25'h500; end
      E_OCHK0, E_DEC0:   begin ag_a = R(rf_q); end   // rec0
      E_OCHK1, E_DECH0:  begin ag_a = R(rf_q); end   // rec1
      E_OROW, E_OROW_Z: begin ag_a = V(rf_q[18:0]); end
      E_OROW_DRAW:  begin ag_a = R(rf_q);  ag_b = 25'd1; end
      E_OROW_DRAW2: begin ag_a = V(rf_q[18:0]); ag_b = {15'd0, x, 1'b0}; end
      E_DEC1, E_SP_POST: begin ag_a = V(k0); end
      E_DEC1A:      begin ag_a = R(rf_q);  ag_b = SX(hdr0); end   // rec0
      E_DEC1B:      begin ag_a = R(rf_q);  ag_b = SX(hdr1); end   // rec1
      E_CMD, E_CMD_NEXT: begin ag_a = R(rf_q); end
      E_CMD_OP:     begin ag_a = R(rf_q);  ag_b = rdq_b0[6] ? 25'd2 : 25'd1; end
      E_CMD_AMT:    begin ag_a = R(rf_q);  ag_b = amt_neg ? -amt25 : amt25; end   // src
      // src0/src1 hold the record address; the game's pointer is 2 bytes on
      E_CMD_COPY:   begin ag_a = R(rf_q);   // src0 / src1
                          ag_b = {{14{cmd_off[10]}}, cmd_off}; end
      E_SP0:        begin ag_a = R(rf_q);  ag_b = {15'd0, x, 1'b0}; end
      // (during a special run k0 is the run's start)
      E_SP1:        begin ag_a = sp_below ? V(k0) : R(rf_q);
                          ag_b = sp_below ? 25'h500 : {{13{drift[10]}}, drift, 1'b0}; end
      E_SP_FILL:    begin ag_a = V(rf_q[18:0]); ag_b = {15'd0, sk_l, 4'd0, 1'b0}; end
      E_SP_EXT1:    begin ag_a = V(k0);               ag_b = -25'd2; end
      E_SP_DEF:     begin ag_a = V(sp_p);             ag_b = -25'd2; end
      E_SP_SEAM1:   begin ag_a = V(sp_p);             ag_b = 25'd2; end
      E_SP_SEAM2:   begin ag_a = V(sp_p); end
      E_SEAM0:      begin ag_a = V(rf_q[18:0]); ag_b = -25'd2; end
      E_SEAM1, E_SEAM3: begin ag_a = V(rf_q[18:0]); end
      E_SEAM2, E_SEAM4: begin ag_a = V(rf_q[18:0]); ag_b = -25'd2; end
      E_COMP:       begin ag_a = V(k0);               ag_b = -25'h500; end
      // displacement pointer: read at rf_q (ag_a), written back + 1
      E_COMP_D, E_COMP_N: begin ag_a = R(rf_q); ag_b = 25'd1; end
      E_COMP_GO:    begin ag_a = V(rf_q[18:0]); ag_b = {15'd0, 5'b10100, cp_sh[4:1], 1'b0}; end   // cpd + 0x280
      E_COMP_ADV:   begin ag_a = V(rf_q[18:0]); ag_b = {15'd0, n2}; end
      E_REND:       begin ag_a = V(k0);               ag_b = -25'h288; end
      E_REND_CLR1:  begin ag_a = V(k0);               ag_b = -25'h290; end
      E_REND_FL:    begin ag_a = R(rf_q);  ag_b = (flagA != 0) ? 25'h140 : 25'h280; end
      E_RSW0:       begin ag_a = R(rf_q); end
      E_RSW1:       begin ag_a = R(rf_q); end
      E_ENDCLR_FILL: begin ag_a = V(rf_q[18:0]); ag_b = 25'h25300; end
      E_GWRITE:     begin ag_a = R(GLINE0[23:0]);     ag_b = {18'd0, gw_off}; end
      default: ;
    endcase
  end

  // register file writes (the sequencer below does the rest of each state)
  always_comb begin
    rf_we = 1'b0;
    rf_wa = RF_CMDP;
    rf_wd = ag[23:0];
    case (es)
      E_GREAD_W: begin
        rf_wd = rd_w[23:0];
        if (gr_i == 4'd5)       begin rf_we = 1'b1; rf_wa = RF_RLEP;   end
        else if (gr_i == 4'd9)  begin rf_we = 1'b1; rf_wa = RF_FBG;    end
        else if (gr_i >= 4'd10) begin rf_we = 1'b1; rf_wa = RF_SPBASE; end
      end
      E_PRE:       begin rf_we = 1'b1; rf_wa = RF_SPECIAL; end
      E_PTRS_W: begin
        rf_wd = rd_w[23:0];
        if (gr_i == 4'd0)      begin rf_we = 1'b1; rf_wa = RF_REC0;  end
        else if (gr_i == 4'd1) begin rf_we = 1'b1; rf_wa = RF_REC1;  end
        else if (gr_i == 4'd2) begin rf_we = 1'b1; rf_wa = RF_CMDP;  end
        else if (gr_i == 4'd3) begin rf_we = 1'b1; rf_wa = RF_DISPP; end
      end
      E_OSET:      begin rf_we = 1'b1; rf_wa = RF_PALP; rf_wd = ag_a[23:0]; end
      E_OSET_R1:   begin rf_we = 1'b1; rf_wa = RF_RLEP; rf_wd = rd_w[23:0]; end
      E_OSET_R2:   begin rf_we = 1'b1; rf_wa = RF_PALP; rf_wd = rd_w[23:0]; end
      E_FLAGB:     begin rf_we = (flagB != 0) && (v5 > 0); rf_wa = RF_SPECIAL; end
      E_SV0:       begin rf_we = 1'b1; rf_wa = RF_SV14; end
      E_SV1:       begin rf_we = 1'b1; rf_wa = RF_SV10; end
      E_OCHK2:     begin rf_we = 1'b1; rf_wa = RF_OROW; end
      E_OROW_DRAW: begin rf_we = (x < 9'd320); rf_wa = RF_RLEP; end
      E_ROW2:      begin rf_we = 1'b1; rf_wa = RF_STG; rf_wd = {5'd0, k0}; end
      // the sources start at the records (x is 0); the records step on
      E_DEC0:      begin rf_we = 1'b1; rf_wa = RF_SRC0; rf_wd = rf_q; end
      E_DEC1:      begin rf_we = 1'b1; rf_wa = RF_SRC1; rf_wd = rf_q; end
      E_DEC1A:     begin rf_we = 1'b1; rf_wa = RF_REC0; end
      E_DEC1B:     begin rf_we = 1'b1; rf_wa = RF_REC1; end
      E_CMD_AMT:   begin rf_we = 1'b1; rf_wa = amt_hi ? RF_SRC1 : RF_SRC0; end
      E_CMD_OP:    begin rf_we = 1'b1; rf_wa = RF_CMDP; end
      E_SP0:       begin rf_we = 1'b1; rf_wa = RF_SPSRC; end
      E_SP_DEF:    begin rf_we = ((op[5:4] & (ra[0] ? 2'b10 : 2'b01)) != 2'b00) && (lst_n != 4'd8);
                         rf_wa = RF_LST + {2'd0, lst_n[2:0]}; rf_wd = {5'd0, k0_next}; end
      E_SEAM0:     begin rf_we = (sm_i != lst_n); rf_wa = RF_SMT; rf_wd = rf_q; end
      E_COMP:      begin rf_we = 1'b1; rf_wa = RF_CPD; end              // k0 - 0x500
      E_COMP_D:    begin rf_we = (cp_left > 0); rf_wa = RF_DISPP; end
      E_COMP_N:    begin rf_we = 1'b1; rf_wa = RF_DISPP; end
      E_COMP_ADV:  begin rf_we = 1'b1; rf_wa = RF_CPD; end
      E_REND_FL:   begin rf_we = fl_ready && ($signed(rb) > 0); rf_wa = RF_SPECIAL; end
      E_RSW0:      begin rf_we = 1'b1; rf_wa = sv14_nz ? RF_CMDP : RF_SV14; end
      E_RSW1:      begin rf_we = 1'b1; rf_wa = rsw_restore ? RF_DISPP : RF_SV10; end
      default: ;
    endcase
  end

  task automatic call_rd(input a_t va, input logic [2:0] stream,
                         input logic [3:0] mask, input estate_t r);
    s_ra <= va; s_stream <= stream; s_mask <= mask; ret <= r; es <= E_SUB_RD;
  endtask
  task automatic call_wr(input a_t va, input logic [63:0] data,
                         input logic [3:0] mask, input estate_t r);
    s_va <= va; s_w16 <= data[15:0]; s_wg <= 1'b0; ret <= r; es <= E_SUB_WR;
    s_be <= {{2{mask[3]}}, {2{mask[2]}}, {2{mask[1]}}, {2{mask[0]}}};
  endtask
  task automatic call_sv(input logic [2:0] o, input a_t va,
                         input logic [15:0] m, input estate_t r);
    s_op <= o; s_va <= va; s_svmask <= m; ret <= r; es <= E_SUB_SV;
  endtask
  task automatic call_sv0(input logic [2:0] o, input estate_t r);   // no address
    s_op <= o; ret <= r; es <= E_SUB_SV;
  endtask
  task automatic call_copy(input a_t src, input logic [2:0] stream,
                           input v_t dst, input logic [8:0] groups,
                           input logic [1:0] m, input logic [63:0] fill,
                           input estate_t r);
    // the game's 8-byte loads take any byte alignment: an odd source is read
    // from the even address below it and shifted by a byte
    c_odd <= (m == 2'd0) && src[0];
    s_ra  <= {src[24:1], src[0] && (m != 2'd0)};
    s_stream <= stream; s_va <= V(dst); s_be <= 8'hff;
    c_rl <= groups; c_wl <= groups; c_xr <= (m == 2'd1) || ((m == 2'd0) && src[0]);
    c_mode <= m; s_w16 <= fill[15:0]; s_wg <= 1'b0;
    f_head <= 2'd0; f_tail <= 2'd0; f_cnt <= 3'd0; c_inflight <= 1'b0;
    ret <= r; es <= E_SUB_COPY;
  endtask
  task automatic call_alloc(input a_t va, input logic [5:0] nl,
                            input estate_t r);
    ret2 <= r;
    s_op <= SV_ALLOCROW; s_va <= va; s_svmask <= {10'd0, nl};
    ret <= E_SUB_ALLOCROW; es <= E_SUB_SV;
  endtask
  task automatic call_div(input logic [31:0] num, input logic [17:0] den,
                          input estate_t r);
    dv_num <= num; dv_den <= den; dv_r <= 18'd0; dv_i <= 6'd0;
    ret <= r; es <= E_SUB_DIV;
  endtask

  always_ff @(posedge clk) begin
    if (mmio_wr) begin
      case (mmio_addr)
        4'h0: r_k0 <= mmio_wdata;
        4'h1: begin
          k1c  <= ($signed(mmio_wdata) >= 32'sh310) ? 3'd0 : mmio_wdata[2:0];
          step <= ($signed(mmio_wdata) >= 32'sh310) ? 24'sd98 : $signed(mmio_wdata[26:3]);
        end
        4'h9: begin go <= 1'b1; g_known <= 1'b0; end
        default: ;
      endcase
    end
`ifdef KI2_STATS
    if (busy) stat_cycles <= stat_cycles + 32'd1;
`endif
    if (err_addr) err[0] <= 1'b1;

    if (reset) begin
      es   <= E_IDLE;
      busy <= 1'b0;
      go   <= 1'b0;
      err  <= 8'd0;
    end else begin
      case (es)
        // ------------------------------------------------------------------
        // subroutines
        // ------------------------------------------------------------------
        E_SUB_RD:  if (rd_ready) es <= E_SUB_RDW;
        E_SUB_RDW: if (rd_dv) begin rdq <= rd_data[31:0]; es <= ret; end
        E_SUB_WR:  if (wr_ready) es <= ret;
        E_SUB_SV:  if (sv_done) es <= ret;
        E_SUB_ALLOCROW: begin
          ar_present <= sv_pmask;
          es <= ret2;
        end
        E_SUB_COPY: begin
          if (rd_valid && rd_ready) begin
            if (c_rl != 9'd0) c_rl <= c_rl - 9'd1;
            else              c_xr <= 1'b0;
            s_ra[24:3] <= s_ra[24:3] + 22'd1;
          end
          c_inflight <= rd_valid && rd_ready;
          if (rd_dv) begin
            f_tail <= f_tail + 2'd1;
          end
          if (wr_valid && wr_ready) begin
            c_wl <= c_wl - 9'd1;
            s_va[18:3] <= s_va[18:3] + 16'd1;
            if (c_mode != 2'd2) f_head <= f_head + 2'd1;
          end
          f_cnt <= f_cnt + (rd_dv ? 3'd1 : 3'd0) -
                   ((wr_valid && wr_ready && c_mode != 2'd2) ? 3'd1 : 3'd0);
          if ((c_wl == 9'd0) && !c_inflight && !rd_dv) es <= ret;
        end
        E_SUB_DIV: begin
          if (dv_i == 6'd32) begin
            es <= ret;
          end else begin
            if ({dv_r[16:0], dv_num[31]} >= dv_den) begin
              dv_r <= {dv_r[16:0], dv_num[31]} - dv_den;
              dv_num <= {dv_num[30:0], 1'b1};
            end else begin
              dv_r <= {dv_r[16:0], dv_num[31]};
              dv_num <= {dv_num[30:0], 1'b0};
            end
            dv_i <= dv_i + 6'd1;
          end
        end

        // ------------------------------------------------------------------
        // frame start
        // ------------------------------------------------------------------
        E_IDLE: begin
          if (go) begin
            go     <= 1'b0;
            busy   <= 1'b1;
`ifdef KI2_STATS
            stat_cycles <= 32'd0;
`endif
            err    <= 8'd0;
            gr_i   <= 4'd0;
            ow_skip <= 1'b0; ow_rle <= 1'b0; ow_cnt <= 1'b0; ow_anim <= 1'b0;
            lst_w  <= 8'd0;
            lst_n  <= 4'd0;
            call_sv0(SV_INVAL, E_GREAD);
          end
        end

        E_GREAD: begin
          if (gr_i == 4'd11) begin
            g_known <= 1'b1;                    // mode and flag B are read
            es <= E_PRE;
          end else begin
            call_rd(gr_addr(gr_i), ST_MISC,
                    (gr_i == 4'd0 || gr_i == 4'd5 || gr_i >= 4'd9) ? 4'b0011 : 4'b0001,
                    E_GREAD_W);
          end
        end
        E_GREAD_W: begin
          case (gr_i)
            4'd0: frame  <= rd_w;
            4'd1: mode   <= rd_b;
            4'd2: flagA  <= rd_b;
            4'd3: flagB  <= rd_b;
            4'd4: skipf  <= rd_b;
            4'd5: rle_pre <= rd_w[31:24];
            4'd6: ocnt   <= rd_b;
            4'd7: oanim  <= rd_b;
            4'd8: voff   <= rd_b;
            default: ;                  // 9 fbg, 10 spbase: register file
          endcase
          gr_i <= gr_i + 4'd1;
          es <= E_GREAD;
        end

        E_PRE: begin
          frame <= (flagA != 0) ? 32'd0 : frame + 32'd1;
          rb    <= 16'd0;
          ra    <= 16'd0;
          thr_i <= 4'd0;
          es    <= E_THR;
        end
        E_THR: call_rd(ag, ST_MISC, 4'b0001, E_THR_CHK);
        E_THR_CHK: begin
          if (step < $signed({16'd0, rd_b})) begin
            gr_i <= 4'd0;
            es   <= E_PTRS;
          end else begin
            thr_i <= thr_i + 4'd1;
            es    <= E_THR;
          end
        end
        E_PTRS: begin
          case (gr_i)
            4'd0, 4'd1, 4'd2, 4'd3: call_rd(ag, ST_MISC, 4'b0011, E_PTRS_W);
            default: begin
              logic [7:0] wrap, an;
              wrap = (flagB != 0) ? 8'hC4 : (mode == 8'd2) ? 8'h62 : 8'h64;
              an = oanim + 8'd1;
              if (an == wrap) an = 8'd0;
              oset_off <= 6'd1 + ((flagB != 0) ? {2'd0, an[7:2]} : {1'b0, an[7:1]});
              // the vertical-offset stage's v = -voff rows, times 5 (640 = 5 << 7)
              v5 <= -((($signed({{10{voff[7]}}, voff})) <<< 2) + $signed({{10{voff[7]}}, voff}));
              es <= ((flagB != 0) || (mode != 0)) ? E_OSET : E_FLAGB;
            end
          endcase
        end
        E_PTRS_W: begin
          case (gr_i)
            4'd2: cmd_pre  <= rd_w[31:24];
            4'd3: disp_pre <= rd_w[31:24];
            default: ;                  // 0, 1: rec0 / rec1 (register file)
          endcase
          gr_i <= gr_i + 4'd1;
          es <= E_PTRS;
        end

        // overlay setup (0x8802DCB8)
        E_OSET: begin
          logic [7:0] wrap, an;
          wrap = (flagB != 0) ? 8'hC4 : (mode == 8'd2) ? 8'h62 : 8'h64;
          an = oanim + 8'd1;
          if (an == wrap) an = 8'd0;
          oanim <= an;
          ocnt  <= (flagB != 0) ? 8'h00 : 8'hFE;
          ow_cnt <= 1'b1; ow_anim <= 1'b1; ow_rle <= 1'b1;
          call_rd(ag, ST_MISC, 4'b0011, E_OSET_R1);
        end
        E_OSET_R1: begin
          rle_pre <= rd_w[31:24];
          call_rd(ag, ST_MISC, 4'b0011, E_OSET_R2);
        end
        E_OSET_R2: begin
          pj   <= 5'd0;
          es   <= E_OSET_PAL;
        end
        E_OSET_PAL: begin
          if (pj == 5'd16) es <= E_FLAGB;
          else call_rd(ag, ST_MISC, 4'b0001, E_OSET_PALW);
        end
        E_OSET_PALW: begin
          // the colour table: the game's VA 0x0 is TLB-mapped to RAM 0x0809_0000
          call_wr(R({16'h0900, pj[3:0], 4'd0}), {4{rd_h}}, 4'hf, E_OSET_PALN);
        end
        E_OSET_PALN: begin
          pj <= pj + 5'd1;
          es <= E_OSET_PAL;
        end

        E_FLAGB: begin
          // special moves down v rows (v * 640 = (v * 5) << 7); v5 is set in E_SHIFT0
          if (flagB != 0) begin
            rb <= -$signed({{8{voff[7]}}, voff});
          end
          es <= E_SV0;
        end
        E_SV0: begin                    // saved command pointer = command pointer
          sv14_nz <= (ag[23:0] != 24'd0) || (cmd_pre != 8'd0);
          es <= E_SV1;
        end
        E_SV1: es <= E_SHIFT;           // saved displacement pointer

        E_SHIFT: begin
          nrows <= 8'd0;
          x     <= 9'd0;
          call_sv(SV_WINDOW, ag, 16'd0, E_SHIFT2);
        end
        E_SHIFT2: call_alloc(ag, 6'd20, E_SHIFT3);
        E_SHIFT3: begin
          k0 <= ag[18:0];
          es <= E_ROW;
        end

        // ------------------------------------------------------------------
        // rows
        // ------------------------------------------------------------------
        // the window follows the staging row: rows k0-2 .. k0+3
        E_ROW: call_sv(SV_WINDOW, ag, 16'd0, E_ROW2);
        E_ROW2: begin
          lst_n    <= 4'd0;
          hdr_ok   <= 1'b0;
          drift_ok <= 1'b0;
          es <= ovl_row ? E_OCHK0 : E_DEC0;
        end
        E_OCHK0: call_rd(ag, ST_L0, 4'b0001, E_OCHK1);
        E_OCHK1: begin
          hdr0 <= rd_h;
          call_rd(ag, ST_L1, 4'b0001, E_OCHK2);
        end
        E_OCHK2: begin
          hdr1   <= rd_h;
          hdr_ok <= 1'b1;
          ow_skip <= 1'b1;
          ovl_skip_next <= (hdr0 == 16'd2 && rd_h == 16'd2);
          es <= E_OROW;
        end
        E_OROW: begin
          logic signed [8:0] c1;
          c1 = $signed({ocnt[7], ocnt}) + 9'sd1;
          if (mode == 8'd2 && $signed(ocnt) >= 8'sh46) begin
            ocnt <= c1[7:0];
            call_alloc(ag, 6'd20, E_OROW_Z);
          end else if (((flagB != 0) && ocnt == 8'h28) || ocnt == 8'h78) begin
            es <= E_OROW_END;
          end else begin
            ocnt <= c1[7:0];
            if (c1 <= 0) begin
              call_alloc(ag, 6'd20, E_OROW_Z);
            end else begin
              x  <= 9'd0;           // (the overlay row counts its pixels in x)
              call_alloc(ag, 6'd20, E_OROW_DRAW);
            end
          end
        end
        E_OROW_Z: call_copy(25'd0, ST_MISC, ag[18:0], 9'd80, 2'd2, 64'd0, E_OROW_END);
        E_OROW_DRAW: begin
          if (x == 9'd320) es <= E_OROW_END;
          else if (x > 9'd320) begin err[1] <= 1'b1; es <= E_FLUSH; end
          else call_rd(ag_a, ST_RLE, 4'b0001, E_OROW_DRAW2);   // R(rlep); (rlep + 1 written back)
        end
        E_OROW_DRAW2: begin
          logic [8:0] w;
          w = {5'd0, rd_b[3:0]} + 9'd1;
          x    <= x + w;
          call_copy(25'd0, ST_MISC, ag[18:0], (w >> 2) + 9'd1, 2'd2,
                    {4{pal_q}}, E_OROW_DRAW);
        end
        E_OROW_END: begin
          skipf <= ovl_skip_next;
          es <= E_DEC0;
        end

        // decode
        E_DEC0: begin
          if (hdr_ok) es <= E_DEC1;
          else call_rd(ag, ST_L0, 4'b0001, E_DECH0);
        end
        E_DECH0: begin
          hdr0 <= rd_h;
          call_rd(ag, ST_L1, 4'b0001, E_DECH1);
        end
        E_DECH1: begin
          hdr1 <= rd_h;
          es <= E_DEC1;
        end
        // allocate the staging row, then step the records
        E_DEC1: call_alloc(ag, 6'd20, E_DEC1A);
        E_DEC1A: es <= E_DEC1B;         // (register file: rec0 steps on)
        E_DEC1B: begin                  // (register file: rec1 steps on)
          hw   <= 10'd0;
          x    <= 9'd0;
          stg_alloc <= ~ar_present[19:0];
          es   <= E_CMD;
        end

        // op byte and (maybe) its count byte come back in one read
        E_CMD: call_rd(ag, ST_CMD, 4'b0011, E_CMD_OP);
        E_CMD_OP: begin
          logic [7:0] b0, b1;
          b0 = s_ra[0] ? rdq[15:8]  : rdq[7:0];
          b1 = s_ra[0] ? rdq[23:16] : rdq[15:8];
          op <= b0;
          if (!b0[6]) begin
            n    <= 9'd4;
            es   <= E_CMD_COPY;
          end else begin
            if (b1[7]) begin
              if (!b0[7]) begin
                n  <= {b0[1:0], b1[6:0]};
                es <= E_SP0;
              end else begin
                amt_hi  <= b0[5];
                amt_neg <= b0[4];
                amt11   <= {b0[3:0], b1[6:0]};
                es      <= E_CMD_AMT;
              end
            end else begin
              n  <= {2'd0, b1[6:0]};
              es <= E_CMD_COPY;
            end
          end
        end
        E_CMD_AMT: begin              // skip: move one source, then the next command
          es <= E_CMD;
        end
        E_CMD_COPY: begin
          if (n != 9'd0) begin
            hw <= hw_max;
            x  <= x + n;
            call_copy(ag, op[7] ? ST_L1 : ST_L0, k0, (n >> 2) + 9'd1, 2'd0, 64'd0, E_CMD_NEXT);
          end else begin
            es <= E_CMD_NEXT;
          end
        end
        E_CMD_NEXT: begin
          k0   <= k0_next;
          if (x == 9'd320) es <= E_SEAMS;
          else if (x > 9'd320) begin err[2] <= 1'b1; es <= E_FLUSH; end
          else call_rd(ag, ST_CMD, 4'b0011, E_CMD_OP);
        end

        // special run (0x8802D9B0)
        E_SP0: begin
          xold      <= x;
          x         <= x + n;
          if (no_drift || drift_ok) begin
            if (no_drift) drift <= 11'sd0;
            es <= E_SP1;
          end else begin
            logic signed [31:0] num, den;
            num = $signed(frame << 4);
            den = $signed({{16{rb[15]}}, rb}) + 32'sd110;
            if (den == 0) err[4] <= 1'b1;
            dv_neg_q <= num[31] ^ den[31];
            call_div(num[31] ? -num : num, den[31] ? -den : den, E_SP_DIV1);   // |den| < 2^17
          end
        end
        E_SP_DIV1: begin
          dv_neg_r <= dv_neg_q;               // remainder takes the quotient's sign
          call_div(dv_num, 18'd320, E_SP_DIV2);
        end
        E_SP_DIV2: begin
          drift    <= dv_neg_r ? -$signed({1'b0, dv_r[9:0]}) : $signed({1'b0, dv_r[9:0]});
          drift_ok <= 1'b1;
          es <= E_SP1;
        end
        E_SP1: begin
          logic  [8:0] g;
          g   = (n >> 2) + 9'd1;
          hw <= hw_max;
          if (skipf == 8'd0) begin
            call_copy(ag, ST_SP, k0, g, 2'd0, 64'd0, E_SP_POST);
          end else begin
            sk_a <= (hw > {1'b0, xold}) ? ((hw > 10'd320) ? 9'd320 : hw[8:0]) : xold;
            sk_b <= x;                  // xold + n
            sk_l <= 5'd0;
            es   <= E_SP_FILL;
          end
        end
        E_SP_FILL: begin
          // merge memory pixels [sk_a, sk_b) of allocated staging lines
          if (sk_a >= sk_b || sk_l == 5'd20) begin
            es <= E_SP_POST;
          end else begin
            // pixels [sk_a, sk_b) of line sk_l, as thermometer codes
            logic [15:0] m, ta, tb;
            ta = (sk_a[8:4] < sk_l) ? 16'h0000 : (sk_a[8:4] > sk_l) ? 16'hFFFF :
                 (16'hFFFF >> (5'd16 - {1'b0, sk_a[3:0]}));     // pixels below sk_a
            tb = (sk_b[8:4] < sk_l) ? 16'h0000 : (sk_b[8:4] > sk_l) ? 16'hFFFF :
                 (16'hFFFF >> (5'd16 - {1'b0, sk_b[3:0]}));     // pixels below sk_b
            if (sk_a[3:0] == 4'd0 && sk_a[8:4] == sk_l) ta = 16'h0000;
            if (sk_b[3:0] == 4'd0 && sk_b[8:4] == sk_l) tb = 16'h0000;
            m = tb & ~ta;
            sk_l <= sk_l + 5'd1;
            if (m != 16'd0 && stg_alloc[sk_l])
              call_sv(SV_SKIPFILL, ag, m, E_SP_FILL);
            else
              es <= E_SP_FILL;
          end
        end
        E_SP_POST: begin
          logic [1:0] msk;
          msk = ra[0] ? 2'b10 : 2'b01;
          sp_p <= k0;
          if ((op[3:2] & msk) != 2'b00) call_rd(ag, ST_MISC, 4'b0001, E_SP_EXT1);   // k0
          else es <= E_SP_DEF;
        end
        E_SP_EXT1: begin
          sp_p <= ag[18:0];
          call_wr(ag, {48'd0, rd_h}, 4'b0001, E_SP_DEF);
        end
        E_SP_DEF: begin
          logic [1:0] msk;
          msk = ra[0] ? 2'b10 : 2'b01;
          if ((op[5:4] & msk) != 2'b00) begin
            if (lst_n == 4'd8) err[3] <= 1'b1;
            else begin
              lst_w[lst_n[2:0]] <= 1'b1;
              lst_n <= lst_n + 4'd1;
            end
          end
          sp_p <= ag[18:0];
          call_rd(ag, ST_MISC, 4'b0001, E_SP_SEAM1);
        end
        E_SP_SEAM1: begin
          av_a <= rd_h;
          call_rd(ag, ST_MISC, 4'b0001, E_SP_SEAM2);
        end
        E_SP_SEAM2: call_wr(ag, {48'd0, avg2(av_a, rd_h)}, 4'b0001, E_SP_DONE);   // sp_p
        E_SP_DONE: es <= E_CMD_NEXT;    // advance as after a copy

        // deferred seams (0x8802DB68)
        E_SEAMS: begin
          sm_i <= 4'd0;
          es <= E_SEAM0;
        end
        E_SEAM0: begin
          if (sm_i == lst_n) begin
            es <= E_COMP;
          end else begin
            call_rd(ag, ST_MISC, 4'b0001, E_SEAM1);
          end
        end
        E_SEAM1: call_wr(ag, {48'd0, rd_h}, 4'b0001, E_SEAM2);
        E_SEAM2: call_rd(ag, ST_MISC, 4'b0001, E_SEAM3);
        E_SEAM3: begin
          av_a <= rd_h;
          call_rd(ag, ST_MISC, 4'b0001, E_SEAM4);
        end
        E_SEAM4: call_wr(ag, {48'd0, avg2(av_a, rd_h)}, 4'b0001, E_SEAM5);
        E_SEAM5: begin
          sm_i <= sm_i + 4'd1;
          es <= E_SEAM0;
        end

        // compose (0x8802D8DC)
        E_COMP: begin
          // (register file: RF_CPD = k0 - 0x500; the source is k0 - 0x280)
          cp_left <= 11'sd312;
          es <= E_COMP_H1;
        end
        E_COMP_H1: begin
          es <= E_COMP_D;
        end
        E_COMP_D: begin
          if (cp_left <= 0) es <= E_REND;
          else call_rd(ag_a, ST_DISP, 4'b0001, E_COMP_N);
        end
        E_COMP_N: begin
          cp_depth <= rd_b[3:0];
          if (rd_b[7:4] != 4'd0) err[5] <= 1'b1;
          call_rd(ag_a, ST_DISP, 4'b0001, E_COMP_GO);
        end
        E_COMP_GO: begin
          n  <= {1'b0, rd_b};
          cp_left <= cp_left - $signed({3'd0, rd_b});
          call_copy(ag, ST_MISC, rf_q[18:0],
                    ({1'b0, rd_b} >> 2) + 9'd1, cp_sh[0] ? 2'd1 : 2'd0, 64'd0, E_COMP_ADV);
        end
        E_COMP_ADV: begin
          es <= E_COMP_D;
        end

        // row end
        E_REND: begin
          logic [15:0] rbn;
          ra  <= ra + 16'd1;
          rbn = rb + 16'd1;
          rb  <= rbn;
          x <= 9'd0;
          nrows <= nrows + 8'd1;
          call_wr(ag, 64'd0, 4'hf, E_REND_CLR1);
        end
        E_REND_CLR1: call_wr(ag, 64'd0, 4'hf, E_REND_FL);
        E_REND_FL: if (fl_ready) es <= E_RSW0;          // queue the finished row
        // (special moves on in E_REND_FL, rb being the new value already)
        // the command/displacement pointers: restore the saved pair, or save them
        E_RSW0: begin
          rsw_restore <= sv14_nz;
          rsw_nz      <= (ag[23:0] != 24'd0) || (cmd_pre != 8'd0);
          es <= E_RSW1;
        end
        E_RSW1: begin
          sv14_nz <= rsw_restore ? 1'b0 : rsw_nz;
          es <= E_REND_NEXT;
        end
        E_REND_NEXT: es <= (nrows != 8'd240) ? E_ROW : E_ENDWAIT;
        // frame end: write the window back, then clear the last two rows of
        // the frame buffer named by the global (straight to memory)
        E_ENDWAIT: if (fl_idle) call_sv0(SV_FLUSH, E_ENDCLR_FILL);
        E_ENDCLR_FILL: begin
          gw_i <= 5'd0;
          call_copy(25'd0, ST_MISC, ag[18:0], 9'd160, 2'd2, 64'd0, E_GWRITE);
        end
        E_FLUSH: begin       // error exit
          gw_i <= 5'd0;
          call_sv0(SV_FLUSH, E_GWRITE);
        end
        E_GWRITE: begin
          if (gw_be == 4'd0) es <= E_GWRITE_N;
          else begin
            s_va <= ag; s_wg <= 1'b1;
            s_be <= gw_off[2] ? {gw_be, 4'd0} : {4'd0, gw_be};
            ret <= E_GWRITE_N; es <= E_SUB_WR;
          end
        end
        E_GWRITE_N: begin
          if (gw_i == 5'd20) es <= E_DONE;
          else begin
            gw_i <= gw_i + 5'd1;
            es <= E_GWRITE;
          end
        end
        E_DONE: if (all_idle) begin      // the last write has reached memory
          busy <= 1'b0;
          es <= E_IDLE;
        end
        default: es <= E_IDLE;
      endcase
    end
    // busy rises on the GO write itself (last, so a job ending this cycle
    // cannot clear it): the stub's held read of word 9 can reach the bridge
    // two cycles after the write, before E_IDLE would have set busy
    if (!reset && mmio_wr && mmio_addr == 4'h9) busy <= 1'b1;
  end
endmodule

`default_nettype wire
