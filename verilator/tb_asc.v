/* tb_asc.v — Apple Sound Chip (V8 variant) register + $806 VOLUME semantics.
 *
 * Guards the master-volume path added 2026-12-17. Mac OS 6.0.8 and 7.1 set the
 * speaker level ONLY through $806; the register used to be stored and never
 * read, so their Sound control panel slider was inert (7.5.5 masked it by
 * scaling samples in software via Sound Manager 3.x).
 *
 * The field and the law are hardware-grounded, not guessed — MAME's asc_v8
 * ignores $806 entirely and cannot serve as the oracle here:
 *   - FIELD: the LC ROM's set-volume routine at $A51520 does
 *            andi.w #$7,d0 / move.b d0,$260.w / lsl.b #$5,d0 / move.b d0,$806(a0)
 *            => the 0..7 level sits in bits 7:5, written as a WHOLE byte
 *            (so bits 4:2 are zeroed by every volume change).
 *   - LAW:   MAME's PRIMETIME3_VOLUME_TABLE, recorded there as matching $806
 *            on real hardware: {0, .125, .1875, .25, .375, .5, .75, 1}.
 *
 * Tests:
 *   T1 hardwired V8 register reads (VERSION/MODE/CONTROL/FIFOMODE/WT/CLOCK)
 *   T2 VOLUME write/readback
 *   T3 VOLUME powers up at full scale ($E0), so nothing is silent pre-init
 *   T4 full-scale sample at volume 7 is bit-exact (unity, not 255/256)
 *   T5 the 8-step law, positive full scale
 *   T6 the law on a negative sample (arithmetic, not logical, shift)
 *   T7 step 0 is exact digital mute
 *   T8 a volume change applies even while the FIFO is empty (no stuck DC)
 *   T9 the ROM's own bytes: $1C (ASC init) mutes, $E0 (beep routine) is full
 *
 * Differential: T1/T2/T4 pass on the pre-fix RTL; T3/T5/T6/T7/T8/T9 fail it.
 *
 * Run (from verilator/):   make tb TB=asc        (or: make tb-all)
 * The source list lives in the Makefile (TB_SRC_asc), not here - hand-copied
 * build lines in these headers drift. cd_audio.sv supplies the cd_sdp
 * dual-port RAM the FIFO is built from.
 */

`timescale 1ns/1ps

module tb_asc;

	reg clk = 0;
	always #15.625 clk = ~clk;          // ~32 MHz, the core's clk_sys

	reg         reset    = 1;
	reg         cs       = 0;
	reg  [11:0] addr     = 0;
	reg  [15:0] data_in  = 0;
	reg         we       = 0;
	reg         cpu_as_n = 1;
	reg         uds_n    = 1;
	reg         lds_n    = 1;

	wire [7:0]  data_out;
	wire signed [15:0] sample_l, sample_r;
	wire        sample_tick;
	wire        irq;

	asc dut(
		.clk(clk), .reset(reset),
		.cs(cs), .addr(addr), .data_in(data_in), .data_out(data_out),
		.we(we), .cpu_as_n(cpu_as_n), .uds_n(uds_n), .lds_n(lds_n),
		.sample_l(sample_l), .sample_r(sample_r), .sample_tick(sample_tick),
		.irq(irq)
	);

	integer pass = 0, fail = 0;

	task check_eq16(input [255:0] name, input signed [15:0] got, input signed [15:0] want);
		begin
			if (got === want) begin
				pass = pass + 1;
			end else begin
				fail = fail + 1;
				$display("  FAIL %0s: got %0d ($%04h), want %0d ($%04h)",
				         name, got, got[15:0], want, want[15:0]);
			end
		end
	endtask

	task check_eq8(input [255:0] name, input [7:0] got, input [7:0] want);
		begin
			if (got === want) begin
				pass = pass + 1;
			end else begin
				fail = fail + 1;
				$display("  FAIL %0s: got $%02h, want $%02h", name, got, want);
			end
		end
	endtask

	// One 68k byte access. The CPU mirrors a byte on both lanes; the strobe
	// follows address parity. cpu_as_n returns high so the module's one-shot
	// (asc_armed) re-arms, which is what limits it to one push per access.
	task bus_write(input [11:0] a, input [7:0] d);
		begin
			@(posedge clk); #1;
			addr = a; data_in = {d, d}; cs = 1; we = 1; cpu_as_n = 0;
			uds_n = a[0]; lds_n = ~a[0];     // even -> UDS, odd -> LDS
			@(posedge clk);                  // we_stb fires on this edge
			@(posedge clk); #1;
			cs = 0; we = 0; uds_n = 1; lds_n = 1; cpu_as_n = 1;
			@(posedge clk);                  // asc_armed re-arms
		end
	endtask

	task bus_read(input [11:0] a, output [7:0] q);
		begin
			@(posedge clk); #1;
			addr = a; cs = 1; we = 0; cpu_as_n = 0;
			@(posedge clk); #1;
			q = data_out;
			cs = 0; cpu_as_n = 1;
			@(posedge clk);
		end
	endtask

	task reg_wr(input [3:0] r, input [7:0] d);
		bus_write(12'h800 + r, d);
	endtask

	task reg_rd(input [3:0] r, output [7:0] q);
		bus_read(12'h800 + r, q);
	endtask

	task push(input [7:0] b);
		bus_write(12'h000, b);
	endtask

	task push_n(input [7:0] b, input integer n);
		begin : pn
			integer k;
			for (k = 0; k < n; k = k + 1) push(b);
		end
	endtask

	// FIFOMODE bit7 empties the FIFO instantly (same path the ROM uses).
	task fifo_flush;
		begin
			reg_wr(4'h3, 8'h80);
			reg_wr(4'h3, 8'h00);
		end
	endtask

	task wait_pop(input integer n);
		begin : wp
			integer k;
			for (k = 0; k < n; k = k + 1) begin
				@(posedge clk);
				while (!sample_tick) @(posedge clk);
			end
			@(posedge clk);
		end
	endtask

	// The law, mirrored here so the TB is an independent statement of intent.
	function [8:0] gain_of(input [2:0] v);
		case (v)
			3'd0: gain_of = 9'd0;
			3'd1: gain_of = 9'd32;
			3'd2: gain_of = 9'd48;
			3'd3: gain_of = 9'd64;
			3'd4: gain_of = 9'd96;
			3'd5: gain_of = 9'd128;
			3'd6: gain_of = 9'd192;
			3'd7: gain_of = 9'd256;
		endcase
	endfunction

	// A FIFO byte becomes {~b[7], b[6:0], 8'h00} = 256 * signed(b ^ 0x80),
	// so the scaled result is exactly signed(b ^ 0x80) * gain. No rounding.
	function signed [15:0] expect_of(input [7:0] b, input [2:0] v);
		begin : eo
			reg signed [8:0] x;
			x = $signed({1'b0, b[7:0]}) - 9'sd128;     // offset binary -> -128..127
			expect_of = x * $signed({1'b0, gain_of(v)});
		end
	endfunction

	integer v;
	reg [7:0] q;
	reg signed [15:0] held;

	initial begin
		repeat (4) @(posedge clk); #1;
		reset = 0;
		repeat (4) @(posedge clk);

		// ---- T1: hardwired V8 register reads -------------------------------
		$display("T1 hardwired V8 register reads");
		reg_rd(4'h0, q); check_eq8("VERSION",    q, 8'hE8);
		reg_rd(4'h1, q); check_eq8("MODE",       q, 8'h01);
		reg_rd(4'h2, q); check_eq8("CONTROL",    q, 8'h01);
		reg_rd(4'h3, q); check_eq8("FIFOMODE",   q, 8'h01);
		reg_rd(4'h5, q); check_eq8("WTCONTROL",  q, 8'h00);
		reg_rd(4'h7, q); check_eq8("CLOCK",      q, 8'h00);
		reg_rd(4'h8, q); check_eq8("BATMANCTRL", q, 8'h00);

		// ---- T3: power-on VOLUME (read before anything writes it) -----------
		// Done here, before T2 dirties the register.
		$display("T3 power-on VOLUME is full scale");
		reg_rd(4'h6, q); check_eq8("VOLUME@reset", q, 8'hE0);

		// ---- T2: VOLUME write/readback -------------------------------------
		$display("T2 VOLUME write/readback");
		reg_wr(4'h6, 8'hA5);
		reg_rd(4'h6, q); check_eq8("VOLUME readback", q, 8'hA5);

		// ---- T4: unity at step 7 -------------------------------------------
		$display("T4 full scale at volume 7 is bit-exact");
		fifo_flush;
		reg_wr(4'h6, 8'hE0);               // step 7
		push_n(8'hFF, 8);
		wait_pop(2);
		check_eq16("0xFF @7 L", sample_l, 16'sh7F00);
		check_eq16("0xFF @7 R", sample_r, 16'sh7F00);

		// ---- T5: the 8-step law, positive full scale -----------------------
		$display("T5 the 8-step law (sample $FF)");
		for (v = 0; v < 8; v = v + 1) begin
			fifo_flush;
			reg_wr(4'h6, {v[2:0], 5'b00000});
			push_n(8'hFF, 8);
			wait_pop(2);
			check_eq16("law $FF", sample_l, expect_of(8'hFF, v[2:0]));
		end

		// ---- T6: negative sample (arithmetic shift) ------------------------
		$display("T6 the law on a negative sample (sample $00)");
		for (v = 0; v < 8; v = v + 1) begin
			fifo_flush;
			reg_wr(4'h6, {v[2:0], 5'b00000});
			push_n(8'h00, 8);
			wait_pop(2);
			check_eq16("law $00", sample_l, expect_of(8'h00, v[2:0]));
		end

		// ---- T7: exact mute ------------------------------------------------
		$display("T7 step 0 is exact digital mute");
		fifo_flush;
		reg_wr(4'h6, 8'h00);
		push_n(8'hFF, 8);
		wait_pop(2);
		check_eq16("mute $FF", sample_l, 16'sd0);
		fifo_flush;
		reg_wr(4'h6, 8'h00);
		push_n(8'h00, 8);
		wait_pop(2);
		check_eq16("mute $00", sample_l, 16'sd0);

		// ---- T8: volume change applies while the FIFO is empty -------------
		// A real analogue attenuator acts on the held level too; without this
		// a drop to mute would leave the last sample stuck out as a DC offset.
		$display("T8 volume change with an empty FIFO");
		fifo_flush;
		reg_wr(4'h6, 8'hE0);               // step 7
		push_n(8'hFF, 2);
		wait_pop(4);                       // drain past the last byte
		held = sample_l;
		check_eq16("held @7", held, 16'sh7F00);
		reg_wr(4'h6, {3'd5, 5'b00000});    // step 5 while empty
		wait_pop(2);
		check_eq16("held @5", sample_l, expect_of(8'hFF, 3'd5));
		reg_wr(4'h6, 8'h00);               // mute while empty
		wait_pop(2);
		check_eq16("held muted", sample_l, 16'sd0);

		// ---- T9: the ROM's own bytes ---------------------------------------
		// $1C is what the ASC init at $A0706E writes (internal field only, so
		// bits 7:5 = 0); $E0 is what the beep routine at $A45C96 writes.
		$display("T9 the ROM's own VOLUME bytes");
		fifo_flush;
		reg_wr(4'h6, 8'h1C);
		push_n(8'hFF, 8);
		wait_pop(2);
		check_eq16("ROM $1C (init)", sample_l, 16'sd0);
		fifo_flush;
		reg_wr(4'h6, 8'hE0);
		push_n(8'hFF, 8);
		wait_pop(2);
		check_eq16("ROM $E0 (beep)", sample_l, 16'sh7F00);

		$display("");
		$display("tb_asc: %0d passed, %0d failed", pass, fail);
		if (fail != 0) $fatal(1, "tb_asc FAILED");
		$finish;
	end

	// Safety net so a protocol mistake cannot hang CI.
	initial begin
		#80_000_000;
		$fatal(1, "tb_asc TIMEOUT");
	end

endmodule
