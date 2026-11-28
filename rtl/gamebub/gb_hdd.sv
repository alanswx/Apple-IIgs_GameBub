// ============================================================================
// gb_hdd.sv: the slot-7 ProDOS hard disk (rtl/iigs/hdd.sv), served from a
// file on the SD card through the firmware's on-demand file commands
// (framework v1.1 HostV0 core->host channel, firmware core/files_on_demand.rs).
//
// On MiSTer, hps_io answers hdd.sv's sd_rd/sd_wr by moving one 512-byte block
// between the SD card and hdd.sv's sector buffer. Here every block becomes a
// FileRead or FileWrite of 512 bytes between the file and BUF, a 512-byte
// window in the host address map that this module owns. The CPU is held by
// hdd.sv's DMA for the whole transfer, so the firmware's latency only slows
// the disk down.
//
//   read  : FileRead(file, BUF, offset, 512), then ack and copy BUF into
//           hdd.sv's buffer (one byte per hps_ram write)
//   write : ack and copy hdd.sv's buffer into BUF, drop ack (the CPU goes
//           on), then FileWrite(file, BUF, offset, 512). A later block waits
//           for it, so reads always see the written data.
//   flush : FileFlush half a second after the last write, so a power-off
//           without leaving the core keeps the data (the firmware also syncs
//           the file when the core exits).
//
// PROBE. When the IIgs is about to be released (start), FileGetSize finds
// whether a hard disk image was selected, and the first 64 bytes tell a
// 2IMG (.2mg) header from a raw ProDOS-order image (.hdv, .po). Only then is
// the image presented (img_mounted) and `ready` raised: the IIgs stays in
// reset until then, because the ROM's slot scan looks for the card's ROM,
// which hdd.sv shows only while an image is mounted. ProDOS addresses at most
// 65535 blocks (32 MiB - 512).
//
// HOST ADDRESS MAP (byte addresses, 32-bit, via gb_host's ext port)
//   0xF000_1000..0xF000_101C  core->host command words: the command and its
//                             parameters (read by the firmware), then the
//                             results (written back by it)
//   0x2000_0000..0x2000_01FC  BUF, file bytes least significant first, as
//                             every file the MCU sends (gb_host.sv)
// ============================================================================
`default_nettype none

module gb_hdd #(
	parameter integer CLK_HZ  = 14_322_917,
	parameter [31:0]  FILE_ID = 32'd5         // files.json "Hard Disk"
) (
	input  wire        clk,
	input  wire        reset,

	input  wire        hold,                  // the IIgs is held by the host
	input  wire        start,                 // pulse: about to release it, probe
	output reg         ready,                 // probe done (release the IIgs)
	output wire        active,                // a transfer (stretched, drive light)

	// ---- framework core->host command channel ----
	output reg         cmd_request,
	input  wire        cmd_busy,
	input  wire        cmd_done,
	input  wire        cmd_error,

	// ---- host memory window (gb_host ext port) ----
	input  wire        ext_en,                // one cycle per access
	input  wire        ext_we,
	input  wire [31:0] ext_addr,
	input  wire [31:0] ext_wdata,
	output wire [31:0] ext_rdata,             // the cycle after ext_en

	// ---- hdd.sv (iigs.sv HDD_* ports) ----
	input  wire [15:0] hdd_sector,
	input  wire [1:0]  hdd_read,
	input  wire [1:0]  hdd_write,
	output reg  [1:0]  hdd_mounted,
	output reg         hdd_readonly,
	output reg  [63:0] hdd_size,
	output reg  [8:0]  ram_addr,
	output reg  [7:0]  ram_di,
	input  wire [7:0]  ram_do,
	output reg         ram_we,
	output reg  [1:0]  hdd_ack,

	output wire [31:0] dbg
);

	localparam [31:0] OP_GET_SIZE = 32'h0400;
	localparam [31:0] OP_READ     = 32'h0402;
	localparam [31:0] OP_WRITE    = 32'h0403;
	localparam [31:0] OP_FLUSH    = 32'h0404;
	localparam [31:0] BUF_HOST    = 32'h2000_0000;
	localparam [31:0] MAGIC_2IMG  = 32'h474D_4932;   // "2IMG", little endian

	localparam integer FLUSH_TICKS   = CLK_HZ / 2;
	localparam integer TIMEOUT_TICKS = CLK_HZ * 2;  // probe only
	localparam integer ACTIVE_TICKS  = CLK_HZ / 10;

	// ---------------------------------------------------------------------
	// Command words and BUF, as the host sees them
	// ---------------------------------------------------------------------
	reg  [31:0] creg [0:7];
	reg  [31:0] creg_q;
	reg         rd_buf;                       // the last host read was BUF

	wire        host_creg = (ext_addr[31:5] == 27'h780_0080);   // 0xF000_1000..101F
	wire        host_buf  = (ext_addr[31:9] == 23'h10_0000);    // 0x2000_0000..01FF

	// BUF: one port, shared. The host touches it only while a FileRead or
	// FileWrite runs, and the copier only while none does.
	reg  [31:0] buf_mem [0:127];
	reg  [31:0] buf_q;
	reg  [6:0]  cp_addr;
	reg         cp_we;
	reg  [31:0] cp_wdata;
	wire        hb      = ext_en && host_buf;
	wire [6:0]  b_addr  = hb ? ext_addr[8:2] : cp_addr;
	wire        b_we    = hb ? ext_we : cp_we;
	wire [31:0] b_wdata = hb ? ext_wdata : cp_wdata;
	always @(posedge clk) begin
		if (b_we) buf_mem[b_addr] <= b_wdata;
		buf_q <= buf_mem[b_addr];
	end

	assign ext_rdata = rd_buf ? buf_q : creg_q;

	// ---------------------------------------------------------------------
	// Sequencer
	// ---------------------------------------------------------------------
	localparam [4:0]
		S_IDLE     = 5'd0,
		S_CMD      = 5'd1,   // run the command in creg, then go to `ret`
		S_CMD_DONE = 5'd2,
		S_CMD_END  = 5'd3,
		S_P_SIZE   = 5'd4,   // probe: size known
		S_P_HDR    = 5'd5,   // probe: header read, scan it
		S_P_HDR_W  = 5'd6,
		S_P_MOUNT  = 5'd7,
		S_P_MOUNT2 = 5'd8,
		S_RD_COPY  = 5'd9,   // read: BUF -> hdd.sv
		S_RD_WAIT  = 5'd10,
		S_RD_BYTE  = 5'd11,
		S_RD_END   = 5'd12,
		S_WR_COPY  = 5'd13,  // write: hdd.sv -> BUF
		S_WR_END   = 5'd14,
		S_WR_FILE  = 5'd15,
		S_FLUSHED  = 5'd16;

	reg  [4:0]  s = S_IDLE;
	reg  [4:0]  ret;
	reg  [24:0] tmo;
	reg         c_err;                        // the command failed or timed out

	reg         probe_pending = 1'b0;
	reg         probing = 1'b0;
	reg  [31:0] file_size;
	reg  [31:0] data_off;                     // byte offset of block 0
	reg  [15:0] nblocks;
	reg         is_2img;
	reg  [2:0]  hw;                           // header word index
	reg  [31:0] hdr [0:7];

	reg         unit;
	reg  [15:0] lba;
	reg  [6:0]  w;
	reg  [1:0]  bi;
	reg  [9:0]  cnt;
	reg  [31:0] pack;

	reg         flush_pending = 1'b0;
	reg  [23:0] flush_cnt;
	reg  [23:0] active_cnt = 24'd0;

	reg  [15:0] n_reads, n_writes;
	reg  [3:0]  n_errors;

	assign active = (active_cnt != 24'd0);

	wire [31:0] offset = data_off + {7'd0, lba, 9'd0};

	task automatic issue(input [31:0] op, input [31:0] p2, input [31:0] p3,
	                     input [31:0] p5, input [4:0] next);
		creg[0] <= op;
		creg[1] <= FILE_ID;
		creg[2] <= p2;
		creg[3] <= p3;
		creg[4] <= 32'd0;
		creg[5] <= p5;
		ret     <= next;
		s       <= S_CMD;
	endtask

	integer i;
	always @(posedge clk) begin
		ram_we <= 1'b0;
		cp_we  <= 1'b0;
		hdd_mounted <= 2'b00;
		if (active_cnt != 24'd0) active_cnt <= active_cnt - 24'd1;

		if (hold) ready <= 1'b0;
		if (start) probe_pending <= 1'b1;

		// ---- host side of the command words ----
		if (ext_en) begin
			rd_buf <= host_buf;
			if (host_creg) begin
				if (ext_we) creg[ext_addr[4:2]] <= ext_wdata;
				creg_q <= creg[ext_addr[4:2]];
			end
		end

		case (s)
		S_IDLE: begin
			if (probe_pending) begin
				probe_pending <= 1'b0;
				probing <= 1'b1;
				issue(OP_GET_SIZE, 32'd0, 32'd0, 32'd0, S_P_SIZE);
			end else if (hdd_read != 2'b00) begin
				unit <= hdd_read[1];
				lba  <= hdd_sector;
				n_reads <= n_reads + 16'd1;
				active_cnt <= ACTIVE_TICKS;
				if (hdd_read[1]) s <= S_RD_COPY;   // no unit 1: no file read
				else issue(OP_READ, BUF_HOST, data_off + {7'd0, hdd_sector, 9'd0}, 32'd512, S_RD_COPY);
			end else if (hdd_write != 2'b00) begin
				unit <= hdd_write[1];
				lba  <= hdd_sector;
				n_writes <= n_writes + 16'd1;
				active_cnt <= ACTIVE_TICKS;
				hdd_ack[hdd_write[1]] <= 1'b1;
				cnt  <= 10'd0;
				s    <= S_WR_COPY;
			end else if (flush_pending) begin
				if (flush_cnt != 24'd0) flush_cnt <= flush_cnt - 24'd1;
				else begin
					flush_pending <= 1'b0;
					issue(OP_FLUSH, 32'd0, 32'd0, 32'd0, S_FLUSHED);
				end
			end
		end

		// ---- one core->host command ----
		S_CMD: begin
			cmd_request <= 1'b1;
			tmo   <= TIMEOUT_TICKS[24:0];
			s     <= S_CMD_DONE;
		end
		S_CMD_DONE: begin
			tmo <= tmo - 25'd1;
			if (cmd_done) begin
				c_err <= cmd_error || (creg[0] != 32'd0);
				cmd_request <= 1'b0;
				s <= S_CMD_END;
			end else if (probing && tmo == 25'd0) begin
				// Only the probe gives up (firmware without on-demand files):
				// a block must not be lost because the firmware was slow.
				c_err <= 1'b1;
				cmd_request <= 1'b0;
				s <= S_CMD_END;
			end
		end
		S_CMD_END: begin
			// the framework clears busy/done once the request is gone
			if (!cmd_done && !cmd_busy) begin
				if (c_err && n_errors != 4'hF) n_errors <= n_errors + 4'd1;
				s <= ret;
			end
		end

		// ---- probe ----
		S_P_SIZE: begin
			file_size <= (creg[2] != 32'd0) ? 32'hFFFF_FFFF : creg[1];
			if (c_err || (creg[1] == 32'd0 && creg[2] == 32'd0)) begin
				nblocks <= 16'd0;
				s <= S_P_MOUNT;
			end else
				issue(OP_READ, BUF_HOST, 32'd0, 32'd64, S_P_HDR);
		end
		S_P_HDR: begin
			hw <= 3'd0;
			cp_addr <= 7'd0;
			s <= c_err ? S_P_MOUNT : S_P_HDR_W;
			if (c_err) nblocks <= 16'd0;
		end
		S_P_HDR_W: begin
			// buf_q holds word hw - 1 (cp_addr ran one ahead)
			cp_addr <= cp_addr + 7'd1;
			if (cp_addr != 7'd0) begin
				hdr[hw] <= buf_q;
				hw <= hw + 3'd1;
				if (hw == 3'd7) begin
					s <= S_P_MOUNT;
					// 2IMG: +0C format (1 = ProDOS order), +10 flags (bit 31
					// locked), +14 blocks, +18 data offset, +1C data length
					if (hdr[0] == MAGIC_2IMG) begin
						is_2img      <= 1'b1;
						data_off     <= hdr[6];
						hdd_readonly <= hdr[4][31];
						nblocks      <= (hdr[3] != 32'd1) ? 16'd0 :
						                (hdr[5] != 32'd0) ? ((hdr[5] > 32'hFFFF) ? 16'hFFFF : hdr[5][15:0]) :
						                ((buf_q > 32'h01FF_FFFF) ? 16'hFFFF : buf_q[24:9]);
					end else begin
						is_2img      <= 1'b0;
						data_off     <= 32'd0;
						hdd_readonly <= 1'b0;
						nblocks      <= (file_size > 32'h01FF_FFFF) ? 16'hFFFF : file_size[24:9];
					end
				end
			end
		end
		S_P_MOUNT: begin
			// unit 1 first, empty: hdd.sv keeps its mounted bits unreset
			hdd_size    <= 64'd0;
			hdd_mounted <= 2'b10;
			s <= S_P_MOUNT2;
		end
		S_P_MOUNT2: begin
			hdd_size    <= {39'd0, nblocks, 9'd0};
			hdd_mounted <= 2'b01;
			probing     <= 1'b0;
			ready       <= !hold;
			s <= S_IDLE;
		end

		// ---- read: BUF -> hdd.sv, one byte per write ----
		S_RD_COPY: begin
			hdd_ack[unit] <= 1'b1;
			w  <= 7'd0;
			cp_addr <= 7'd0;
			s  <= S_RD_WAIT;
		end
		S_RD_WAIT: begin
			bi <= 2'd0;
			s  <= S_RD_BYTE;
		end
		S_RD_BYTE: begin
			ram_addr <= {w, bi};
			ram_di   <= buf_q[{bi, 3'b000} +: 8];
			ram_we   <= 1'b1;
			bi <= bi + 2'd1;
			if (bi == 2'd3) begin
				w <= w + 7'd1;
				cp_addr <= w + 7'd1;
				s <= (w == 7'd127) ? S_RD_END : S_RD_WAIT;
			end
		end
		S_RD_END: begin
			hdd_ack <= 2'b00;
			s <= S_IDLE;
		end

		// ---- write: hdd.sv -> BUF. ram_do is ram_addr's byte 3 clocks on ----
		S_WR_COPY: begin
			cnt <= cnt + 10'd1;
			ram_addr <= cnt[8:0];
			if (cnt >= 10'd3) begin
				pack <= {ram_do, pack[31:8]};
				if (cnt[1:0] == 2'd2) begin       // byte (cnt - 3) is the 4th of a word
					cp_we    <= 1'b1;
					cp_addr  <= 7'((cnt - 10'd3) >> 2);
					cp_wdata <= {ram_do, pack[31:8]};
				end
			end
			if (cnt == 10'd514) s <= S_WR_END;
		end
		S_WR_END: begin
			hdd_ack <= 2'b00;
			if (unit) s <= S_IDLE;
			else issue(OP_WRITE, BUF_HOST, offset, 32'd512, S_WR_FILE);
		end
		S_WR_FILE: begin
			flush_pending <= 1'b1;
			flush_cnt     <= FLUSH_TICKS[23:0];
			s <= S_IDLE;
		end
		S_FLUSHED: s <= S_IDLE;

		default: s <= S_IDLE;
		endcase

		if (reset) begin
			s             <= S_IDLE;
			ready         <= 1'b0;
			cmd_request   <= 1'b0;
			probe_pending <= 1'b0;
			probing       <= 1'b0;
			flush_pending <= 1'b0;
			hdd_ack       <= 2'b00;
			hdd_mounted   <= 2'b00;
			hdd_size      <= 64'd0;
			hdd_readonly  <= 1'b0;
			data_off      <= 32'd0;
			nblocks       <= 16'd0;
			is_2img       <= 1'b0;
			n_reads       <= 16'd0;
			n_writes      <= 16'd0;
			n_errors      <= 4'd0;
			active_cnt    <= 24'd0;
			for (i = 0; i < 8; i = i + 1) creg[i] <= 32'd0;
		end
	end

	// {block count != 0, ready, 2IMG, errors, writes[7:0], reads}
	assign dbg = {nblocks != 16'd0, ready, is_2img, 1'b0, n_errors, n_writes[7:0], n_reads};

endmodule

`default_nettype wire
