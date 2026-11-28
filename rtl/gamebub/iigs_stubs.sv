// ============================================================================
// iigs_stubs.sv: empty stand-ins for the cards rtl/iigs/iigs.sv always
// instantiates but the Game Bub port leaves out (docs/PORT_PLAN.md, section 4).
//
//   twgs_card  TransWarp GS, absent (iigs.sv's twgs_present = 0). sel is 0,
//              as twgs_card drives it with enable = 0; iigs.sv reads the
//              speed/config outputs only when twgs_present is 1, and the NVRAM
//              and gfx/snd outputs only feed MiSTer's OSD and SD backup.
//   uthernet2  Uthernet II, absent (iigs_core ties uth_slot to 0, so sel is
//              never 1). Its W5100 memory is MiSTer DDR3 that Main shares.
// ============================================================================
module twgs_card (
	input  wire        clk,
	input  wire        reset,
	input  wire        enable,
	input  wire [7:0]  bank,
	input  wire [15:0] addr,
	input  wire        we,
	input  wire        phi2,
	input  wire        vda,
	input  wire        vpa,
	input  wire [7:0]  wr_data,
	input  wire        cyareg7,
	input  wire [2:0]  turbo_code,
	input  wire        host_irq_en,
	input  wire        host_gfx_en,
	input  wire        host_snd_en,
	output wire        gfx_en,
	output wire        snd_en,
	input  wire        boot_armed,
	input  wire        nmi_armed,
	output wire        sel,
	output wire [7:0]  dout,
	output wire        accel_en,
	output wire [2:0]  speed_code,
	output wire [2:0]  cfg_speed_code,
	output wire        cache_enable,
	output wire        irq_logic_en,
	input  wire [4:0]  bk_addr,
	input  wire        bk_wr,
	input  wire [7:0]  bk_data,
	output wire [7:0]  bk_q
);
	assign gfx_en         = 1'b0;
	assign snd_en         = 1'b0;
	assign sel            = 1'b0;
	assign dout           = 8'h00;
	assign accel_en       = 1'b0;
	assign speed_code     = 3'd0;
	assign cfg_speed_code = 3'd0;
	assign cache_enable   = 1'b0;
	assign irq_logic_en   = 1'b0;
	assign bk_q           = 8'hFF;
endmodule

module uthernet2 #(
	parameter [28:0] DDR_BASE = 29'h03FE0000
) (
	input  wire        clk,
	input  wire        reset,
	input  wire        enable,
	input  wire        sel,
	input  wire [1:0]  reg_a,
	input  wire        we,
	input  wire [7:0]  din,
	output wire [7:0]  dout,
	input  wire        cycle_end,
	output wire        stall,
	input  wire        DDRAM_BUSY,
	output wire [7:0]  DDRAM_BURSTCNT,
	output wire [28:0] DDRAM_ADDR,
	input  wire [63:0] DDRAM_DOUT,
	input  wire        DDRAM_DOUT_READY,
	output wire        DDRAM_RD,
	output wire [63:0] DDRAM_DIN,
	output wire [7:0]  DDRAM_BE,
	output wire        DDRAM_WE
);
	assign dout           = 8'h00;
	assign stall          = 1'b0;
	assign DDRAM_BURSTCNT = 8'd0;
	assign DDRAM_ADDR     = 29'd0;
	assign DDRAM_RD       = 1'b0;
	assign DDRAM_DIN      = 64'd0;
	assign DDRAM_BE       = 8'd0;
	assign DDRAM_WE       = 1'b0;
endmodule
