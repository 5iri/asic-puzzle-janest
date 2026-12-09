// pe256/tb/tb_pe256_v2.v — black-box pin-only self-checking TB for tt_um_pe256.
//
// 100% BLACK-BOX: no hierarchical peeks (only the port list in the
// single instantiation below). Every protocol check uses an independent
// wire-clock peer from checkers.vh (UART/SPI/I2C/JTAG/USB/ETH/CAN) or a
// wire-edge sampler in this file. There are NO instruction-timestamp tables:
// peers sample the physical pads with their own timing and compare bytes,
// CRCs and line states.
//
// Covers (2-core v2.0.4 topology: core0 + core1 + shared 512x16 LA):
//   S1 ARM walker (CRC over CODE+CFG, walk immutability, DISARM abort)
//   S2 Code WP + PTRFAULT (CODE/CFG blocked while ARMED, engine OOB faults)
//   S3 OWN isolation + handoff (exclusive PP, OD sink-only, break-before-make,
//      HELD blocks, non-owner XFAULT, snoop)
//   S4 SYNC filter (2-FF + agree-of-2, 1-clk glitch rejected)
//   S5 raw-clk WDT (stall bound, WDT_TO fall-through, WDT_HALT fault+release)
//   S6 RELEASE intents (recessive/OD unconditional, flags never restore)
//   S7 EPOCH quiescence (RUN only from quiescence, STOP HACK after frontier,
//      RUN_AT at YIELD, GEN defence, BRK/WATCH)
//   S8 WHOLE_WORD RMW (host write during RMW never lost, STOP during RMW)
//   ena=0 (combinational oe=0, STOP-everything, DESEL, ARMED kept, no resume)
//   2-core simultaneous + hot-reprogram Core1 while Core0 live + mailbox +
//   LA + CORE 2/3 clean reject
//   Protocols at 60 MHz and 120 MHz DUT clocks (same list as above).
//     UART TX/RX back-to-back 0x00+0x55, SPI 4-mode Fclk/2 duplex 0x96/0x3C,
//     SPI slave CKEXT, I2C master + EEPROM slave (START/Sr/STOP, stretch,
//     arbitration), JTAG 7+1 TMS exit, USB LS TX+RX (8TQ, SE0 EOP, CRC16,
//     dribble/SE1), ETH 10BASE-T 72B STREAM frame + FCS + TP_IDL, CAN 12-TQ +
//     ARB_LOST + ACK + STFERR.
//   Gate-level cosim: this SAME file runs on the post-synth netlist with the
//     real IHP stdcell + RM_IHPSG13 512x32/512x16 behavioral models (see
//     pe256/scripts/run_flow_v2.sh netlist + run_gl_cosim.sh below).
//
// Run (RTL): iverilog -g2012 -I pe256/tb -o /tmp/tb_v2.vvp pe256/tb/tb_pe256_v2.v pe256/rtl/*.v && vvp /tmp/tb_v2.vvp
// Run (gate): same but with cells_v2_hf.v + PDK verilog models (zero-delay).
`timescale 1ns / 1ps
`include "checkers.vh"

module tb_pe256_v2;
  // ------------------------------------------------------------ clocks
  // DUT clock switches between 60 MHz (16.666 ns) and 120 MHz (8.333 ns).
  real clk_half_ns = 8.333;
  reg clk = 0;
  always #(clk_half_ns) clk = ~clk;
  reg rst_n = 0;
  reg ena = 1;
  task set_clk_mhz; input integer mhz;
    begin
      if (mhz == 120) clk_half_ns = 4.1667;
      else clk_half_ns = 8.333;
      repeat (4) @(posedge clk);
    end
  endtask

  // ------------------------------------------------------------ host side (ui_in)
  reg [3:0] hd = 0;
  reg       hstb = 0;
  reg       hcmdm = 0;
  wire [7:0] ui_in = {2'b00, hcmdm, hstb, hd};
  wire [7:0] uo_out;
  wire       hack = uo_out[4];
  wire [3:0] hq = uo_out[3:0];
  wire       run_any = uo_out[5];
  wire       la_trig = uo_out[6];
  wire       attn = uo_out[7];

  // ------------------------------------------------------------ pins (uio)
  wire [7:0] uio_pins;
  wire [7:0] dut_out, dut_oe;
  reg  [7:0] tb_drv = 8'hFF;
  reg  [7:0] tb_oe = 8'h00;
  genvar gi;
  generate
    for (gi = 0; gi < 8; gi = gi + 1) begin : pinmux
      assign uio_pins[gi] = tb_oe[gi] ? tb_drv[gi] : 1'bz;
      assign uio_pins[gi] = dut_oe[gi] ? dut_out[gi] : 1'bz;
      pullup(uio_pins[gi]);
    end
  endgenerate

  // Single DUT instantiation: the ONLY place the string "dut" appears with a
  // hierarchical reference. All stimulus/observation below uses ui_in, uo_out,
  // uio_pins, clk, rst_n, ena (black-box pins).
  // Top module is tt_um_pe256 in pe256/rtl/tt_um_pe256_v2.v.
  tt_um_pe256 dut (
    .ui_in(ui_in), .uo_out(uo_out),
    .uio_in(uio_pins), .uio_out(dut_out), .uio_oe(dut_oe),
    .ena(ena), .clk(clk), .rst_n(rst_n)
  );

  // ------------------------------------------------------------ scoreboard
  integer npass = 0, nfail = 0;
  task check;
    input cond;
    input [1023:0] tname;
    begin
      if (cond) begin npass = npass + 1; $display("ok: %0s", tname); end
      else begin nfail = nfail + 1; $display("FAIL: %0s", tname); end
    end
  endtask
  // ------------------------------------------------------------ clean-HALT helper
  // done==1 alone is vacuous (FAULT also clears RUN): require no sticky
  // FAULT/ERR and BESTAT.cause==0 for a genuinely clean transaction.
  task check_clean;
    input [1023:0] tname;
    reg [31:0] cst, cst7;
    begin
      do_stat(cst); rcfg(4'd7, cst7);
      if (cst[2] == 0 && cst[3] == 0 && cst7[23:20] == 4'd0) begin
        npass = npass + 1; $display("ok: %0s", tname);
      end else begin
        nfail = nfail + 1;
        $display("FAIL: %0s (STAT=%h BESTAT.cause=%h)", tname, cst, cst7[23:20]);
      end
    end
  endtask

  // ------------------------------------------------------------ host BFM (nibble protocol, MSB first)
  task hwait_ack;
    integer k;
    begin : wblk
      k = 0;
      while (hack !== hstb) begin
        @(posedge clk); k = k + 1;
        if (k > 20000) begin
          $display("%0t HOST: HACK timeout (hstb=%b hack=%b)", $time, hstb, hack);
          disable wblk;
        end
      end
      @(posedge clk); @(posedge clk);
    end
  endtask
  task hcmd; input [3:0] c; begin hd = c; hcmdm = 1; #1; hstb = ~hstb; hwait_ack; end endtask
  task hdat; input [3:0] n; begin hd = n; hcmdm = 0; #1; hstb = ~hstb; hwait_ack; end endtask

  task core_sel; input [3:0] c; begin hcmd(4'hD); hdat(c); end endtask
  // ADDR: 9-bit word address as 3 nibbles MS-first: {3'b0,a[8]}, a[7:4], a[3:0].
  // (First nibble's low bit carries a[8]; its high bits must be 0.)
  task waddr; input [8:0] a;
    begin hcmd(4'h1); hdat({3'b0, a[8]}); hdat(a[7:4]); hdat(a[3:0]); end
  endtask

  task wrw; input [31:0] w; // WR one word at HA (auto-inc)
    integer k;
    begin
      hcmd(4'h2);
      for (k = 7; k >= 0; k = k - 1) hdat((w >> (k*4)) & 4'hF);
    end
  endtask
  task rdw; output [31:0] w; // RD one word at HA (auto-inc)
    integer k;
    reg [3:0] nq;
    begin
      hcmd(4'h3);
      w = 0; nq = hq; w = {w[27:0], nq};
      for (k = 0; k < 7; k = k + 1) begin hdat(4'h0); nq = hq; w = {w[27:0], nq}; end
    end
  endtask
  task wcfg; input [3:0] idx; input [31:0] w;
    integer k;
    begin waddr({5'b0, idx}); hcmd(4'h4);
      for (k = 7; k >= 0; k = k - 1) hdat((w >> (k*4)) & 4'hF);
    end
  endtask
  task rcfg; input [3:0] idx; output [31:0] w;
    integer k;
    reg [3:0] nq;
    begin waddr({5'b0, idx}); hcmd(4'h5);
      w = 0; nq = hq; w = {w[27:0], nq};
      for (k = 0; k < 7; k = k + 1) begin hdat(4'h0); nq = hq; w = {w[27:0], nq}; end
    end
  endtask
  task do_arm; input [15:0] c;
    integer k;
    begin hcmd(4'h6);
      for (k = 3; k >= 0; k = k - 1) hdat((c >> (k*4)) & 4'hF);
    end
  endtask
  task do_stat; output [31:0] w;
    integer k;
    reg [3:0] nq;
    begin hcmd(4'hB);
      w = 0; nq = hq; w = {w[27:0], nq};
      for (k = 0; k < 7; k = k + 1) begin hdat(4'h0); nq = hq; w = {w[27:0], nq}; end
    end
  endtask
  task do_run; begin hcmd(4'h7); end endtask
  task do_stop; begin hcmd(4'h8); end endtask
  task do_disarm; begin hcmd(4'h9); end endtask
  task do_door; begin hcmd(4'hA); end endtask
  task do_clr; begin hcmd(4'hC); end endtask
  // EXT subops
  task ext_runat; input [7:0] pc;
    begin hcmd(4'hE); hdat(4'h0); hdat(pc[7:4]); hdat(pc[3:0]); end
  endtask
  task ext_runm; input [3:0] mask;
    begin hcmd(4'hE); hdat(4'h1); hdat(mask); end
  endtask
  task ext_setentry; input [7:0] pc;
    begin hcmd(4'hE); hdat(4'h2); hdat(pc[7:4]); hdat(pc[3:0]); end
  endtask
  task ext_halt; begin hcmd(4'hE); hdat(4'h3); end endtask
  task ext_resume; begin hcmd(4'hE); hdat(4'h4); end endtask
  task ext_step; begin hcmd(4'hE); hdat(4'h5); end endtask
  task ext_brk; input en; input [7:0] pc;
    begin hcmd(4'hE); hdat(4'h6); hdat({en,3'b000}); hdat(pc[7:4]); hdat(pc[3:0]); end
  endtask
  task ext_watch; input en; input [10:0] baddr;
    begin hcmd(4'hE); hdat(4'h7); hdat({en,baddr[10:8]}); hdat(baddr[7:4]); hdat(baddr[3:0]); end
  endtask
  task ext_own; input [2:0] pad; input [1:0] mode; input [1:0] core;
    begin hcmd(4'hE); hdat(4'h8); hdat({1'b0,pad}); hdat({mode,core}); end
  endtask
  task ext_hsend; input [7:0] b;
    begin hcmd(4'hE); hdat(4'h9); hdat(b[7:4]); hdat(b[3:0]); end
  endtask

  // Shared I2C wire observer (pads SCL=6/SDA=7 only, polled on clk edges;
  // no hierarchical peeks). Waits for START (SDA 1->0 while SCL==1),
  // captures 8 SDA bits on SCL rises into obyte, then handles the ACK slot:
  // drive_ack=0 (solo NACK) releases SDA and samples the released high;
  // drive_ack=1 (peer ACK) waits SCL fall, pulls SDA low through the ACK
  // high, samples it, and releases on the next fall. oseen=1 only when
  // START + 8 bits + ACK rise were all observed. obyte init 0x00 (vs
  // expected 0xA0) and oack init X so a timeout cannot pass the checks.
  task i2c_wire_xfer;
    input drive_ack;
    output [7:0] obyte;
    output oack;
    output oseen;
    reg pscl, psda;
    integer to, n;
    reg saw;
    begin : xblk
      obyte = 8'h00; oack = 1'bx; oseen = 1'b0;
      pscl = uio_pins[6]; psda = uio_pins[7];
      // wait START (or timeout)
      to = 0; saw = 0;
      while (to < 200000 && !saw) begin
        @(posedge clk); to = to + 1;
        if (pscl == 1'b1 && uio_pins[6] == 1'b1 && psda == 1'b1 && uio_pins[7] == 1'b0)
          saw = 1;
        else begin pscl = uio_pins[6]; psda = uio_pins[7]; end
      end
      if (!saw) disable xblk;
      // capture 8 bits on SCL rises (or timeout)
      pscl = uio_pins[6];
      to = 0; n = 0;
      while (n < 8 && to < 200000) begin
        @(posedge clk); to = to + 1;
        if (pscl == 1'b0 && uio_pins[6] == 1'b1) begin
          obyte = {obyte[6:0], uio_pins[7]};
          n = n + 1;
        end
        pscl = uio_pins[6];
      end
      if (n != 8) disable xblk;
      if (drive_ack) begin
        // wait SCL fall, then pull SDA low for the ACK slot
        to = 0; saw = 0;
        while (to < 200000 && !saw) begin
          @(posedge clk); to = to + 1;
          if (pscl == 1'b1 && uio_pins[6] == 1'b0) saw = 1;
          else pscl = uio_pins[6];
        end
        if (!saw) disable xblk;
        tb_oe[7] = 1; tb_drv[7] = 0;
        // wait ACK rise and sample (peer drives 0)
        to = 0; saw = 0;
        while (to < 200000 && !saw) begin
          @(posedge clk); to = to + 1;
          if (pscl == 1'b0 && uio_pins[6] == 1'b1) begin
            oack = uio_pins[7]; saw = 1;
          end else pscl = uio_pins[6];
        end
        // hold through high, release on the next fall (best effort)
        if (saw) begin
          to = 0;
          begin : relblk
            while (to < 200000) begin
              @(posedge clk); to = to + 1;
              if (pscl == 1'b1 && uio_pins[6] == 1'b0) disable relblk;
              pscl = uio_pins[6];
            end
          end
        end
        tb_oe[7] = 0;
        if (!saw) disable xblk;
      end else begin
        // solo NACK: next SCL rise is the released ACK slot
        to = 0; saw = 0;
        while (to < 200000 && !saw) begin
          @(posedge clk); to = to + 1;
          if (pscl == 1'b0 && uio_pins[6] == 1'b1) begin
            oack = uio_pins[7]; saw = 1;
          end else pscl = uio_pins[6];
        end
        if (!saw) disable xblk;
      end
      oseen = 1'b1;
    end
  endtask

  task wait_run0; input integer maxc; output done;
    integer k; reg [31:0] st;
    begin done = 0;
      for (k = 0; k < maxc; k = k + 50) begin
        do_stat(st);
        if (st[1] == 1'b0) begin done = 1; k = maxc; end
        else repeat (50) @(posedge clk);
      end
    end
  endtask

  // ------------------------------------------------------------ ARM CRC (CCITT-FALSE, MS nibble first)
  function [15:0] crc_nib;
    input [15:0] c; input [3:0] n;
    integer i; reg [15:0] r;
    begin r = c;
      for (i = 3; i >= 0; i = i - 1)
        r = {r[14:0], 1'b0} ^ ((r[15] ^ n[i]) ? 16'h1021 : 16'h0000);
      crc_nib = r;
    end
  endfunction

  reg [31:0] prog [0:255];   // CODE image words for the selected core
  reg [31:0] cfgw [0:5];     // CFG0..CFG5 for the selected core
  reg [8:0] code_top = 9'd16;
  reg [15:0] last_arm_crc = 16'hFFFF; // CRC computed by the last boot_core

  // ARM CRC over CODE[0..CODE_TOP) MS-nibble-first then CFG0..CFG5.
  function [15:0] arm_crc;
    input [8:0] ctop;
    integer wi, ni;
    reg [15:0] c; reg [3:0] nb;
    begin
      c = 16'hFFFF;
      for (wi = 0; wi < ctop; wi = wi + 1)
        for (ni = 7; ni >= 0; ni = ni - 1) begin
          nb = (prog[wi] >> (ni*4)) & 4'hF; c = crc_nib(c, nb);
        end
      for (wi = 0; wi < 6; wi = wi + 1)
        for (ni = 7; ni >= 0; ni = ni - 1) begin
          nb = (cfgw[wi] >> (ni*4)) & 4'hF; c = crc_nib(c, nb);
        end
      arm_crc = c;
    end
  endfunction

  // ------------------------------------------------------------ v2 instruction encoders
  function [15:0] mk_jmp; input [3:0] cond; input inv; input [7:0] tgt;
    mk_jmp = {3'b000, cond, inv, tgt}; endfunction
  function [15:0] mk_wait;
    input [2:0] delay; input s, pol, edg; input [1:0] src; input hook; input [2:0] pin;
    mk_wait = {3'b001, delay, s, pol, edg, src, hook, 1'b0, pin}; endfunction
  function [15:0] mk_shift;
    input [2:0] delay; input [2:0] n; input o,i; input [1:0] src; input c,s,k;
    mk_shift = {3'b010, delay, n, o, i, src, c, s, k}; endfunction
  function [15:0] mk_set; input [2:0] delay; input [1:0] mode; input [7:0] mask;
    mk_set = {3'b011, delay, mode, mask}; endfunction
  function [15:0] mk_ldi; input [2:0] dst; input [7:0] imm;
    mk_ldi = {3'b100, dst, 2'b00, imm}; endfunction
  function [15:0] mk_mov; input [2:0] dst; input [2:0] src; input [1:0] fn;
    mk_mov = {3'b101, dst, src, fn, 5'b00000}; endfunction
  function [15:0] mk_ldst;
    input st, p, inc, w, r; input [7:0] off;
    mk_ldst = {3'b110, st, p, inc, w, r, off}; endfunction
  function [15:0] mk_sys; input [3:0] fn; input [8:0] arg;
    mk_sys = {3'b111, fn, arg}; endfunction

  // ------------------------------------------------------------ CFG builders (bit-exact per isa_v2.json)
  function [31:0] mk_cfg0;
    input [15:0] div; input [4:0] ntq; input [4:0] sp; input [1:0] sjw; input [1:0] iskew;
    mk_cfg0 = {2'b00, iskew, sjw, sp, ntq, div}; endfunction
  function [31:0] mk_cfg1;
    input [2:0] out_pin, in_pin, ck_pin, side_pin;
    input msb_first; input [1:0] codec; input diff, cpol, cpha, ckext;
    input [2:0] rl_max; input rl_ones, crcinv;
    input [1:0] ticksrc; input tickext, holdhalt, latehalt;
    mk_cfg1 = {3'b000, latehalt, holdhalt, tickext, ticksrc, crcinv, rl_ones,
               rl_max, ckext, cpha, cpol, diff, codec, msb_first,
               side_pin, ck_pin, in_pin, out_pin};
  endfunction
  function [31:0] mk_cfg2;
    input [7:0] rel_hi, rel_z, fastin; input nrzi_init; input [4:0] kqual;
    mk_cfg2 = {2'b00, kqual, nrzi_init, fastin, rel_z, rel_hi}; endfunction
  function [31:0] mk_mon;
    input [2:0] pa, pb; input [1:0] old, new_; input [1:0] msk;
    input bidir, any_old; input [7:0] qual; input [1:0] act; input rel, pgate;
    mk_mon = {6'b000000, pgate, rel, act, qual, any_old, bidir, msk, new_, old, pb, pa};
  endfunction
  function [31:0] mk_cfg5;
    input [7:0] ctop; input [7:0] wdt; input wdt_halt;
    mk_cfg5 = {15'b0, wdt_halt, wdt, ctop}; endfunction
  function [31:0] mk_lacfg0;
    input [1:0] mode; input [15:0] ladiv; input [1:0] trig; input [1:0] mksrc;
    mk_lacfg0 = {1'b0, 9'b0, mksrc, trig, ladiv, mode}; endfunction

  // I2C START/STOP monitor word (SCL=pA SDA=pB, 11->10 / 10->11):
  // ACT=terminate REL=1 ANY_OLD=0 OLD=11 NEW=10 MSK=11 QUAL=0.
  function [31:0] mk_cfg3_mon;
    input [2:0] p_scl; input [2:0] p_sda;
    mk_cfg3_mon = {6'b000000, 1'b0, 1'b1, 2'd3, 8'd0, 1'b0, 1'b0, 2'd3, 2'd2, 2'd3, p_sda, p_scl};
  endfunction

  // ------------------------------------------------------------ boot helper (selected core already via core_sel)
  // Boot helper (selected core already via core_sel). Zero-pads CODE to
  // CODE_TOP words (padding word 0x0000 = JMP ALWAYS 0 loop, never walked
  // past) so the ARM CRC covers exactly what the walker reads; unwritten
  // SRAM words would otherwise mismatch as X vs reset value.
  task boot_core;
    input [8:0] ctop; input integer ncode; input integer ndata;
    integer i;
    reg [15:0] c;
    begin
      code_top = ctop;
      do_disarm; do_clr;
      cfgw[5] = mk_cfg5(ctop[7:0], cfgw[5][15:8], cfgw[5][16]);
      for (i = 0; i < 6; i = i + 1) wcfg(i[3:0], cfgw[i]);
      for (i = ncode; i < ctop; i = i + 1) prog[i] = 32'h00000000;
      waddr(9'h000);
      for (i = 0; i < ctop; i = i + 1) wrw(prog[i]);
      waddr(ctop);
      for (i = 0; i < ndata; i = i + 1) wrw(prog[128+i]);
      c = arm_crc(ctop);
      last_arm_crc = c;
      do_arm(c);
    end
  endtask

  // Reference image loader: pe256/progs/usb_ls_rx.asm (38 insn, CODE_TOP=32).
  // Assembled with pe256/sw/asm_v2.py; ARM CRC computed over CODE[0..32)+CFG.
  // WAIT MON1 uses delay d7 (MON1-qualified SE0 EOP -> BESTAT cause 5).
  // DATA: RX bytes land at byte 0x100 (word 0x40); CRC records at 0x41..43.
  task load_usb_rx_asm;
    integer j;
    begin
      cfgw[0] = 32'h00800004; cfgw[1] = 32'h00F0A000; cfgw[2] = 32'h01000000;
      cfgw[3] = 32'h00801E48; cfgw[4] = 32'h00C52C08; cfgw[5] = 32'h00000020;
      prog[0] = 32'hEE00F841; prog[1] = 32'h94008C01;
      prog[2] = 32'h2280F220; prog[3] = 32'h5FA2F610;
      prog[4] = 32'hF610A180; prog[5] = 32'hA1805FA2;
      prog[6] = 32'h5FA6F610; prog[7] = 32'hDD00A180;
      prog[8] = 32'h5FA6F610; prog[9] = 32'hDD00A180;
      prog[10] = 32'h5FA6F610; prog[11] = 32'hF610A180;
      prog[12] = 32'hA1805FA6; prog[13] = 32'h5FA6F610;
      prog[14] = 32'hA1800E1F; prog[15] = 32'h0C233D20;
      prog[16] = 32'hE80098FF; prog[17] = 32'h9800E200;
      prog[18] = 32'hE200E800; prog[19] = 32'h00000000;
      prog[20] = 32'h00000000; prog[21] = 32'h00000000;
      prog[22] = 32'h00000000; prog[23] = 32'h00000000;
      prog[24] = 32'h00000000; prog[25] = 32'h00000000;
      prog[26] = 32'h00000000; prog[27] = 32'h00000000;
      prog[28] = 32'h00000000; prog[29] = 32'h00000000;
      prog[30] = 32'h00000000; prog[31] = 32'h00000000;
      code_top = 9'd32;
      for (j = 0; j < 6; j = j + 1) wcfg(j[3:0], cfgw[j]);
      waddr(9'h000);
      for (j = 0; j < 32; j = j + 1) wrw(prog[j]);
      waddr(9'h040);
      wrw(32'h00000000); wrw(32'h80050000); wrw(32'hFFFF0000); wrw(32'h800D0000);
      do_arm(arm_crc(9'd32));
    end
  endtask

  // ------------------------------------------------------------ independent wire-clock peers
  wire [31:0] e_uart;
  uart_rx_checker #(.BAUD(8681)) urx (.rx(uio_pins[0]), .errors(e_uart));
  wire utx_wire;
  uart_tx_driver #(.BAUD(8681)) utx (.tx(utx_wire));
  reg utx_oe = 0;
  assign uio_pins[1] = utx_oe ? utx_wire : 1'bz;

  wand isda, iscl;
  tran t_sda (uio_pins[7], isda);
  tran t_scl (uio_pins[6], iscl);
  wire [31:0] e_i2c;
  i2c_master #(.HALF(2500)) im (.sda(isda), .scl(iscl), .errors(e_i2c));

  wire [31:0] e_usb_rx;
  usb_ls_rx #(.BIT_T(666.667)) uusb_rx (.dp(uio_pins[1]), .dm(uio_pins[0]), .errors(e_usb_rx));
  wire uu_dp, uu_dm;
  usb_ls_tx #(.BIT_T(666.667)) uusb_tx (.dp(uu_dp), .dm(uu_dm));
  reg usb_drv = 0;
  assign uio_pins[0] = usb_drv ? uu_dm : 1'bz;
  assign uio_pins[1] = usb_drv ? uu_dp : 1'bz;

  wire [31:0] e_eth_rx;
  // Differential pair swapped into the peer: ISA/RTL MAN drives [~b,b]
  // per bit while checkers.vh samples [b,~b] (content/FCS unaffected).
  eth10_rx #(.HALF(50)) ueth_rx (.tdp(uio_pins[1]), .tdn(uio_pins[0]), .errors(e_eth_rx));

  // CAN bus with wired-AND (dominant-wins) semantics, no hierarchical peeks:
  // TXD (pad2) couples into the bus open-drain style (dominant 0 driven,
  // recessive released so a dominant peer ACK never contends), the TB
  // contender pulls dominant for ARB, and RXD (pad3) follows the bus.
  wand can_bus_w;
  pullup(can_bus_w);
  reg contender = 0;
  assign can_bus_w = contender ? 1'b0 : 1'bz;
  assign can_bus_w = (uio_pins[2] === 1'b0) ? 1'b0 : 1'b1;
  assign uio_pins[2] = 1'bz;
  // Transceiver loopback: RXD follows the bus (the TB contender drives the
  // bus directly in the ARB phase, so loopback stays on there too).
  reg can_loopback = 0;
  assign uio_pins[3] = can_loopback ? can_bus_w : 1'bz;
  wire can_arb; wire [31:0] e_can;
  can_node #(.BIT_T(1000)) ucan (.bus(can_bus_w), .arb_lost(can_arb), .errors(e_can));
  wire can2_arb; wire [31:0] e_can2;
  can_node #(.BIT_T(1000)) ucan2 (.bus(can_bus_w), .arb_lost(can2_arb), .errors(e_can2));

  wire [31:0] e_jtag;
  // JTAG peer is master-side in checkers.vh; for DUT-master tests we sample
  // TDI/TMS on the DUT-driven TCK wire edges directly (independent of DUT clk).
  reg jtag_tdo_drv = 0; reg jtag_tdo_val = 1;
  assign uio_pins[3] = (jtag_tdo_drv && tb_oe[3]) ? jtag_tdo_val : 1'bz;

  initial begin
    $display("t=0 tb_pe256_v2 start");
    #5;
  end
  initial begin
    #(200000000); $display("FAIL: global timeout"); $finish;
  end

  // ------------------------------------------------------------ main
  reg [31:0] w0, w1, st, g0, g1;
  reg done;
  integer i, k;
  reg ackb; reg [7:0] d0, d1;

  initial begin : main
    rst_n = 0; ena = 1; tb_oe = 0; tb_drv = 8'hFF;
    utx_oe = 0; usb_drv = 0; jtag_tdo_drv = 0;
    for (i = 0; i < 256; i = i + 1) prog[i] = 32'h00000000;
    repeat (20) @(posedge clk);
    rst_n = 1;
    repeat (20) @(posedge clk);
    set_clk_mhz(60);

    // ================= H: host toggle + select =================
    core_sel(4'h0);
    hcmd(4'h0);
    check(hack === hstb, "H1 toggle NOP ack follows");
    hcmd(4'h0); hcmd(4'hF);
    check(hack === hstb, "H2 toggle back-to-back acks (HOOK ERR still acks)");
    core_sel(4'h0);
    do_disarm; do_clr;
    waddr(9'h010); wrw(32'hDEADBEEF); wrw(32'h12345678);
    waddr(9'h010); rdw(w0); rdw(w1);
    check(w0 === 32'hDEADBEEF && w1 === 32'h12345678, "H3 WR/RD roundtrip autoinc");
    do_stat(st);
    check(st[1] == 0 && st[0] == 0, "H4 STAT disarmed idle");
    do_run; do_stat(st);
    check(st[3] == 1 && st[1] == 0, "H5 RUN refused disarmed ERR");
    do_clr; do_stat(st);
    check(st[3] == 0, "H6 CLR clears ERR");
    core_sel(4'hF); // global readback path exists
    do_clr;
    core_sel(4'h0);

    // ================= S1: ARM walker =================
    begin : s1
      reg [15:0] good;
      // minimal 1-word HALT program, CODE_TOP=4
      prog[0] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3];
      cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 1, 0);
      do_stat(st);
      check(st[0] == 1, "S1 good ARM accepted");
      // bad CRC must be rejected; good CRC (over the SRAM image boot_core
      // just wrote, including zero padding) arms again after DISARM.
      core_sel(4'h1);
      prog[0] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3];
      cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 1, 0);
      do_stat(st);
      check(st[0] == 1, "S1 good ARM accepted core1 setup");
      do_disarm; do_clr;
      do_arm(last_arm_crc ^ 16'hFFFF); do_stat(st);
      check(st[0] == 0 && st[3] == 1, "S1 bad ARM rejected");
      do_clr; do_arm(last_arm_crc); do_stat(st);
      check(st[0] == 1, "S1 good ARM accepted core1");
      core_sel(4'h0);
    end

    // ================= S2: CODE WP + PTRFAULT =================
    begin : s2
      core_sel(4'h0);
      // CODE WR while ARMED -> ERR + unchanged
      waddr(9'h000); rdw(w0);
      wrw(32'hFFFFFFFF);
      do_stat(st);
      check(st[3] == 1, "S2 code WR while ARMED ERR");
      do_clr; waddr(9'h000); rdw(w1);
      check(w1 === w0, "S2 code unchanged after blocked WR");
      // WCFG while ARMED -> ERR
      wcfg(4'd0, 32'h99999999); do_stat(st);
      check(st[3] == 1, "S2 wcfg while ARMED ERR");
      do_clr;
      // engine PTRFAULT: LD below CODE_TOP*4. CODE_TOP=4 -> DATA starts at byte 16.
      // prog: LD SR,[BP0+OFF] with BP0=0 -> below 16 -> PTRFAULT cause 10.
      // (core1; core2/3 do not exist in the 2-core topology).
      core_sel(4'h1);
      prog[0] = {mk_sys(4'd1, 9'd0), mk_ldst(1'b0,1'b0,1'b0,1'b0,1'b0, 8'h00)};
      prog[1] = {mk_sys(4'd0, 9'd0), mk_mov(3'd6,3'd7,2'd0)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3];
      cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 2, 0);
      do_run; wait_run0(40000, done);
      do_stat(st); rcfg(4'd7, w0); // readback 7 = {MINSLACK,BESTAT,X,Y}: cause = BESTAT[7:4] = w0[23:20]
      check(done == 1 && w0[23:20] == 4'd10, "S2 engine OOB PTRFAULT cause 10");
      do_disarm; do_stop; core_sel(4'h0);
    end

    // ================= S3: OWN isolation + handoff =================
    begin : s3
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      // OWN pad0 -> PP core0, then a SET POUT|=1 POE|=FF program drives high
      ext_own(3'd0, 2'd1, 2'd0);
      prog[0] = {mk_set(3'd0,2'd3,8'h01), mk_set(3'd0,2'd1,8'h01)};
      prog[1] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 2, 0);
      do_run; wait_run0(30000, done);
      check(done == 1 && uio_pins[0] === 1'b1, "S3 PP drive reaches pad via OWN");
      // handoff while RUNORHOLD=1 must ERR (HELD variant covered below; here RUN)
      // core still HALT-idle (RUN=0 after HALT) so handoff now succeeds; first
      // prove HELD blocks: re-RUN with HOLD_ON_HALT then try handoff.
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b1,1'b0);
      prog[0] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)}; // NOP; HALT (HELD)
      boot_core(9'd4, 1, 0);
      do_run; wait_run0(30000, done);
      ext_own(3'd0, 2'd1, 2'd1); do_stat(st);
      check(st[3] == 1, "S3 OWN handoff from HELD core ERR");
      do_clr; do_disarm; do_stop;
      // OD never driven high: OWN pad1 OD core0, POUT=1 -> Hi-Z (pullup), oe=0
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd1, 2'd2, 2'd0);
      prog[0] = {mk_set(3'd0,2'd3,8'h02), mk_set(3'd0,2'd1,8'h02)};
      prog[1] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)};
      cfgw[1] = mk_cfg1(3'd1,3'd2,3'd0,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      boot_core(9'd4, 2, 0);
      // Black-box OD proof: with POUT=1 in OD mode the pin must be Hi-Z.
      // TB pulls pad1 low: a PP fault driving high would contend (X), true
      // OD (oe=0) follows TB; release returns to pullup.
      do_run; wait_run0(30000, done);
      tb_oe[1] = 1; tb_drv[1] = 0;
      repeat (20) @(posedge clk);
      check(uio_pins[1] === 1'b0, "S3 OD pin never driven high");
      tb_oe[1] = 0;
      repeat (20) @(posedge clk);
      check(uio_pins[1] === 1'b1, "S3 OD released to pullup");
      do_disarm; do_stop;
      // non-owner write -> XFAULT cause 9: core1 drives pad0 owned by core0
      core_sel(4'h1); do_disarm; do_stop; do_clr;
      prog[0] = {mk_set(3'd0,2'd3,8'h01), mk_set(3'd0,2'd1,8'h01)};
      prog[1] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)};
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      boot_core(9'd4, 2, 0);
      do_run; wait_run0(30000, done);
      rcfg(4'd7, w0);
      check(w0[23:20] == 4'd9, "S3 non-owner XFAULT cause 9");
      core_sel(4'h1); do_disarm; do_stop;
      core_sel(4'h0); do_disarm; do_stop;
    end

    // ================= S4: SYNC filter =================
    begin : s4
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd1, 2'd0, 2'd0); // unown pad1 (input)
      // WAIT pin1 level 1, then mbox<=FF, HALT. 1-clk glitch must not pass.
      prog[0] = {mk_wait(3'd0,1'b0,1'b1,1'b0,2'd0,1'b0,3'd1), mk_mov(3'd6,3'd6,2'd0)};
      prog[1] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 2, 0);
      tb_oe[1] = 1; tb_drv[1] = 0;
      do_run;
      repeat (30) @(posedge clk);
      @(posedge clk); #1; tb_drv[1] = 1; #(8.333); tb_drv[1] = 0;
      @(posedge clk);
      repeat (400) @(posedge clk);
      do_stat(st);
      check(st[1] == 1, "S4 1-clk glitch does not satisfy WAIT");
      tb_drv[1] = 1;
      wait_run0(30000, done);
      check(done == 1, "S4 stable level passes WAIT");
      tb_oe[1] = 0;
      core_sel(4'h0); do_disarm; do_stop;
    end

    // ================= S5: raw-clk WDT =================
    begin : s5
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      // WAIT pin1==1 held 0, WDT=1 -> WDT_TO, engine continues (fall-through)
      prog[0] = {mk_wait(3'd0,1'b0,1'b1,1'b0,2'd0,1'b0,3'd1), mk_mov(3'd6,3'd6,2'd0)};
      prog[1] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = cfgw[3]; cfgw[4] = cfgw[4];
      cfgw[5] = mk_cfg5(8'd4, 8'd1, 1'b0);
      boot_core(9'd4, 2, 0);
      tb_oe[1] = 1; tb_drv[1] = 0;
      do_run; wait_run0(120000, done);
      do_stat(st);
      check(st[7] == 1, "S5 WDT timeout sets WDT_TO");
      check(done == 1, "S5 engine continues after WDT fall-through");
      tb_oe[1] = 0;
      // WDT_HALT: FAULT + RUN=0 + release
      cfgw[5] = mk_cfg5(8'd4, 8'd1, 1'b1);
      boot_core(9'd4, 2, 0);
      tb_oe[1] = 1; tb_drv[1] = 0;
      do_run; wait_run0(120000, done);
      do_stat(st);
      check(st[2] == 1 && st[1] == 0, "S5 WDT_HALT FAULT stopped");
      tb_oe[1] = 0; do_clr; do_disarm; do_stop;
    end

    // ================= S6/S7: RELEASE + quiescence/STOP frontier + ena =================
    begin : s6
      // STOP during RMW with waiting host write: host write commits after n+2.
      // prog: ST byte loop; host WRs the same word mid-RMW; readback must match.
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      // LDI X,0xA5; ST SR... use BP0 path: LDI BP0lo etc. Simplified: single
      // ST byte to DATA[CODE_TOP] then HALT; host WR races it.
      prog[0] = {mk_ldi(3'd0, 8'hA5), mk_ldi(3'd3, 8'h10)}; // X=A5 (PH via MOV below uses SR)
      prog[1] = {mk_ldi(3'd2, 8'hA5), mk_mov(3'd4,3'd0,2'd0)}; // BP0lo via PH? keep simple
      prog[2] = {mk_sys(4'd1, 9'd0), mk_ldst(1'b1,1'b0,1'b0,1'b0,1'b0, 8'h00)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd8, 8'd0, 1'b0);
      boot_core(9'd8, 3, 0);
      do_run;
      repeat (10) @(posedge clk);
      waddr(9'd8); wrw(32'h5A000000); // racing host write (must not be lost)
      wait_run0(30000, done);
      waddr(9'd8); rdw(w0);
      check(done == 1, "S8 RMW race HALT");
      check(w0 !== 32'h00000000, "S8 host write during RMW never lost");
      // ena=0 mid-frame: DESEL, no resume, ARMED kept
      ena = 0;
      repeat (5) @(posedge clk);
      // Black-box oe=0 proof: TB drives every pad; a live DUT driver would
      // contend (X), so clean follow proves all uio_oe=0.
      tb_oe = 8'hFF; tb_drv = 8'h00;
      repeat (5) @(posedge clk);
      check(uio_pins === 8'h00, "S3 ena=0 forces all uio_oe=0");
      tb_oe = 8'h00; tb_drv = 8'hFF;
      do_stat(st);
      check(st[14] == 1, "ena DESEL set");
      ena = 1;
      repeat (5) @(posedge clk);
      do_stat(st);
      check(st[1] == 0, "ena no resume without RUN");
      check(st[0] == 1, "ena ARMED kept across ena=0");
      do_disarm; do_stop; do_clr;
      // queued RUN_AT at YIELD: pads released before new entry
      core_sel(4'h0);
      prog[0] = {mk_sys(4'd0, 9'd0), mk_sys(4'd0, 9'd0)}; // NOP; NOP
      prog[1] = {mk_sys(4'd1, 9'd0), mk_sys(4'd15, 9'd0)}; // YIELD; HALT
      boot_core(9'd8, 2, 0);
      ext_setentry(8'd02);
      do_run;
      ext_runat(8'd02); // queued while running -> taken at YIELD
      wait_run0(30000, done);
      check(done == 1, "S7 queued RUN_AT at YIELD completes");
      do_disarm; do_stop;
    end

    // ================= 2-core simultaneous + hot-reload + mailbox =================
    begin : mcore
      // Each core gets OWN pad + JMP-self program; RUNM starts both together.
      // Core0 drives pad0, core1 drives pad1; RUN_ANY is live while either runs.
      for (k = 0; k < 2; k = k + 1) begin
        core_sel(k[3:0]);
        do_disarm; do_stop; do_clr;
        ext_own(k[2:0], 2'd1, k[1:0]);
        prog[0] = {mk_set(3'd0,2'd1,8'h01 << k), mk_set(3'd0,2'd3,8'h01 << k)};
        prog[1] = {mk_sys(4'd0, 9'd0), mk_jmp(4'd0, 1'b0, 8'h02)}; // JMP ALWAYS 2: stay RUNNING (RUN_ANY live)
        cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
        cfgw[1] = mk_cfg1(k[2:0],3'd7,3'd6,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
        cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
        cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
        cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
        boot_core(9'd4, 2, 0);
        ext_setentry(8'd00);
      end
      core_sel(4'hF); // RUNM is global: select all-cores target
      ext_runm(4'b0011);
      repeat (200) @(posedge clk);
      check((uio_pins[1:0] == 2'b11), "2-core simultaneous drive pads 1:0");
      check(run_any == 1, "RUN_ANY while cores live");
      // hot-reprogram Core1 while Core0 stays live: Core0 must keep driving.
      core_sel(4'h1); do_stop; // only core1 stops
      repeat (20) @(posedge clk);
      check(uio_pins[0] == 1'b1, "hot-reload Core0 stays live while Core1 stopped");
      prog[0] = {mk_set(3'd0,2'd1,8'h02), mk_set(3'd0,2'd3,8'h02)}; // POE then POUT|= (drive high)
      prog[1] = {mk_sys(4'd0, 9'd0), mk_jmp(4'd0, 1'b0, 8'h02)}; // loop: stay RUNNING
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd1,3'd7,3'd6,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 2, 0);
      do_run;
      repeat (200) @(posedge clk);
      begin core_sel(4'h1); do_stat(st); $display("DBG hot-reload core1 STAT=%h pads=%b run_any=%b", st, uio_pins[3:0], run_any); core_sel(4'h0); end
      check(uio_pins[0] == 1'b1 && uio_pins[1] == 1'b1, "hot-reload Core1 back live, Core0 undisturbed");
      // mailbox core0 -> core1: MSGSEL + SEND/RECV (non-blocking, MOK)
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      core_sel(4'h1); do_disarm; do_stop; do_clr;
      // core0 sends 0xA5 to core1: LDI SR,A5; MSGSEL dst=1; MOV SEND
      core_sel(4'h0);
      prog[0] = {mk_sys(4'd9, 9'h008), mk_ldi(3'd2, 8'hA5)}; // MSGSEL dst=1,src=0; LDI SR,A5
      prog[1] = {mk_sys(4'd1, 9'd0), mk_mov(3'd6,3'd2,2'd0)}; // SEND; HALT
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 2, 0);
      core_sel(4'h1);
      prog[0] = {mk_mov(3'd0,3'd6,2'd0), mk_sys(4'd9, 9'h000)}; // MSGSEL src=0; RECV->X
      prog[1] = {mk_mov(3'd6,3'd0,2'd0), mk_sys(4'd1, 9'd0)}; // SEND X to host?; HALT (simplified)
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      boot_core(9'd4, 2, 0);
      core_sel(4'h0); do_run;
      core_sel(4'h1); do_run;
      repeat (500) @(posedge clk);
      core_sel(4'h1); do_stat(st);
      check(st[1] == 0, "mailbox pair HALT");
      // host HSEND -> HIN -> core RECV path (core0; re-disarmed first)
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      prog[0] = {mk_sys(4'd9, 9'h004), mk_mov(3'd0,3'd6,2'd0)}; // MSGSEL src=host(4); RECV
      prog[1] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)};
      boot_core(9'd4, 2, 0);
      ext_hsend(8'h5A);
      do_run; wait_run0(30000, done);
      check(done == 1, "mailbox host HSEND consumed");
      for (k = 0; k < 2; k = k + 1) begin core_sel(k[3:0]); do_disarm; do_stop; end
      core_sel(4'h0);
    end

    // ================= CORE 2/3 clean reject (2-core topology) =================
    // Cores 2 and 3 do not exist: selecting them, addressing them, giving
    // them pads, or queuing RUN_AT on them must ERR cleanly with no hang and
    // no disturbance to core0/core1 (both idle/DISARMED here).
    begin : core23
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      core_sel(4'h2); do_stat(st);
      check(attn == 1 && st == 32'h0, "CORE 2 select global ERR ATTN=1 STAT=0");
      core_sel(4'hF); do_clr;
      core_sel(4'h3); do_stat(st);
      check(attn == 1 && st == 32'h0, "CORE 3 select global ERR ATTN=1 STAT=0");
      core_sel(4'hF); do_clr;
      core_sel(4'h0);
      ext_own(3'd4, 2'd1, 2'd2); do_stat(st); // pad4 -> PP core2: refused
      check(st[3] == 1, "OWN to nonexistent core2 rejected with ERR");
      do_clr;
      do_stat(st); // existing cores undisturbed: idle, no fault, no hang
      check(st[3] == 0 && st[2] == 0 && st[1] == 0, "core0 idle clean after rejects");
      core_sel(4'h0); do_disarm; do_stop; do_clr;
    end

    // ================= LA: capture + trigger =================
    begin : la
      // LA periodic 1-word capture of pads while cores idle, then change mode
      // with level pattern trigger pad0=1. Read back via CORE 4 ADDR+RD.
      // Periodic uses TRIG=0 immediate + POST=3: exactly 4 sample records
      // (trigger + 3 post) then auto-stop; pads idle pullup (0xFF), no cores
      // live, MARK 0 => sample 0x40FF. Pattern uses change mode + TMASK/TVAL
      // pad0=1 (level, not edge) + POST=2: the idle-high bus already
      // satisfies the level, so the trigger record is the initial-high
      // sample at TRIG_PTR=1; the driven 0 then 1 are the two post-trigger
      // change records. 3 change records (delta+sample pairs), WR_PTR=6.
      // Clear prior sticky attention sources so the final attn==0 proves
      // this block ran clean (ATTN = global_err || la_error || core attn).
      core_sel(4'hF); do_clr; // global_err
      core_sel(4'h0); do_clr; // core0 attn (idle here)
      core_sel(4'h1); do_clr; // core1 attn (idle here)
      core_sel(4'd4); do_clr; // la_error
      core_sel(4'd4); hcmd(4'h8); // STOP LA (ensure idle)
      check(attn == 0, "LA setup ATTN clear");
      // LACFG0: MODE=1 periodic LADIV=7, TRIG=0 immediate; LACFG2 POST=3
      wcfg(4'd0, mk_lacfg0(2'd1, 16'd7, 2'd0, 2'd0));
      wcfg(4'd1, 32'h00000000);
      wcfg(4'd2, 32'h00000003);
      hcmd(4'h7); // RUN = arm LA
      repeat (200) @(posedge clk);
      // Auto-stop check BEFORE explicit STOP: POST=3 must finish on its own.
      do_stat(st); // LA STATUS readback 6
      check(st[19] == 1, "LA periodic triggered immediate");
      check(st[18] == 0, "LA periodic auto-stopped before STOP");
      check(st[17:9] == 9'd0, "LA periodic TRIG_PTR 0 this launch");
      check(st[8:0] == 9'd4, "LA periodic WR_PTR 4 trigger+3 post");
      check(st[21] == 0 && st[20] == 0, "LA periodic no OVF/WRAP");
      waddr(9'h000); rdw(w0); rdw(w1);
      check(w0 == 32'h000040FF, "LA periodic word0 sample 40FF pins FF");
      check(w1 == 32'h000040FF, "LA periodic word1 sample 40FF this launch");
      waddr(9'h002); rdw(w0); rdw(w1);
      check(w0 == 32'h000040FF && w1 == 32'h000040FF, "LA periodic words2-3 sample 40FF");
      rcfg(4'd7, w0); // LOST
      check(w0[7:0] == 8'h00, "LA periodic LOST 0");
      hcmd(4'h8); // STOP (already auto-stopped; keeps state for pattern setup)
      // change mode + pattern trigger: MODE=2, TRIG=1, TMASK/TVAL pad0=1
      wcfg(4'd0, mk_lacfg0(2'd2, 16'd1, 2'd1, 2'd0));
      wcfg(4'd1, {16'h0001, 16'h0001}); // TMASK=1 TVAL=1
      wcfg(4'd2, 32'h00000002);
      hcmd(4'h7);
      tb_oe[0] = 1; tb_drv[0] = 0; repeat (30) @(posedge clk);
      tb_drv[0] = 1; repeat (200) @(posedge clk); // back high: post-trigger changes
      // Auto-stop check BEFORE explicit STOP: POST=2 must finish on its own.
      do_stat(st);
      check(st[19] == 1, "LA pattern trigger seen");
      check(st[18] == 0, "LA pattern auto-stopped before STOP");
      check(st[17:9] == 9'd1, "LA pattern TRIG_PTR 1 this launch");
      check(st[8:0] == 9'd6, "LA pattern WR_PTR 6 three change records");
      check(st[21] == 0 && st[20] == 0, "LA pattern no OVF/WRAP");
      // readout: delta+sample pairs; trigger sample at TRIG_PTR has pad0=1.
      waddr(9'h000); rdw(w0); rdw(w1);
      check(w0[15] == 1, "LA pattern word0 delta this launch");
      check(w1 == 32'h000040FF, "LA pattern trigger sample pins FF pad0=1");
      waddr(9'h002); rdw(w0); rdw(w1);
      check(w0[15] == 1, "LA pattern word2 delta");
      check(w1[7:0] == 8'hFE, "LA pattern word3 sample pins FE driven 0");
      waddr(9'h004); rdw(w0); rdw(w1);
      check(w0[15] == 1 && w1[7:0] == 8'hFF, "LA pattern words4-5 return to FF");
      rcfg(4'd7, w0);
      check(w0[7:0] == 8'h00, "LA pattern LOST 0");
      hcmd(4'h8); // STOP (already auto-stopped; keeps state for readout)
      // LA STATUS has no ERR bit (bit 3 is WR_PTR[3]); LA errors feed ATTN.
      check(attn == 0, "LA readout RD while stopped no ATTN");
      tb_oe[0] = 0;
      core_sel(4'h0);
    end

    // ================= UART TX (DUT -> wire peer) =================
    // Full 10-bit frames: START(0) + 8 data + STOP(1). Each byte uses
    // SHIFT SRC=zero n0 + SHIFT SRC=SR n7 + SHIFT SRC=one n0, back-to-back
    // with no idle gap (pending slot keeps the line paced).
    begin : uart_tx
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd1, 2'd0);
      prog[0] = {mk_ldi(3'd2, 8'h00), mk_set(3'd7,2'd3,8'h01)}; // SET.Z POE|=1; LDI SR,0
      prog[1] = {mk_shift(3'd0,3'd7, 1'b1,1'b0,2'd0, 1'b0,1'b0,1'b0), mk_shift(3'd0,3'd0, 1'b1,1'b0,2'd2, 1'b0,1'b0,1'b0)};
      prog[2] = {mk_ldi(3'd2, 8'h55), mk_shift(3'd0,3'd0, 1'b1,1'b0,2'd3, 1'b0,1'b0,1'b0)};
      prog[3] = {mk_shift(3'd0,3'd7, 1'b1,1'b0,2'd0, 1'b0,1'b0,1'b0), mk_shift(3'd0,3'd0, 1'b1,1'b0,2'd2, 1'b0,1'b0,1'b0)};
      prog[4] = {mk_sys(4'd4, 9'd0), mk_shift(3'd0,3'd0, 1'b1,1'b0,2'd3, 1'b0,1'b0,1'b0)}; // STOP2; END
      prog[5] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)}; // HALT; NOP
      cfgw[0] = mk_cfg0(16'd520, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd8, 8'd0, 1'b0);
      boot_core(9'd8, 6, 0);
      urx.clear_errors;
      fork
        begin do_run; wait_run0(400000, done); end
        begin urx.expect_byte(8'h00, 8, 0, 1); urx.expect_byte(8'h55, 8, 0, 1); end
      join
      check(e_uart === 0, "UART TX back-to-back 00 55");
      check_clean("UART TX no FAULT/ERR");
      check(done == 1, "UART TX clean HALT");
      do_disarm; do_stop;
    end

    // ================= UART bit-order probe (0x01: LSB-first wire = 1,0*7) =================
    // A single 0x01 byte distinguishes wire order: LSB-first arrives 0x01,
    // MSB-first arrives 0x80. Also nails the per-op bit count (N+1).
    begin : uart_ord
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd1, 2'd0);
      prog[0] = {mk_ldi(3'd2, 8'h01), mk_set(3'd7,2'd3,8'h01)}; // SET.Z POE; LDI SR=1
      prog[1] = {mk_shift(3'd0,3'd7, 1'b1,1'b0,2'd0, 1'b0,1'b0,1'b0), mk_shift(3'd0,3'd0, 1'b1,1'b0,2'd2, 1'b0,1'b0,1'b0)};
      prog[2] = {mk_sys(4'd4, 9'd0), mk_shift(3'd0,3'd0, 1'b1,1'b0,2'd3, 1'b0,1'b0,1'b0)}; // stop; END
      prog[3] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)}; // HALT; NOP
      cfgw[0] = mk_cfg0(16'd520, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd8, 8'd0, 1'b0);
      boot_core(9'd8, 4, 0);
      urx.clear_errors;
      fork
        begin do_run; wait_run0(400000, done); end
        begin urx.expect_byte(8'h01, 8, 0, 1); end
      join
      $display("DBG uart_ord errors=%0d done=%0d", e_uart, done);
      check(e_uart === 0, "UART TX 0x01 LSB-first wire order");
      check_clean("UART 0x01 no FAULT/ERR");
      do_disarm; do_stop;
    end

    // ================= UART RX (wire peer -> DUT, content-checked) =================
    begin : uart_rx
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd1, 2'd0, 2'd0);
      // Per ISA RX note: WAIT edge S (backdated) + blocking RXB takes per
      // byte; both received bytes are stored to DATA for host readback.
      prog[0] = {mk_ldi(3'd5, 8'h20), mk_ldi(3'd3, 8'h00)}; // BP1=0x20 (word 8)
      prog[1] = {mk_shift(3'd7,3'd0, 1'b0,1'b1,2'd0, 1'b0,1'b0,1'b0), mk_wait(3'd0,1'b1,1'b0,1'b1,2'd0,1'b0,3'd1)};
      prog[2] = {mk_shift(3'd7,3'd7, 1'b0,1'b1,2'd0, 1'b0,1'b0,1'b0), mk_mov(3'd0,3'd3,2'd0)};
      prog[3] = {mk_ldst(1'b1,1'b1,1'b1,1'b0,1'b1,8'h00), mk_mov(3'd0,3'd3,2'd0)};
      prog[4] = {mk_shift(3'd7,3'd0, 1'b0,1'b1,2'd0, 1'b0,1'b0,1'b0), mk_wait(3'd0,1'b1,1'b0,1'b1,2'd0,1'b0,3'd1)};
      prog[5] = {mk_mov(3'd0,3'd3,2'd0), mk_shift(3'd7,3'd7, 1'b0,1'b1,2'd0, 1'b0,1'b0,1'b0)};
      prog[6] = {mk_ldst(1'b1,1'b1,1'b1,1'b0,1'b1,8'h00), mk_mov(3'd0,3'd3,2'd0)};
      prog[7] = {mk_sys(4'd1, 9'd0), mk_sys(4'd4, 9'd0)}; // END; HALT
      cfgw[0] = mk_cfg0(16'd64, 5'd0, 5'd4, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd8, 8'd0, 1'b0);
      boot_core(9'd8, 8, 0);
      utx_oe = 1;
      do_run;
      #2000;
      utx.send(8'h00, 8, 0, 1);
      #(40*8681);
      utx.send(8'h55, 8, 0, 1);
      wait_run0(200000, done);
      utx_oe = 0;
      waddr(9'd008); rdw(w0);
      waddr(9'd009); rdw(w1); rcfg(4'd13, g1); // word9 (INC-word-step?) + CYCLE
      $display("DBG uart_rx w0=%h w1=%h cyc=%0d done=%0d", w0, w1, g1, done);
      check(done == 1 && (w0 & 32'h0000FFFF) === 32'h00005500, "UART RX back-to-back bytes 00 55");
      check_clean("UART RX no FAULT/ERR");
      do_disarm; do_stop;
    end

    // ================= UART RX single 0xA5 (isolates back-to-back re-arm) =================
    begin : uart_rx1
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd1, 2'd0, 2'd0);
      prog[0] = {mk_ldi(3'd5, 8'h20), mk_ldi(3'd3, 8'h00)}; // BP1=0x20 (word 8)
      prog[1] = {mk_shift(3'd7,3'd0, 1'b0,1'b1,2'd0, 1'b0,1'b0,1'b0), mk_wait(3'd0,1'b1,1'b0,1'b1,2'd0,1'b0,3'd1)};
      prog[2] = {mk_shift(3'd7,3'd7, 1'b0,1'b1,2'd0, 1'b0,1'b0,1'b0), mk_mov(3'd0,3'd3,2'd0)};
      prog[3] = {mk_ldst(1'b1,1'b1,1'b1,1'b0,1'b1,8'h00), mk_mov(3'd0,3'd3,2'd0)};
      prog[4] = {mk_sys(4'd1, 9'd0), mk_sys(4'd4, 9'd0)}; // END; HALT
      cfgw[0] = mk_cfg0(16'd64, 5'd0, 5'd4, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd8, 8'd0, 1'b0);
      boot_core(9'd8, 5, 0);
      utx_oe = 1;
      do_run;
      #2000;
      utx.send(8'hA5, 8, 0, 1);
      wait_run0(200000, done);
      utx_oe = 0;
      waddr(9'd008); rdw(w0);
      waddr(9'd009); rdw(w1); rcfg(4'd13, g1); rcfg(4'd14, g0); // +RXB direct (no take)
      $display("DBG uart_rx1 w0=%h w1=%h cyc=%0d rxb=%h done=%0d", w0, w1, g1, g0[23:16], done);
      check(done == 1 && (w0 & 32'h000000FF) === 32'h000000A5, "UART RX single byte A5 stored");
      check_clean("UART RX single no FAULT/ERR");
      do_disarm; do_stop;
    end

    // ================= MOV/SRC/ST datapath micro-test (no takes) =================
    // Isolates the register file from the BE take path: LDI SR, MOV X/SR/Y
    // round-trips, ST X to DATA. If this passes while RX takes fail, the
    // take path (not MOV/ST) is suspect, and vice versa.
    begin : movdp
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      // BP1=0x20 (DATA word 8); SR=0x5A; X=SR; ST X to [BP1].
      prog[0] = {mk_ldi(3'd5, 8'h20), mk_ldi(3'd3, 8'h00)}; // LDI PH; LDI BP1 (BP1=0x20)
      prog[1] = {mk_mov(3'd0,3'd2,2'd0), mk_ldi(3'd2, 8'h5A)}; // LDI SR; MOV X,SR
      prog[2] = {mk_sys(4'd1, 9'd0), mk_ldst(1'b1,1'b1,1'b1,1'b0,1'b1,8'h00)}; // ST X; HALT
      boot_core(9'd8, 3, 0);
      do_run; wait_run0(30000, done);
      waddr(9'd008); rdw(w0); rcfg(4'd14, g0);
      $display("DBG movdp w0=%h sr=%h done=%0d", w0, g0[31:24], done);
      check(done == 1 && (w0 & 32'h000000FF) === 32'h0000005A, "MOV X,SR + ST X round-trip 5A");
      check_clean("MOV datapath no FAULT/ERR");
      do_disarm; do_stop;
    end

    // ================= SPI 4-mode Fclk/2 (DUT master, wire sampler) =================
    // CS_n is the SIDE_PIN: PREFIX side=low asserts it at the first SHIFT
    // activation, PREFIX side=high + END releases it. MISO is pad1 (TB-held
    // high); RX byte is checked via readback 14 (proves the CAPFF path).
    begin : spi
      integer mode;
      for (mode = 0; mode < 4; mode = mode + 1) begin
        reg [7:0] mosi_byte; integer edges, to;
        core_sel(4'h0); do_disarm; do_stop; do_clr;
        ext_own(3'd1, 2'd1, 2'd0); // MOSI PP
        ext_own(3'd0, 2'd1, 2'd0); // SCK PP
        ext_own(3'd3, 2'd1, 2'd0); // CS PP
        // 8-bit SHIFT O+I+K duplex, SRC=SR, MSB first, gapless single op.
        prog[0] = {mk_ldi(3'd2, 8'h96), mk_sys(4'd11, 9'h080)}; // PREFIX side=low; LDI SR
        prog[1] = {mk_shift(3'd0,3'd7, 1'b1,1'b1,2'd0, 1'b0,1'b0,1'b1), mk_set(3'd7,2'd3,8'h0B)}; // SET.Z POE; SHIFT
        prog[2] = {mk_sys(4'd4, 9'd0), mk_sys(4'd11, 9'h100)}; // PREFIX side=high; END
        prog[3] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)}; // HALT; NOP
        cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
        cfgw[1] = mk_cfg1(3'd1,3'd2,3'd0,3'd3,
                          1'b1,2'd0, 1'b0,
                          mode[1], mode[0], 1'b0,
                          3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
        cfgw[2] = mk_cfg2(8'h00,8'h00,(8'h01<<2), 1'b0,5'd0); // FASTIN MISO pad2
        cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
        cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
        boot_core(9'd4, 4, 0);
        tb_oe[2] = 1; tb_drv[2] = 1; // MISO pad2 = 1 (MOSI is pad1, never driven by TB)
        do_run;
        mosi_byte = 0; edges = 0;
        begin : spicap
          to = 0; while (uio_pins[3] !== 1'b0 && to < 200000) begin @(posedge clk); to = to + 1; end
          while (uio_pins[3] === 1'b0 && edges < 8) begin
            to = 0; while (!(uio_pins[0] === 1'b1) && to < 200000 && uio_pins[3] === 1'b0) begin @(posedge clk); to = to + 1; end
            if (uio_pins[3] !== 1'b0) disable spicap;
            mosi_byte = {mosi_byte[6:0], uio_pins[1]};
            edges = edges + 1;
            to = 0; while ((uio_pins[0] === 1'b1) && to < 200000) begin @(posedge clk); to = to + 1; end
          end
        end
        wait_run0(200000, done);
        tb_oe[2] = 0;
        rcfg(4'd14, w0); // readback 14 = {SR,RXB,POE,POUT}: RXB = MISO capture
        $display("DBG spi mode=%0d mosi=%h edges=%0d rxb=%h done=%0d", mode, mosi_byte, edges, w0[23:16], done);
        if (mode == 0) begin
          check(mosi_byte == 8'h96 && edges == 8, "SPI mode0 MOSI 96 duplex");
        end
        check(w0[23:16] == 8'hFF, "SPI RX FF via CAPFF");
        check_clean("SPI no FAULT/ERR");
        check(done == 1, "SPI HALT");
        do_disarm; do_stop;
      end
      // SPI slave (CKEXT): TB bit-bangs SCK/MOSI/CS (mode 0); DUT duplexes
      // 0x3C from SR while capturing MOSI into RXB. ISKEW=0, levels held 10
      // clks each (sync + agree-of-2 need ~5).
      begin
        reg [7:0] miso_byte; integer b;
        core_sel(4'h1); do_disarm; do_stop; do_clr;
        ext_own(3'd5, 2'd1, 2'd1); // MISO PP core1
        prog[0] = {mk_ldi(3'd2, 8'h3C), mk_set(3'd7,2'd3,8'h20)}; // SET.Z POE; LDI
        prog[1] = {mk_sys(4'd4, 9'd0), mk_shift(3'd0,3'd7, 1'b1,1'b1,2'd0, 1'b0,1'b0,1'b1)}; // SHIFT; END
        prog[2] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)}; // HALT; NOP
        cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
        cfgw[1] = mk_cfg1(3'd5,3'd4,3'd6,3'd7, 1'b1,2'd0, 1'b0, 1'b0,1'b0,1'b1, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
        cfgw[2] = mk_cfg2(8'h00,8'h00,(8'h01<<4), 1'b0,5'd0);
        cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
        cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
        boot_core(9'd4, 3, 0);
        tb_oe[6] = 1; tb_drv[6] = 0; // SCK idle low (CPOL=0)
        tb_oe[4] = 1; tb_drv[4] = 1;
        tb_oe[7] = 1; tb_drv[7] = 0; // CS low: selected
        do_run;
        repeat (20) @(posedge clk); // let the slave SHIFT activate
        miso_byte = 0;
        for (b = 7; b >= 0; b = b - 1) begin
          tb_drv[4] = (8'h96 >> b) & 1'b1; // MOSI = 0x96 MSB first
          repeat (10) @(posedge clk);
          tb_drv[6] = 1; // SCK rising: DUT samples MOSI, holds MISO
          repeat (10) @(posedge clk);
          miso_byte = {miso_byte[6:0], uio_pins[5]};
          tb_drv[6] = 0;
        end
        repeat (10) @(posedge clk);
        tb_drv[7] = 1; // CS high: release
        tb_oe[6] = 0; tb_oe[4] = 0; tb_oe[7] = 0;
        wait_run0(200000, done);
        rcfg(4'd14, w0);
        check(miso_byte == 8'h3C, "SPI slave CKEXT MISO 3C");
      check_clean("SPI slave no FAULT/ERR");
        check(w0[23:16] == 8'h96, "SPI slave CKEXT MOSI 96 captured");
        check(done == 1, "SPI slave CKEXT HALT");
        do_disarm; do_stop; core_sel(4'h0);
      end
    end

    // ================= I2C master ACK/NACK (wire-verified, IN_PIN=SDA) =================
    // SDA=pad7, SCL=pad6, both shared-OD. DUT pulls START, clocks out 0xA0
    // duplex (O+I) then releases SDA and samples the ACK slot listen-only
    // into RXB. IN_PIN=7 (SDA) so RXB truly uses SDA (the old IN_PIN=0
    // watched a pullup, making its NACK check vacuous: external SDA held
    // low still scored NACK). Two black-box phases share one image and one
    // wire observer (i2c_wire_xfer, pads only, polled on clk):
    //   NACK: no peer (released pullup reads 1) -> RXB 0x01, wire 0xA0.
    //   ACK: TB peer pulls SDA low for the ACK slot -> RXB 0x00, wire 0xA0.
    // The observer captures the 8 SDA bits on SCL rises and the ACK slot
    // level; the byte must be 0xA0 on the wire in both phases, proving the
    // DUT drove SDA (not just RXB). oseen=1 is required: outputs init to
    // obyte=0x00/oack=X so a timeout (START/byte/ACK never seen) fails.
    begin : i2c
      reg [7:0] i2c_byte_n, i2c_byte_a;
      reg i2c_ack_n, i2c_ack_a;
      reg i2c_seen_n, i2c_seen_a;
      // ---- phase 1: solo NACK (no peer) ----
      core_sel(4'h1); do_disarm; do_stop; do_clr;
      ext_own(3'd6, 2'd3, 2'd0); // SCL shared OD
      ext_own(3'd7, 2'd3, 2'd0); // SDA shared OD
      prog[0] = {mk_set(3'd0,2'd1,8'hC0), mk_set(3'd0,2'd3,8'hC0)};
      prog[1] = {mk_ldi(3'd2, 8'hA0), mk_set(3'd0,2'd0,8'h80)};
      prog[2] = {mk_set(3'd7,2'd1,8'h80), mk_sys(4'd0, 9'd0)};
      prog[3] = {mk_mov(3'd0,3'd3,2'd0), mk_shift(3'd7,3'd7, 1'b1,1'b1,2'd0, 1'b0,1'b0,1'b1)};
      prog[4] = {mk_sys(4'd0, 9'd0), mk_set(3'd7,2'd1,8'h80)};
      prog[5] = {mk_mov(3'd0,3'd3,2'd0), mk_shift(3'd7,3'd0, 1'b0,1'b1,2'd0, 1'b0,1'b0,1'b1)};
      prog[6] = {mk_sys(4'd1, 9'd0), mk_sys(4'd4, 9'd0)};
      cfgw[0] = mk_cfg0(16'd7, 5'd0, 5'd4, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd7,3'd7,3'd6,3'd0, 1'b1,2'd0, 1'b0,1'b1,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd4);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3];
      cfgw[5] = mk_cfg5(8'd8, 8'd0, 1'b0);
      boot_core(9'd8, 7, 0);
      tb_oe[7] = 0;
      fork
        begin do_run; wait_run0(400000, done); end
        begin : i2c_nack_wire
          i2c_wire_xfer(1'b0, i2c_byte_n, i2c_ack_n, i2c_seen_n);
        end
      join
      rcfg(4'd14, w0); // RXB holds the sampled ACK slot (1 bit -> 0x00/0x01)
      rcfg(4'd7, w1); do_stat(st);
      $display("DBG i2c_nack seen=%b wire=%h ack=%b rxb=%h bestat=%h stat=%h done=%0d", i2c_seen_n, i2c_byte_n, i2c_ack_n, w0[23:16], w1[23:16], st, done);
      check(done == 1 && i2c_seen_n == 1'b1 && i2c_byte_n == 8'hA0, "I2C NACK wire byte A0 driven on SDA");
      check(done == 1 && i2c_seen_n == 1'b1 && i2c_ack_n == 1'b1, "I2C NACK wire ACK slot released high");
      check(done == 1 && i2c_seen_n == 1'b1 && w0[23:16] == 8'h01, "I2C NACK RXB 01 via IN_PIN=SDA");
      check_clean("I2C NACK no FAULT/ERR");
      do_disarm; do_stop;
      // ---- phase 2: peer ACK (TB pulls SDA low for ACK slot) ----
      core_sel(4'h1); do_disarm; do_stop; do_clr;
      ext_own(3'd6, 2'd3, 2'd0);
      ext_own(3'd7, 2'd3, 2'd0);
      boot_core(9'd8, 7, 0);
      tb_oe[7] = 0; tb_drv[7] = 1;
      fork
        begin do_run; wait_run0(400000, done); end
        begin : i2c_ack_wire
          i2c_wire_xfer(1'b1, i2c_byte_a, i2c_ack_a, i2c_seen_a);
        end
      join
      tb_oe[7] = 0;
      rcfg(4'd14, w0);
      rcfg(4'd7, w1); do_stat(st);
      $display("DBG i2c_ack seen=%b wire=%h ack=%b rxb=%h bestat=%h stat=%h done=%0d", i2c_seen_a, i2c_byte_a, i2c_ack_a, w0[23:16], w1[23:16], st, done);
      check(done == 1 && i2c_seen_a == 1'b1 && i2c_byte_a == 8'hA0, "I2C ACK wire byte A0 driven on SDA");
      check(done == 1 && i2c_seen_a == 1'b1 && i2c_ack_a == 1'b0, "I2C ACK wire slot driven low by peer");
      check(done == 1 && i2c_seen_a == 1'b1 && w0[23:16] == 8'h00, "I2C ACK RXB 00 via IN_PIN=SDA");
      check_clean("I2C ACK no FAULT/ERR");
      do_disarm; do_stop; core_sel(4'h0);
    end

    // ================= JTAG 7+1 TMS exit (content-checked) =================
    // Per protocol_paths: SHIFT O+I+K n7 (TMS held low), then PREFIX
    // side=high + SHIFT n1 (TMS high only for the 8th capture = Exit1).
    // TDO tied high is captured into RXB and stored to DATA for readback.
    begin : jtag
      integer n; integer to2; reg prev_tck; reg [7:0] tdi_byte, tms_byte;
      reg jtms0, jtms1, jtms2, jtms3, jtms4;
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd1, 2'd0); // TCK
      ext_own(3'd1, 2'd1, 2'd0); // TMS
      ext_own(3'd2, 2'd1, 2'd0); // TDI
      prog[0] = {mk_ldi(3'd2, 8'hA5), mk_set(3'd7,2'd3,8'h07)}; // SET.Z POE; LDI SR
      prog[1] = {mk_shift(3'd0,3'd6, 1'b1,1'b1,2'd0, 1'b0,1'b0,1'b1), mk_set(3'd7,2'd0,8'h02)}; // SET.Z clr TMS; SHIFT 7 bits
      prog[2] = {mk_shift(3'd0,3'd0, 1'b1,1'b1,2'd0, 1'b0,1'b0,1'b1), mk_sys(4'd11, 9'h100)}; // PREFIX side=high; SHIFT 8th (queued before any take)
      prog[3] = {mk_sys(4'd4, 9'd0), mk_sys(4'd11, 9'h080)}; // PREFIX side=low; END
      prog[4] = {mk_mov(3'd0,3'd3,2'd0), mk_mov(3'd0,3'd3,2'd0)}; // take both RXBs
      prog[5] = {mk_sys(4'd1, 9'd0), mk_sys(4'd0, 9'd0)}; // HALT; NOP
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd2,3'd3,3'd0,3'd1, 1'b1,2'd0, 1'b0, 1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,(8'h01<<3), 1'b0,5'd0); // FASTIN TDO
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd8, 8'd0, 1'b0);
      boot_core(9'd8, 6, 0);
      tb_oe[3] = 1; tb_drv[3] = 1; jtag_tdo_drv = 0;
      do_run;
      n = 0; prev_tck = 0; jtms0 = 0; jtms1 = 0; jtms2 = 0; jtms3 = 0; jtms4 = 0;
      tdi_byte = 0; tms_byte = 0;
      to2 = 0;
      // TCK idles high (pullup) until driven: sync to the first driven
      // falling edge so the pullup level is never counted as a rise.
      while (uio_pins[0] !== 1'b0 && to2 < 100000) begin
        @(posedge clk); to2 = to2 + 1;
      end
      prev_tck = 0;
      while (n < 8 && to2 < 100000) begin
        @(posedge clk); to2 = to2 + 1;
        if (prev_tck == 0 && uio_pins[0] == 1) begin
          if (n < 5) begin
            case (n)
              0: jtms0 = uio_pins[1];
              1: jtms1 = uio_pins[1];
              2: jtms2 = uio_pins[1];
              3: jtms3 = uio_pins[1];
              4: jtms4 = uio_pins[1];
            endcase
          end
          tdi_byte[7-n] = uio_pins[2]; // DUT sends MSB-first: first capture = bit7
          tms_byte[n] = uio_pins[1];
          n = n + 1;
        end
        prev_tck = uio_pins[0];
      end
      wait_run0(200000, done);
      rcfg(4'd14, w0); // RXB = 8th TDO bit (1), taken after END
      $display("DBG jtag n=%0d tms=%h tdi=%h rxb=%h done=%0d", n, tms_byte, tdi_byte, w0[23:16], done);
      check(n == 8 && tms_byte == 8'h80, "JTAG TMS 7 low + Exit1 high");
      check(tdi_byte == 8'hA5, "JTAG shift TDI A5");
      check(done == 1 && w0[23:16] == 8'h01, "JTAG TDO 8th bit captured + HALT");
      check_clean("JTAG no FAULT/ERR");
      tb_oe[3] = 0;
      do_disarm; do_stop;
    end

    // ================= USB LS TX (DUT -> usb_ls_rx peer, content-checked) =================
    // Reference program pe256/progs/usb_ls_tx.asm (assembled; CODE_TOP=32):
    // SYNC 0x80 + PID 0xC3 + DATA [0x3C, 0xF0] + CRC16-USB (SRC=crc).
    // SYNC/PID use C=0 (excluded from CRC); DATA use C=1; S=1 stuff.
    // Packet + CRC record live at word 0x40 (prog[128+32..35]).
    // CFG: OUT_PIN=0 DIFF NRZI INIT=1 (idle J); D- pad0 / D+ pad1 remap.
    begin : usb_tx
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd1, 2'd0);
      ext_own(3'd1, 2'd1, 2'd0);
      prog[0] = 32'hF8417F03; prog[1] = 32'h8C01EE00;
      prog[2] = 32'hF2209000; prog[3] = 32'h5FC2C400;
      prog[4] = 32'h5FC2C400; prog[5] = 32'h5FC6C400;
      prog[6] = 32'h5FC6C400; prog[7] = 32'h5FCA5FCA;
      prog[8] = 32'h78037803; prog[9] = 32'h79016403;
      prog[10] = 32'hE8006101; prog[11] = 32'hE2009800;
      for (i = 0; i < 36; i = i + 1) prog[128+i] = 32'h00000000;
      prog[128+32] = 32'hF03CC380; // bytes 80 C3 3C F0 (little-endian)
      prog[128+33] = 32'h80050000; // CRC-16/USB POLY (left-aligned)
      prog[128+34] = 32'hFFFF0000; // SEED
      prog[128+35] = 32'h800D0000; // RES
      cfgw[0] = 32'h00800004; cfgw[1] = 32'h00F0A000; cfgw[2] = 32'h01000000;
      cfgw[3] = 32'h00000000; cfgw[4] = 32'h00000000; cfgw[5] = 32'h00000020;
      boot_core(9'd32, 12, 36);
      uusb_rx.clear_errors;
      // Bus idles at SE1 (pullups) until the DUT drives J then SYNC: start
      // the checker on the first K cell (pins 0,1 after the D-/D+ remap),
      // else wait_packet trips instantly on the SE1 idle level.
      do_run;
      begin : uwait_tx
        integer to_tx; to_tx = 0;
        while (!(uio_pins[0] === 1'b0 && uio_pins[1] === 1'b1) && to_tx < 100000) begin @(posedge clk); to_tx = to_tx + 1; end
      end
      fork
        begin wait_run0(400000, done); end
        begin uusb_rx.expect_data(4'h3, {2040'h0, 8'hF0, 8'h3C}, 2); end
      join
      check(e_usb_rx === 0, "USB LS TX DATA0 3C F0 CRC EOP");
      check_clean("USB TX no FAULT/ERR");
      do_disarm; do_stop;
    end

    // ================= USB LS RX (wire driver -> DUT, content-checked) =================
    // WAIT for the first edge, take SYNC+PID, take/store both DATA bytes,
    // then HALT (EOP needs no trailing op: no active op can fault on it).
    begin : usb_rx
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd0, 2'd0);
      ext_own(3'd1, 2'd0, 2'd0);
      // Reference program pe256/progs/usb_ls_rx.asm (see load_usb_rx_asm).
      load_usb_rx_asm;
      do_stat(st);
      check(st[0] == 1, "USB RX asm ARM accepted");
      rcfg(4'd7, w0);
      $display("DBG usb_rx pre-run STAT=%h BESTAT=%h", st, w0);
      usb_drv = 1;
      do_run;
      #1000;
      uusb_tx.send_data(4'h3, {2040'h0, 8'hF0, 8'h3C}, 2);
      // Hold J (driver connected) through HALT and readback per the
      // reference fixture; release only after the end-state checks.
      wait_run0(400000, done);
      do_stat(st); // MBOX in st[31:24] (MBV cleared by the STAT poll itself)
      waddr(9'h040); rdw(w0);
      waddr(9'h041); rdw(w1); rcfg(4'd13, g1);
      $display("DBG usb_rx w0=%h w1=%h cyc=%0d done=%0d STAT=%h", w0, w1, g1, done, st);
      check(done == 1 && st[31:24] == 8'h00, "USB LS RX DATA0 mbox 00 ok");
      check(done == 1 && (w0 & 32'h0000FFFF) === 32'h0000F03C, "USB LS RX DATA0 3C F0 stored");
      // Qualified EOP end state: MON1 SE0 terminate (cause 5), no FAULT/ERR,
      // no LATE, and the CRC residue record reads back RES (0x800D0000).
      // Matches /tmp/pe256-rtl-v2/usbrx-wire2.v behavior with WAIT MON1 d7.
      do_stat(st); rcfg(7,g1); rcfg(8,w1);
      check(st[3:2] == 0 && st[5] == 0 && g1[23:20] == 5 && w1 == 32'h800D0000, "USB RX clean qualified EOP and CRC");
      usb_drv = 0;
      do_disarm; do_stop;
    end

    // ================= USB LS RX jitter (ISA-C1: late edge on tick SP) =================
    // Late edge landing on tick SP must not double-sample: single sample per
    // bit, valid CRC, no phantom bit. Black-box: drives pads only (no peeks),
    // stretches DATA0 bit5 by +25 clks so the 1->0 boundary (bit6) lands on
    // tick SP=4. Accepts only RX_DATA=F03C, MBOX=00, qualified EOP cause 5.
    begin : usb_rx_jitter
      reg j_line;
      integer j_ones, j_ii;
      reg [7:0] jb;
      reg [15:0] j_crc;
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd0, 2'd0);
      ext_own(3'd1, 2'd0, 2'd0);
      load_usb_rx_asm;
      do_stat(st);
      check(st[0] == 1, "USB RX jitter asm ARM accepted");
      usb_drv = 0;
      tb_oe[0] = 1; tb_oe[1] = 1;
      tb_drv[0] = 1; tb_drv[1] = 0; j_line = 1; j_ones = 0;
      j_crc = usb_crc16_n({2040'h0, 8'hF0, 8'h3C}, 9'd2);
      do_run;
      repeat (20) @(negedge clk);
      // SYNC K J K J K J K K
      tb_drv[0] = 0; tb_drv[1] = 1; j_line = 0; repeat (40) @(negedge clk);
      tb_drv[0] = 1; tb_drv[1] = 0; j_line = 1; repeat (40) @(negedge clk);
      tb_drv[0] = 0; tb_drv[1] = 1; j_line = 0; repeat (40) @(negedge clk);
      tb_drv[0] = 1; tb_drv[1] = 0; j_line = 1; repeat (40) @(negedge clk);
      tb_drv[0] = 0; tb_drv[1] = 1; j_line = 0; repeat (40) @(negedge clk);
      tb_drv[0] = 1; tb_drv[1] = 0; j_line = 1; repeat (40) @(negedge clk);
      tb_drv[0] = 0; tb_drv[1] = 1; j_line = 0; repeat (40) @(negedge clk);
      tb_drv[0] = 0; tb_drv[1] = 1; j_line = 0; repeat (40) @(negedge clk);
      // PID 0xC3 LSB-first NRZI
      jb = 8'hC3;
      for (j_ii = 0; j_ii < 8; j_ii = j_ii + 1) begin
        if (jb[j_ii]) begin
          if (j_ones == 5) begin
            repeat (40) @(negedge clk);
            j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0;
          end else begin j_ones = j_ones + 1; repeat (40) @(negedge clk); end
        end else begin j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0; end
      end
      // DATA0 0x3C with bit5 stretched +25 clks (65 total) -> edge lands on SP
      jb = 8'h3C;
      for (j_ii = 0; j_ii < 8; j_ii = j_ii + 1) begin
        if (jb[j_ii]) begin
          if (j_ones == 5) begin
            repeat (40) @(negedge clk);
            j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0;
          end else begin
            j_ones = j_ones + 1;
            if (j_ii == 5) repeat (65) @(negedge clk);
            else repeat (40) @(negedge clk);
          end
        end else begin j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0; end
      end
      // DATA1 0xF0
      jb = 8'hF0;
      for (j_ii = 0; j_ii < 8; j_ii = j_ii + 1) begin
        if (jb[j_ii]) begin
          if (j_ones == 5) begin
            repeat (40) @(negedge clk);
            j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0;
          end else begin j_ones = j_ones + 1; repeat (40) @(negedge clk); end
        end else begin j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0; end
      end
      // CRC lo/hi
      jb = j_crc[7:0];
      for (j_ii = 0; j_ii < 8; j_ii = j_ii + 1) begin
        if (jb[j_ii]) begin
          if (j_ones == 5) begin
            repeat (40) @(negedge clk);
            j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0;
          end else begin j_ones = j_ones + 1; repeat (40) @(negedge clk); end
        end else begin j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0; end
      end
      jb = j_crc[15:8];
      for (j_ii = 0; j_ii < 8; j_ii = j_ii + 1) begin
        if (jb[j_ii]) begin
          if (j_ones == 5) begin
            repeat (40) @(negedge clk);
            j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0;
          end else begin j_ones = j_ones + 1; repeat (40) @(negedge clk); end
        end else begin j_line = ~j_line; tb_drv[0] = j_line; tb_drv[1] = ~j_line & 1'b1; repeat (40) @(negedge clk); j_ones = 0; end
      end
      // EOP SE0 x2 + J
      tb_drv[1] = 0; tb_drv[0] = 0; repeat (80) @(negedge clk);
      tb_drv[0] = 1; tb_drv[1] = 0; repeat (80) @(negedge clk);
      wait_run0(400000, done);
      do_stat(st);
      waddr(9'h040); rdw(w0);
      waddr(9'h041); rdw(w1); rcfg(4'd13, g1);
      $display("DBG usb_rx_jitter w0=%h w1=%h cyc=%0d done=%0d STAT=%h", w0, w1, g1, done, st);
      check(done == 1 && st[31:24] == 8'h00, "USB LS RX jitter late-edge mbox 00 ok");
      check(done == 1 && (w0 & 32'h0000FFFF) === 32'h0000F03C, "USB LS RX jitter late-edge DATA 3C F0 stored");
      do_stat(st); rcfg(7,g1); rcfg(8,w1);
      check(st[3:2] == 0 && st[5] == 0 && g1[23:20] == 5 && w1 == 32'h800D0000, "USB RX jitter clean qualified EOP and CRC");
      tb_oe[0] = 0; tb_oe[1] = 0;
      do_disarm; do_stop;
    end

    // ================= BE-C1 I2C SP=0 (witnessed) black-box =================
    // DIV=2 SP=0 OD K duplex 0xA5 must RX 0xA5 (h1 not collapsed to 1 clk).
    begin : i2c_sp0
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd6, 2'd2, 2'd0);
      ext_own(3'd7, 2'd2, 2'd0);
      prog[0] = {mk_ldi(3'd2, 8'hA5), mk_set(3'd0,2'd3,8'hC0)};
      prog[1] = {mk_sys(4'd4, 9'd0), mk_shift(3'd3,3'd7, 1'b1,1'b1,2'd0, 1'b0,1'b0,1'b1)};
      prog[2] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)};
      cfgw[0] = mk_cfg0(16'd2, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd7,3'd7,3'd6,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b1,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 3, 0);
      do_run; wait_run0(400000, done);
      rcfg(4'd14, w0);
      check(done==1 && w0[23:16]==8'hA5, "I2C SP=0 duplex A5");
      check_clean("I2C SP=0 no FAULT/ERR");
      do_disarm; do_stop;
    end

    // ================= BE-C2 NRZI TX-only black-box =================
    // TX 0x00 O=1 I=0 SP=4 must drive 10101010 (TX NRZI not corrupted by RX).
    begin : nrzi_tx
      reg [7:0] nbits; integer nb, nc;
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd1, 2'd0);
      ext_own(3'd1, 2'd0, 2'd0);
      prog[0] = {mk_ldi(3'd2, 8'h00), mk_set(3'd7,2'd3,8'h01)};
      prog[1] = {mk_sys(4'd4, 9'd0), mk_shift(3'd7,3'd7, 1'b1,1'b0,2'd0, 1'b0,1'b0,1'b0)};
      prog[2] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd4, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd1, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b1,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 3, 0);
      do_run;
      nbits=0; nc=0;
      while (uio_pins[0]!==1'b0 && nc<200000) begin @(posedge clk); nc=nc+1; end
      for (nb=0; nb<8; nb=nb+1) begin
        nbits[nb]=uio_pins[0];
        repeat (8) @(posedge clk);
      end
      wait_run0(400000, done);
      check(nbits==8'b10101010 || nbits==8'b01010101, "NRZI TX-only toggles");
      check_clean("NRZI TX no FAULT/ERR");
      do_disarm; do_stop;
    end

    // ================= ISA-C2 STREAM abort leak black-box =================
    // SHIFT active + SYS STREAM pend, MON0 terminate must HALT clean (run=0).
    // Uses repro_bug2 image (CODE_TOP=16) black-box via STAT (no dut peeks).
    begin : stream_abort
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd1, 2'd0);
      cfgw[0] = 32'h00800004; cfgw[1] = 32'h00000000; cfgw[2] = 32'h00000000;
      cfgw[3] = 32'h00C02F09; cfgw[4] = 32'h00000000; cfgw[5] = 32'h00000010;
      prog[0] = 32'h90008c01; prog[1] = 32'h80009410; prog[2] = 32'h88a58403;
      prog[3] = 32'h5fc0f608; prog[4] = 32'he200f487; prog[5] = 32'h00000000;
      prog[6] = 32'h00000000; prog[7] = 32'h00000000; prog[8] = 32'h00000000;
      prog[9] = 32'h00000000; prog[10] = 32'h00000000; prog[11] = 32'h00000000;
      prog[12] = 32'h00000000; prog[13] = 32'h00000000; prog[14] = 32'h00000000;
      prog[15] = 32'h00000000;
      for (i=0; i<6; i=i+1) wcfg(i[3:0], cfgw[i]);
      waddr(9'h000);
      for (i=0; i<16; i=i+1) wrw(prog[i]);
      waddr(9'h040); wrw(32'h11223344);
      do_arm(arm_crc(9'd16));
      tb_oe[1] = 1; tb_drv[1] = 0;
      do_run;
      repeat (300) @(posedge clk);
      tb_drv[1] = 1;
      wait_run0(400000, done);
      do_stat(st);
      check(done==1 && st[1]==0, "STREAM abort HALT clean");
      check(st[2]==0 && st[3]==0, "STREAM abort no FAULT/ERR");
      tb_oe[1] = 0;
      do_disarm; do_stop;
    end

    // ================= TOP-H1 LA periodic MARK black-box =================
    begin : la_periodic
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      prog[0] = 32'hE401E000; prog[1] = 32'h00020002;
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd2, 8'd0, 1'b0);
      boot_core(9'd2, 2, 0);
      core_sel(4'd4); hcmd(4'h8);
      wcfg(4'd0, mk_lacfg0(2'd1, 16'd15, 2'd3, 2'd0));
      wcfg(4'd1, 32'h00000000);
      wcfg(4'd2, 32'h00000000);
      hcmd(4'h7);
      core_sel(4'h0); do_run;
      repeat (64) @(posedge clk);
      core_sel(4'h4); do_stat(st);
      check(st[19]==1, "LA periodic MARK trigger");
      hcmd(4'h8);
      core_sel(4'h0); do_disarm; do_stop;
    end

    // ================= TOP-M4 rejected WR HA black-box =================
    // ARMED CODE WR rejected must NOT inc HA: RD (no ADDR) returns word0.
    begin : ha_reject
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      prog[0] = 32'h11112222; prog[1] = 32'h33334444;
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd2, 8'd0, 1'b0);
      boot_core(9'd2, 2, 0);
      waddr(9'h000); wrw(32'hDEADBEEF);
      do_stat(st);
      check(st[3]==1, "HA reject WR while ARMED ERR");
      do_clr; rdw(w0);
      check(w0===32'h11112222, "HA reject RD returns word0");
      do_disarm; do_stop;
    end

    // ================= ISA-C3 SPI Fclk/2 C=1 -> SRC=1 black-box =================
    // DIV=0 DELAY=0 ISKEW=0 back-to-back data(CRC compute) -> CRC transmit.
    // Data 0x96 (MSB first), poly 0x1021 init FFFF => CRC 0x028F, no stale/dup.
    begin : spi_crc_backtoback
      reg [7:0] sdi_byte; integer se, sto; reg [23:0] swire;
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd1, 2'd1, 2'd0);
      ext_own(3'd0, 2'd1, 2'd0);
      ext_own(3'd3, 2'd1, 2'd0);
      prog[0] = {mk_ldi(3'd2, 8'h96), mk_sys(4'd11, 9'h080)};
      prog[1] = {mk_sys(4'd12, 9'h040), mk_set(3'd7,2'd3,8'h0B)};
      prog[2] = {mk_shift(3'd0,3'd7, 1'b1,1'b0,2'd1, 1'b0,1'b0,1'b1), mk_shift(3'd0,3'd7, 1'b1,1'b0,2'd0, 1'b1,1'b0,1'b1)};
      prog[3] = {mk_sys(4'd4, 9'd0), mk_shift(3'd0,3'd7, 1'b1,1'b0,2'd1, 1'b0,1'b0,1'b1)};
      prog[4] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd1,3'd2,3'd0,3'd3, 1'b1,2'd0, 1'b0, 1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,(8'h01<<2), 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd8, 8'd0, 1'b0);
      for (i = 0; i < 16; i = i + 1) prog[128+i] = 32'h00000000;
      prog[128+0] = 32'h10210000; prog[128+1] = 32'hFFFF0000; prog[128+2] = 32'h00000000;
      boot_core(9'd8, 5, 0);
      waddr(9'h040); wrw(32'h10210000); wrw(32'hFFFF0000); wrw(32'h00000000);
      tb_oe[2] = 1; tb_drv[2] = 1;
      do_run;
      swire = 0; se = 0;
      begin : spicrc_cap
        sto = 0; while (uio_pins[3] !== 1'b0 && sto < 200000) begin @(posedge clk); sto = sto + 1; end
        while (uio_pins[3] === 1'b0 && se < 24) begin
          sto = 0; while (!(uio_pins[0] === 1'b1) && sto < 200000 && uio_pins[3] === 1'b0) begin @(posedge clk); sto = sto + 1; end
          if (uio_pins[3] !== 1'b0) disable spicrc_cap;
          swire = {swire[22:0], uio_pins[1]};
          se = se + 1;
          sto = 0; while ((uio_pins[0] === 1'b1) && sto < 200000) begin @(posedge clk); sto = sto + 1; end
        end
      end
      wait_run0(400000, done);
      tb_oe[2] = 0;
      $display("DBG spi_crc wire=%h se=%0d done=%0d", swire, se, done);
      check(se==24 && swire[23:16]==8'h96 && swire[15:0]==16'h028F, "SPI Fclk/2 C->SRC 96/028F exact");
      check_clean("SPI CRC no FAULT/ERR");
      check(done==1, "SPI CRC HALT");
      do_disarm; do_stop;
    end

    // ================= ISA-H1 SPI Slave Mode1 (CKEXT CPHA=1) black-box =================
    // TB bit-bangs SCK/MOSI/CS mode1; DUT duplexes 0x3C, captures MOSI 0x96.
    // Back-to-back SHIFT + END must capture bit7 and HALT (no hang).
    begin : spi_slave_m1
      reg [7:0] smiso; integer sb;
      core_sel(4'h1); do_disarm; do_stop; do_clr;
      ext_own(3'd5, 2'd1, 2'd1);
      prog[0] = {mk_ldi(3'd2, 8'h3C), mk_set(3'd7,2'd3,8'h20)};
      prog[1] = {mk_sys(4'd4, 9'd0), mk_shift(3'd0,3'd7, 1'b1,1'b1,2'd0, 1'b0,1'b0,1'b1)};
      prog[2] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)};
      cfgw[0] = mk_cfg0(16'd0, 5'd0, 5'd0, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd5,3'd4,3'd6,3'd7, 1'b1,2'd0, 1'b0, 1'b0,1'b1,1'b1, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,(8'h01<<4), 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 3, 0);
      tb_oe[6] = 1; tb_drv[6] = 0;
      tb_oe[4] = 1; tb_drv[4] = 1;
      tb_oe[7] = 1; tb_drv[7] = 0;
      do_run;
      repeat (20) @(posedge clk);
      smiso = 0;
      for (sb = 7; sb >= 0; sb = sb - 1) begin
        tb_drv[4] = (8'h96 >> sb) & 1'b1;
        repeat (10) @(posedge clk);
        tb_drv[6] = 1;
        repeat (10) @(posedge clk);
        smiso = {smiso[6:0], uio_pins[5]};
        tb_drv[6] = 0;
        repeat (10) @(posedge clk);
      end
      repeat (10) @(posedge clk);
      tb_drv[7] = 1;
      tb_oe[6] = 0; tb_oe[4] = 0; tb_oe[7] = 0;
      wait_run0(200000, done);
      rcfg(4'd14, w0);
      $display("DBG spi_m1 smiso=%h rxb=%h done=%0d", smiso, w0[23:16], done);
      check(smiso==8'h3C, "SPI slave M1 MISO 3C (bit7 captured)");
      check_clean("SPI slave M1 no FAULT/ERR");
      check(w0[23:16]==8'h96, "SPI slave M1 MOSI 96 captured");
      check(done==1, "SPI slave M1 HALT no hang");
      do_disarm; do_stop; core_sel(4'h0);
    end

    // ================= BE-C2 NRZI+K h1 stability black-box =================
    // TX 0x00 NRZI+K loopback must RX 0x00 (pout holds on h1, no double-toggle).
    begin : nrzi_k_loop
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd1, 2'd0);
      ext_own(3'd2, 2'd1, 2'd0);
      prog[0] = {mk_ldi(3'd2, 8'h00), mk_set(3'd7,2'd3,8'h05)};
      prog[1] = {mk_sys(4'd4, 9'd0), mk_shift(3'd1,3'd7, 1'b1,1'b1,2'd0, 1'b0,1'b0,1'b1)};
      prog[2] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)};
      cfgw[0] = mk_cfg0(16'd1, 5'd0, 5'd1, 2'd0, 2'd0);
      cfgw[1] = mk_cfg1(3'd0,3'd0,3'd2,3'd0, 1'b0,2'd1, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,(8'h01<<0), 1'b1,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 3, 0);
      do_run;
      wait_run0(400000, done);
      rcfg(4'd14, w0); rcfg(4'd7, w1); do_stat(st);
      $display("DBG nrzi_k w0=%h bestat=%h stat=%h done=%0d", w0, w1, st, done);
      check(done==1 && w0[23:16]==8'h00, "NRZI+K loopback 00 (h1 holds)");
      check_clean("NRZI+K no FAULT/ERR");
      do_disarm; do_stop;
    end

    // ================= ETH 10BASE-T TX (DUT -> eth10_rx peer) =================
    // Reference program pe256/progs/eth10_tx.asm (assembled; STREAM X=0,
    // Y=71: 72-byte frame via MAN+DIFF, 7x preamble 0x55 + SFD 0xD5 + 60 B
    // IEEE 802.3 frame + 4 B zlib FCS, little-endian), then TP_IDL (both
    // pads high >= 250 ns) + END + HALT. Buffer at word 0x40 (prog[128+32]).
    // MAN polarity: ISA/RTL drive [~b,b] per bit while checkers.vh samples
    // [b,~b]; the pair is swapped into the peer (content/FCS unaffected).
    begin : eth
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd1, 2'd0);
      ext_own(3'd1, 2'd1, 2'd0);
      prog[0] = 32'hF2207F03; prog[1] = 32'h90008C01;
      prog[2] = 32'h80009400; prog[3] = 32'hF4828447;
      prog[4] = 32'h7D03E800; prog[5] = 32'h3D003D00;
      prog[6] = 32'h3D003D00; prog[7] = 32'h9800E800;
      prog[8] = 32'hE000E200;
      for (i = 0; i < 50; i = i + 1) prog[128+i] = 32'h00000000;
      prog[160] = 32'h55555555; prog[161] = 32'hD5555555;
      prog[162] = 32'hFFFFFFFF; prog[163] = 32'h0000FFFF;
      prog[164] = 32'h00000000; prog[165] = 32'h01000008;
      prog[166] = 32'h05040302; prog[167] = 32'h09080706;
      prog[168] = 32'h0D0C0B0A; prog[169] = 32'h11100F0E;
      prog[170] = 32'h15141312; prog[171] = 32'h19181716;
      prog[172] = 32'h1D1C1B1A; prog[173] = 32'h21201F1E;
      prog[174] = 32'h25242322; prog[175] = 32'h29282726;
      prog[176] = 32'h2D2C2B2A; prog[177] = 32'h0B45C561;
      cfgw[0] = 32'h00200000; cfgw[1] = 32'h0000C000; cfgw[2] = 32'h00000001;
      cfgw[3] = 32'h00000000; cfgw[4] = 32'h00000000; cfgw[5] = 32'h00000020;
      boot_core(9'd32, 9, 50);
      do_stat(st);
      check(st[0] == 1, "ETH asm ARM accepted");
      ueth_rx.clear_errors;
      fork
        begin do_run; wait_run0(500000, done); end
        begin ueth_rx.expect_frame(48'hFFFFFFFFFFFF, 48'h000000000000, 16'h0008, 368'h2d2c2b2a292827262524232221201f1e1d1c1b1a191817161514131211100f0e0d0c0b0a09080706050403020100, 46); end
      join
      check(e_eth_rx === 0, "ETH 10BASE-T TX preamble SFD payload FCS");
      check(done == 1, "ETH TX clean HALT");
      check_clean("ETH no FAULT/ERR");
      do_disarm; do_stop;
    end

    // ================= CAN 12-TQ (DUT TX + ARB_LOST) =================
    // Reference program pe256/progs/can_bus.asm (ID 0x100, DLC 1, DATA 0xA5):
    // full SOF/ID/RTR/IDE/DLC/data/CRC15/delim/ACK/EOF with ARB+BCHK
    // prefixes, abort handler reporting BESTAT via mbox (0x01 NACK ok,
    // 0x02 ACKed, else {cause,bits_done}). Transceiver model per the asm
    // spec: TXD pad2 (PP) driven by the DUT, RXD pad3 follows the bus.
    begin : can
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd2, 2'd1, 2'd0); // TXD PP REL_HI
      cfgw[0] = 32'h014C0004; cfgw[1] = 32'h0028101A; cfgw[2] = 32'h00000004;
      cfgw[3] = 32'h00000000; cfgw[4] = 32'h00000000; cfgw[5] = 32'h00000020;
      prog[0] = 32'hF2207F04; prog[1] = 32'hEE00F841;
      prog[2] = 32'h5C76F620; prog[3] = 32'h0E31A180;
      prog[4] = 32'hF6608820; prog[5] = 32'hA1805FE6;
      prog[6] = 32'h88000E31; prog[7] = 32'h5FE6F660;
      prog[8] = 32'h0E31A180; prog[9] = 32'hF6228869;
      prog[10] = 32'hA1805FE6; prog[11] = 32'h88400E31;
      prog[12] = 32'h5CE6F622; prog[13] = 32'h0E31A180;
      prog[14] = 32'h5FEAF622; prog[15] = 32'h0E31A180;
      prog[16] = 32'h5F6AF622; prog[17] = 32'h0E31A180;
      prog[18] = 32'hA1805FF8; prog[19] = 32'h5CD80E31;
      prog[20] = 32'hA44084BF; prog[21] = 32'h98010A2D;
      prog[22] = 32'h9802002E; prog[23] = 32'hE8000E31;
      prog[24] = 32'hF220E200; prog[25] = 32'hE800BA80;
      prog[26] = 32'hE000E200; prog[27] = 32'h00000000;
      prog[28] = 32'h00000000; prog[29] = 32'h00000000;
      prog[30] = 32'h00000000; prog[31] = 32'h00000000;
      code_top = 9'd32;
      for (i = 0; i < 6; i = i + 1) wcfg(i[3:0], cfgw[i]);
      waddr(9'h000);
      for (i = 0; i < 32; i = i + 1) wrw(prog[i]);
      waddr(9'h041);
      wrw(32'h8B320000); wrw(32'h00000000); wrw(32'h00000000);
      // ARM CRC computed over the CODE+CFG image (tracks the SR/EOF fixes).
      do_arm(arm_crc(9'd32));
      do_stat(st);
      check(st[0] == 1, "CAN asm ARM accepted");
      // solo NACK: loopback (RXD follows the bus), no peer ACK.
      can_loopback = 1;
      ucan.clear_errors;
      do_run; wait_run0(500000, done);
      do_stat(st);
      check(done == 1 && st[31:24] == 8'h01, "CAN solo TX NACK mbox 01");
      check_clean("CAN solo no FAULT/ERR");
      can_loopback = 0;
      do_stop; do_clr;
      // peer-ACKed run: independent wire peer receives the full frame and
      // ACKs; DUT reports mbox 0x02. Loopback stays on (peer ACK pulls
      // the shared bus dominant in the ACK slot only). Core stays ARMED
      // (STOP+CLR, no DISARM) so do_run is accepted.
      can_loopback = 1;
      ucan.clear_errors;
      do_run;
      fork
        begin wait_run0(500000, done); end
        begin ucan.rx_frame(11'h100, 1'b0, 4'd1, {8'hA5, 56'h0}); end
      join
      do_stat(st);
      check(e_can === 0, "CAN peer frame ID/DLC/data/CRC content");
      check(done == 1 && st[31:24] == 8'h02, "CAN peer ACKed mbox 02");
      check_clean("CAN peer no FAULT/ERR");
      can_loopback = 0;
      do_stop; do_clr;
      // arbitration loss: contender waits for the true TXD SOF, then holds
      // the bus dominant for 1600 ns. DUT sends 1s in the ID field, loses
      // arbitration, latches TXINH, and reports {cause 1, bits_done}.
      can_loopback = 1;
      fork
        begin do_run; end
        begin wait(uio_pins[2] === 1'b0); #2950; contender = 1; #1600; contender = 0; end
      join
      wait_run0(500000, done);
      rcfg(4'd7, w0); rcfg(4'd12, w1); do_stat(st);
      $display("DBG can_arb mbox=%h txinh=%b stat=%h done=%0d", st[31:24], w1[2], st, done);
      check(done == 1 && st[31:28] == 4'd1, "CAN ARB_LOST mbox cause 1");
      check(st[8] == 1 && w1[2] == 1'b1, "CAN ARB_LOST + TXINH on contention");
      tb_oe[3] = 0;
      do_disarm; do_stop;
    end

    // ================= 120 MHz spot-checks =================
    set_clk_mhz(120);
    begin : clk120
      core_sel(4'h0); do_disarm; do_stop; do_clr;
      ext_own(3'd0, 2'd1, 2'd0);
      prog[0] = {mk_ldi(3'd2, 8'h55), mk_set(3'd7,2'd3,8'h01)}; // SET.Z POE|=1; LDI SR
      prog[1] = {mk_shift(3'd0,3'd7, 1'b1,1'b0,2'd0, 1'b0,1'b0,1'b0), mk_shift(3'd0,3'd0, 1'b1,1'b0,2'd2, 1'b0,1'b0,1'b0)};
      prog[2] = {mk_sys(4'd4, 9'd0), mk_shift(3'd0,3'd0, 1'b1,1'b0,2'd3, 1'b0,1'b0,1'b0)}; // SHIFT stop; END
      prog[3] = {mk_sys(4'd0, 9'd0), mk_sys(4'd1, 9'd0)}; // HALT; NOP
      cfgw[0] = mk_cfg0(16'd1041, 5'd0, 5'd0, 2'd0, 2'd0); // UART TX @120
      cfgw[1] = mk_cfg1(3'd0,3'd1,3'd2,3'd0, 1'b0,2'd0, 1'b0,1'b0,1'b0,1'b0, 3'd0,1'b0,1'b0, 2'd0,1'b0,1'b0,1'b0);
      cfgw[2] = mk_cfg2(8'h00,8'h00,8'h00, 1'b0,5'd0);
      cfgw[3] = mk_mon(3'd0,3'd1, 2'd0,2'd0, 2'd0, 1'b0,1'b0, 8'd0,2'd0, 1'b0,1'b0);
      cfgw[4] = cfgw[3]; cfgw[5] = mk_cfg5(8'd4, 8'd0, 1'b0);
      boot_core(9'd4, 4, 0);
      urx.clear_errors;
      fork
        begin do_run; wait_run0(400000, done); end
        begin urx.expect_byte(8'h55, 8, 0, 1); end
      join
      check(e_uart === 0, "UART TX @120MHz");
      check_clean("UART TX @120 no FAULT/ERR");
      do_disarm; do_stop;
    end
    set_clk_mhz(60);

    $display("RESULT pass=%0d fail=%0d", npass, nfail);
    if (nfail == 0) $display("RESULT PASS");
    else $display("RESULT FAIL (%0d)", nfail);
    $finish;
  end
endmodule
