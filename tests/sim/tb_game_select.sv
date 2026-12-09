`timescale 1ns/1ps
`default_nettype none

// The game-select register at bridge 0xF0000010 is written by the KI2
// instance JSON through memory_writes. On hardware that write lands AFTER
// loader_reset has released (loader_reset follows PLL lock) and after S_SEL
// has already emitted the selector word, so this bench writes it in that
// order and checks the LIVE outputs: game_ki2_o and img_size must follow the
// register. Run with -DWRITE_KI2 (expect KI2) and without (expect KI1).
module tb_game_select;
	wire game_ki2_o;
	reg clk_74a = 0, clk = 0, loader_reset = 1, loader_abort = 0, loader_end = 0;
	reg [31:0] bridge_addr = 0, bridge_wr_data = 0;
	reg bridge_wr = 0, bridge_rd = 0;
	reg target_dataslot_ack = 0, target_dataslot_done = 0;
	reg [31:0] pad_key = 0;
	wire [31:0] debug_loader_info;

	wire [127:0] status; wire [1:0] buttons; wire forced_scandoubler;
	wire [31:0] joystick_0, joystick_1; wire [10:0] ps2_key;
	wire ioctl_download, ioctl_wr; wire [15:0] ioctl_index, ioctl_dout; wire [26:0] ioctl_addr;
	reg ioctl_wait = 0;
	reg sd_rd = 0, sd_wr = 0; reg [31:0] sd_lba = 0; reg [5:0] sd_blk_cnt = 0;
	wire sd_ack; wire [12:0] sd_buff_addr; wire [15:0] sd_buff_dout;
	wire [15:0] sd_buff_din; wire sd_buff_wr; wire img_mounted, img_readonly;
	wire [63:0] img_size; wire overflow; wire [31:0] debug_disk_info;
	wire target_dataslot_read, target_dataslot_write;
	wire [15:0] target_dataslot_id;
	wire [31:0] target_dataslot_slotoffset, target_dataslot_bridgeaddr, target_dataslot_length;
	wire [31:0] disk_bridge_rd_data;

	pk_io #(.ROM_BYTES(4718592)) dut (
		.clk_74a(clk_74a), .apf_reset_n(1'b1),
		.bridge_addr(bridge_addr), .bridge_rd(bridge_rd),
		.bridge_wr(bridge_wr), .bridge_wr_data(bridge_wr_data),
		.dataslot_update(1'b0), .dataslot_update_id(16'd0), .dataslot_update_size(32'd0),
		.target_dataslot_read(target_dataslot_read), .target_dataslot_write(target_dataslot_write),
		.target_dataslot_ack(target_dataslot_ack), .target_dataslot_done(target_dataslot_done),
		.target_dataslot_err(3'd0),
		.target_dataslot_id(target_dataslot_id), .target_dataslot_slotoffset(target_dataslot_slotoffset),
		.target_dataslot_bridgeaddr(target_dataslot_bridgeaddr),
		.target_dataslot_length(target_dataslot_length), .disk_bridge_rd_data(disk_bridge_rd_data),
		.pad_key(pad_key), .game_select(16'd0), .dip_switches_i(16'hffff),
		.loader_reset(loader_reset), .loader_abort(loader_abort), .loader_end(loader_end),
		.debug_loader_info(debug_loader_info),
		.clk(clk), .status(status), .buttons(buttons), .forced_scandoubler(forced_scandoubler),
		.joystick_0(joystick_0), .joystick_1(joystick_1), .ps2_key(ps2_key),
		.ioctl_download(ioctl_download), .ioctl_wr(ioctl_wr), .ioctl_index(ioctl_index),
		.ioctl_addr(ioctl_addr), .ioctl_dout(ioctl_dout), .ioctl_wait(ioctl_wait),
		.sd_lba(sd_lba), .sd_blk_cnt(sd_blk_cnt), .sd_rd(sd_rd), .sd_wr(sd_wr),
		.sd_ack(sd_ack), .sd_buff_addr(sd_buff_addr), .sd_buff_dout(sd_buff_dout),
		.sd_buff_din(sd_buff_din), .sd_buff_wr(sd_buff_wr), .img_mounted(img_mounted),
		.img_readonly(img_readonly), .img_size(img_size), .overflow(overflow),
		.debug_disk_info(debug_disk_info),
		.game_ki2_o(game_ki2_o)
	);

	always #6.734 clk_74a = ~clk_74a;
	always #10.0  clk = ~clk;

	reg        seen = 0;
	reg [15:0] sel  = 16'hDEAD;
	always @(posedge clk)
		if (!seen && ioctl_wr && ioctl_download && ioctl_index == 16'h0000) begin
			seen <= 1; sel <= ioctl_dout;
		end

// Modes: WRITE_KI2 (selector = 1), WRITE_KI2_SWAP (selector byte-swapped,
// 0x01000000), ROM_KI2 (KI2 boot-ROM word at 0x388), ROM_KI1 (KI1 word at
// 0x388, must stay KI1), none (stays KI1).
`ifdef WRITE_KI2
	`define EXPECT_KI2
	localparam [31:0] W_ADDR = 32'hF0000010, W_DATA = 32'h0000_0001;
`elsif WRITE_KI2_SWAP
	`define EXPECT_KI2
	localparam [31:0] W_ADDR = 32'hF0000010, W_DATA = 32'h0100_0000;
`elsif ROM_KI2
	`define EXPECT_KI2
	localparam [31:0] W_ADDR = 32'h0000_0388, W_DATA = 32'h0ff0_0131;
`elsif ROM_KI1
	localparam [31:0] W_ADDR = 32'h0000_0388, W_DATA = 32'h0ff0_012f;
`endif
`ifdef EXPECT_KI2
	localparam [15:0] EXP_SEL  = 16'd1;
	localparam [63:0] EXP_SIZE = 64'd457673216;
`else
	localparam [15:0] EXP_SEL  = 16'd0;
	localparam [63:0] EXP_SIZE = 64'd131076608;
`endif

	initial begin
		#200 loader_reset = 0;              // PLL lock: S_SEL fires right away
		repeat (50) @(posedge clk);
		if (!seen) begin
			$display("FAIL_GAME_SELECT selector word never emitted"); $finish;
		end
`ifdef W_NONE
`else
		// After S_SEL, as on the Pocket (memory_writes, then slot data).
		@(posedge clk_74a);
		bridge_addr <= W_ADDR; bridge_wr_data <= W_DATA; bridge_wr <= 1;
		@(posedge clk_74a);
		bridge_wr <= 0; bridge_addr <= 0;
`endif
		repeat (50) @(posedge clk);
		if (game_ki2_o !== EXP_SEL[0])
			$display("FAIL_GAME_SELECT game_ki2_o %b expected %b", game_ki2_o, EXP_SEL[0]);
		else if (img_size !== EXP_SIZE)
			$display("FAIL_GAME_SELECT img_size %0d expected %0d", img_size, EXP_SIZE);
		else
			$display("PASS_GAME_SELECT live=%0d sel_word=%0d img_size=%0d", game_ki2_o, sel, img_size);
		$finish;
	end
endmodule
