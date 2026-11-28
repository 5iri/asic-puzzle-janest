// pe256/tb/checkers.vh — wire-level behavioral protocol checkers for PE-256.
//
// Passive drivers + checkers used by tb_pe256.v (and self-tested by
// pe256/tb/tb_checkers.v). Pure behavioral Verilog-2001, iverilog-clean,
// simulator-only: never synthesized.
//
// Contents:
//   CRC helpers (pure functions): usb_crc16_n, usb_crc5_11, eth_crc32_n,
//     can_crc15_n, plus fixed catalogue-check wrappers (usb_crc16_9B,
//     usb_crc5_72B, eth_crc32_n, can_crc15_72B).
//   Driver/checker modules: uart_tx_driver, uart_rx_checker, spi_master,
//     i2c_master, jtag_master, usb_ls_tx, usb_ls_rx, eth10_tx, eth10_rx,
//     can_node.
//
// Conventions (documented per module below):
//   UART: 8 data bits LSB-first, optional odd/even parity, 1-2 stop bits.
//   SPI: master-side, all 4 CPOL/CPHA modes, MSB-first, CS_N framed.
//   I2C: open-drain (wand + pullup in tb), 7-bit addr, clock-stretch aware.
//   JTAG: LSB-first shift, TDO sampled mid high-phase, BYPASS-friendly.
//   USB LS (1.5 Mb/s): J=(DP0,DM1) K=(DP1,DM0); SYNC KJKJKJKK; NRZI with
//     stuff-after-6-ones; token CRC5; data CRC16; EOP = SE0 SE0 J.
//   10BASE-T (logical, no link pulses): differential pair, Manchester with
//     1 = high first half (falling mid edge), 0 = low first half (rising
//     mid edge); preamble 7x55 + SFD D5; IEEE CRC32 FCS.
//   CAN: single-ended bus model (dominant 0 driven, recessive released,
//     pullup in tb); SOF + 11-bit ID + RTR + IDE0 + r0 + DLC + 0-8 bytes
//     MSB-first; stuff-after-5-equal; CRC15; ACK slot driven by receiver;
//     transmitter detects arbitration loss.
//
// Integration: instantiate one checker per DUT pin-group in tb_pe256.v,
// e.g. `uart_rx_checker #(.BAUD(8681)) u_utx (.rx(duart_tx), .errors(e_utx));`
// then call `u_utx.expect(8'h55, 8, 0, 1);`. Every module has an `errors`
// counter and a `clear_errors` task.

`ifndef PE256_CHECKERS_VH
`define PE256_CHECKERS_VH

// ---------------------------------------------------------------------------
// CRC helpers
// ---------------------------------------------------------------------------

// One reflected byte step, poly 0xA001 (USB CRC16).
function [15:0] usb_crc16_step;
  input [7:0] d;
  input [15:0] c;
  integer i;
  reg [15:0] v;
  begin
    v = c ^ {8'h00, d};
    for (i = 0; i < 8; i = i + 1)
      v = (v >> 1) ^ (v[0] ? 16'hA001 : 16'h0000);
    usb_crc16_step = v;
  end
endfunction

// USB CRC16 over nbytes of data[8k+7:8k] (byte 0 first on the wire),
// init 0xFFFF, final XOR 0xFFFF. nbytes <= 256.
function [15:0] usb_crc16_n;
  input [2047:0] data;
  input [8:0] nbytes;
  integer i;
  reg [15:0] c;
  begin
    c = 16'hFFFF;
    for (i = 0; i < nbytes; i = i + 1)
      c = usb_crc16_step((data >> (i*8)) & 8'hFF, c);
    usb_crc16_n = c ^ 16'hFFFF;
  end
endfunction

// USB CRC16 catalogue check: "123456789" -> 0xB4C8.
function [15:0] usb_crc16_9B;
  input [71:0] data; // data[7:0] = first byte ('1')
  integer i;
  reg [15:0] c;
  begin
    c = 16'hFFFF;
    for (i = 0; i < 9; i = i + 1)
      c = usb_crc16_step((data >> (i*8)) & 8'hFF, c);
    usb_crc16_9B = c ^ 16'hFFFF;
  end
endfunction

// USB CRC5 over 11 token bits (bits[0] transmitted first),
// init 0x1F, reflected residue, final XOR 0x1F. Token field order:
// bits[10:7] = EP[3:0], bits[6:0] = ADDR[6:0].
function [4:0] usb_crc5_11;
  input [10:0] bits;
  integer i;
  reg [4:0] c, r;
  reg fb;
  begin
    c = 5'h1F;
    for (i = 0; i < 11; i = i + 1) begin
      fb = (((bits >> i) & 1'b1) ^ c[4]);
      c = (c << 1) & 5'h1F;
      if (fb) c = c ^ 5'h05;
    end
    r = 5'b0;
    for (i = 0; i < 5; i = i + 1) r = (r << 1) | ((c >> i) & 1'b1);
    usb_crc5_11 = r ^ 5'h1F;
  end
endfunction

// USB CRC5 catalogue check: "123456789" (time order, LSB-first per byte).
function [4:0] usb_crc5_72B;
  input [71:0] data; // data[7:0] = first byte ('1')
  integer i, k;
  reg [4:0] c, r;
  reg fb, d;
  begin
    c = 5'h1F;
    for (k = 0; k < 9; k = k + 1)
      for (i = 0; i < 8; i = i + 1) begin
        d = (data >> (k*8 + i)) & 1'b1;
        fb = d ^ c[4];
        c = (c << 1) & 5'h1F;
        if (fb) c = c ^ 5'h05;
      end
    r = 5'b0;
    for (i = 0; i < 5; i = i + 1) r = (r << 1) | ((c >> i) & 1'b1);
    usb_crc5_72B = r ^ 5'h1F; // -> 0x19
  end
endfunction

// One reflected byte step, poly 0xEDB88320 (Ethernet CRC32).
function [31:0] eth_crc32_step;
  input [7:0] d;
  input [31:0] c;
  integer i;
  reg [31:0] v;
  begin
    v = c ^ {24'h000000, d};
    for (i = 0; i < 8; i = i + 1)
      v = (v >> 1) ^ (v[0] ? 32'hEDB88320 : 32'h00000000);
    eth_crc32_step = v;
  end
endfunction

// Ethernet CRC32 over nbytes of data (byte 0 first), init/XOR 0xFFFFFFFF.
// nbytes <= 256. Catalogue check "123456789" -> 0xCBF43926.
function [31:0] eth_crc32_n;
  input [2047:0] data;
  input [8:0] nbytes;
  integer i;
  reg [31:0] c;
  begin
    c = 32'hFFFFFFFF;
    for (i = 0; i < nbytes; i = i + 1)
      c = eth_crc32_step((data >> (i*8)) & 8'hFF, c);
    eth_crc32_n = c ^ 32'hFFFFFFFF;
  end
endfunction

// CAN CRC15 over nbits of bits (bits[nbits-1] transmitted first),
// poly 0x4599, init 0x0000. nbits <= 128.
function [14:0] can_crc15_n;
  input [127:0] bits;
  input [7:0] nbits;
  integer i;
  reg [14:0] c;
  reg b;
  begin
    c = 15'h0000;
    for (i = 0; i < nbits; i = i + 1) begin
      b = (bits >> (nbits - 1 - i)) & 1'b1;
      c = ((c << 1) & 15'h7FFF)
          ^ ((((c >> 14) & 1'b1) ^ b) ? 15'h4599 : 15'h0000);
    end
    can_crc15_n = c;
  end
endfunction

// CAN CRC15 catalogue check: "123456789" MSB-first -> 0x059E.
function [14:0] can_crc15_72B;
  input [71:0] data; // data[71:64] = first byte ('1')
  integer k, i;
  reg [14:0] c;
  reg b;
  begin
    c = 15'h0000;
    for (k = 0; k < 9; k = k + 1)
      for (i = 7; i >= 0; i = i - 1) begin
        b = (data >> ((8-k)*8 + i)) & 1'b1;
        c = ((c << 1) & 15'h7FFF)
            ^ ((((c >> 14) & 1'b1) ^ b) ? 15'h4599 : 15'h0000);
      end
    can_crc15_72B = c;
  end
endfunction

// ---------------------------------------------------------------------------
// UART driver: start + nbits LSB-first + optional parity + stop.
// parity: 0 = none, 1 = odd, 2 = even.
// ---------------------------------------------------------------------------
module uart_tx_driver (output reg tx);
  parameter BAUD = 8681; // ns per bit
  integer i;
  reg p;
  initial tx = 1'b1;
  task send;
    input [7:0] data;
    input integer nbits;   // normally 8
    input integer parity;  // 0/1/2
    input integer nstop;   // 1 or 2
    begin
      tx = 1'b0; #(BAUD);
      p = 1'b0;
      for (i = 0; i < nbits; i = i + 1) begin
        tx = data[i]; p = p ^ data[i]; #(BAUD);
      end
      if (parity == 1) begin tx = ~p; #(BAUD); end
      else if (parity == 2) begin tx = p; #(BAUD); end
      for (i = 0; i < nstop; i = i + 1) begin tx = 1'b1; #(BAUD); end
    end
  endtask
endmodule

// ---------------------------------------------------------------------------
// UART checker: waits for start bit, samples mid-bit, compares.
// ---------------------------------------------------------------------------
module uart_rx_checker (input rx, output reg [31:0] errors);
  parameter BAUD = 8681;
  integer i, k;
  reg [7:0] got;
  reg p, pb;
  initial errors = 0;
  task clear_errors; begin errors = 0; end endtask
  task expect_byte;
    input [7:0] exp;
    input integer nbits;
    input integer parity;
    input integer nstop;
    begin : ublk
      k = 0;
      while (rx !== 1'b0) begin
        #(BAUD/8); k = k + 1;
        if (k > 200) begin
          errors = errors + 1;
          $display("%0t UART-RX: no start bit", $time);
          disable ublk;
        end
      end
      #(BAUD/2); // align to mid of start bit
      if (rx !== 1'b0) begin
        errors = errors + 1;
        $display("%0t UART-RX: start bit not low", $time);
      end
      got = 8'h00; p = 1'b0;
      for (i = 0; i < nbits; i = i + 1) begin
        #(BAUD); got[i] = rx; p = p ^ rx;
      end
      if (got !== exp) begin
        errors = errors + 1;
        $display("%0t UART-RX: data mismatch got %h exp %h", $time, got, exp);
      end
      if (parity == 1) begin
        #(BAUD); pb = rx;
        if (pb !== ~p) begin
          errors = errors + 1;
          $display("%0t UART-RX: odd parity error", $time);
        end
      end else if (parity == 2) begin
        #(BAUD); pb = rx;
        if (pb !== p) begin
          errors = errors + 1;
          $display("%0t UART-RX: even parity error", $time);
        end
      end
      for (i = 0; i < nstop; i = i + 1) begin
        #(BAUD);
        if (rx !== 1'b1) begin
          errors = errors + 1;
          $display("%0t UART-RX: stop bit %0d not high", $time, i);
        end
      end
    end
  endtask
endmodule

// ---------------------------------------------------------------------------
// SPI master: CPOL = idle level; CPHA = 0 samples on leading edge,
// CPHA = 1 samples on trailing edge. MSB-first, CS_N framed.
// ---------------------------------------------------------------------------
module spi_master (output reg sclk, output reg mosi, input miso,
                   output reg cs_n, output reg [31:0] errors);
  parameter CPOL = 0;
  parameter CPHA = 0;
  parameter HALF = 500; // ns half period
  integer i;
  reg [7:0] rxw;
  initial begin sclk = CPOL; mosi = 1'b0; cs_n = 1'b1; errors = 0; end
  task clear_errors; begin errors = 0; end endtask
  // check_en = 1 compares received bits against rx_exp.
  task xfer;
    input [7:0] tx;
    input [7:0] rx_exp;
    input integer nbits;   // <= 8
    input integer check_en;
    output [7:0] rx_got;
    begin
      rxw = 8'h00; cs_n = 1'b0; #(HALF);
      for (i = nbits - 1; i >= 0; i = i - 1) begin
        if (CPHA == 0) begin
          mosi = tx[i]; #(HALF);
          sclk = ~CPOL; #(HALF/2); rxw[i] = miso; #(HALF - HALF/2);
          sclk = CPOL;
        end else begin
          sclk = ~CPOL; #(HALF);
          mosi = tx[i]; #(HALF/2);
          sclk = CPOL; #(1); rxw[i] = miso; #(HALF - HALF/2 - 1);
        end
      end
      #(HALF); cs_n = 1'b1; #(HALF);
      rx_got = rxw;
      if (check_en && rxw !== rx_exp) begin
        errors = errors + 1;
        $display("%0t SPI: rx mismatch got %h exp %h (CPOL=%0d CPHA=%0d)",
                 $time, rxw, rx_exp, CPOL, CPHA);
      end
    end
  endtask
endmodule

// ---------------------------------------------------------------------------
// I2C master, open-drain. Wire sda/scl as `wand` with pullups in the tb.
// Handles slave clock stretching on every SCL high phase (bounded wait).
// ---------------------------------------------------------------------------
module i2c_master (inout sda, inout scl, output reg [31:0] errors);
  parameter HALF = 2500;         // ns half period (100 kHz)
  parameter STRETCH_MAX = 20000; // max HALF/10 steps waiting for SCL high
  reg sda_oe, scl_oe;
  assign sda = sda_oe ? 1'b0 : 1'bz;
  assign scl = scl_oe ? 1'b0 : 1'bz;
  integer k;
  initial begin sda_oe = 0; scl_oe = 0; errors = 0; end
  task clear_errors; begin errors = 0; end endtask
  // Release SCL and wait until it actually rises (stretch-aware).
  task scl_up;
    begin : sblk
      scl_oe = 0; k = 0;
      while (scl !== 1'b1) begin
        #(HALF/10); k = k + 1;
        if (k > STRETCH_MAX) begin
          errors = errors + 1;
          $display("%0t I2C: SCL stretch timeout", $time);
          disable sblk;
        end
      end
    end
  endtask
  task start;
    begin
      sda_oe = 0; scl_oe = 0; #(HALF);
      sda_oe = 1; #(HALF);
      scl_oe = 1;
    end
  endtask
  task stop;
    begin
      sda_oe = 1; scl_oe = 1; #(HALF/2);
      scl_up; #(HALF/2);
      sda_oe = 0; #(HALF);
    end
  endtask
  task wr_bit;
    input b;
    begin sda_oe = ~b; #(HALF/2); scl_up; #(HALF); scl_oe = 1; #(HALF/2); end
  endtask
  task rd_bit;
    output b;
    begin
      sda_oe = 0; #(HALF/2); scl_up; #(HALF/2); b = sda; #(HALF/2);
      scl_oe = 1; #(HALF/2);
    end
  endtask
  // Returns ack (0 = ACK by slave). ack_exp = 0 normally; mismatch -> error.
  task wr_byte;
    input [7:0] data;
    input ack_exp;
    output ack;
    integer i;
    begin
      for (i = 7; i >= 0; i = i - 1) wr_bit(data[i]);
      rd_bit(ack);
      if (ack !== ack_exp) begin
        errors = errors + 1;
        $display("%0t I2C: ACK mismatch got %b exp %b (data %h)",
                 $time, ack, ack_exp, data);
      end
    end
  endtask
  // ack_send = 0 to ACK (more bytes wanted), 1 to NACK (last byte).
  task rd_byte;
    output [7:0] data;
    input ack_send;
    integer i;
    reg b;
    begin
      data = 8'h00;
      for (i = 7; i >= 0; i = i - 1) begin rd_bit(b); data[i] = b; end
      wr_bit(ack_send);
    end
  endtask
endmodule

// ---------------------------------------------------------------------------
// JTAG master. TDO sampled mid high-phase (TDO changes on TCK falling).
// Standard TMS sequences: reset = 5x TMS=1; RTI->Shift-DR = 1,0,0;
// RTI->Shift-IR = 1,1,0,0. Shift exits through Exit1 with the last bit.
// ---------------------------------------------------------------------------
module jtag_master (output reg tck, output reg tms, output reg tdi,
                    input tdo, output reg [31:0] errors);
  parameter HALF = 500; // ns half period
  integer i;
  reg got;
  initial begin tck = 0; tms = 1; tdi = 0; errors = 0; end
  task clear_errors; begin errors = 0; end endtask
  // One TCK cycle with TMS/TDI set up; returns sampled TDO.
  task step;
    input tms_in;
    input tdi_in;
    output tdo_got;
    begin
      tms = tms_in; tdi = tdi_in; #(HALF);
      tck = 1; #(HALF/2); tdo_got = tdo; #(HALF - HALF/2);
      tck = 0;
    end
  endtask
  task reset;
    begin for (i = 0; i < 5; i = i + 1) step(1'b1, 1'b0, got); end
  endtask
  task goto_shift_dr;
    begin
      step(1'b1, 1'b0, got); // RTI -> Select-DR
      step(1'b0, 1'b0, got); // Select-DR -> Capture-DR
      step(1'b0, 1'b0, got); // Capture-DR -> Shift-DR
    end
  endtask
  task goto_shift_ir;
    begin
      step(1'b1, 1'b0, got); // RTI -> Select-DR
      step(1'b1, 1'b0, got); // Select-DR -> Select-IR
      step(1'b0, 1'b0, got); // Select-IR -> Capture-IR
      step(1'b0, 1'b0, got); // Capture-IR -> Shift-IR
    end
  endtask
  // Shift nbits LSB-first; last bit exits with TMS=1, then Update -> RTI.
  // mask[i]=0 skips comparison of bit i.
  task shift;
    input [255:0] tdi_vec;
    input [255:0] tdo_exp;
    input [255:0] mask;
    input integer nbits; // <= 256
    begin : shblk
      reg [255:0] gotw;
      integer j;
      gotw = 256'h0;
      for (j = 0; j < nbits; j = j + 1) begin
        if (j == nbits - 1) step(1'b1, tdi_vec[j], got); // -> Exit1
        else step(1'b0, tdi_vec[j], got);
        gotw[j] = got;
      end
      step(1'b1, 1'b0, got); // Exit1 -> Update
      step(1'b0, 1'b0, got); // Update -> RTI
      for (j = 0; j < nbits; j = j + 1)
        if (mask[j] && gotw[j] !== tdo_exp[j]) begin
          errors = errors + 1;
          $display("%0t JTAG: TDO bit %0d got %b exp %b", $time, j,
                   gotw[j], tdo_exp[j]);
        end
    end
  endtask
endmodule

// ---------------------------------------------------------------------------
// USB low-speed packet transmitter. Line state: J = (DP0,DM1), K = (DP1,DM0).
// Cells use change-then-hold: symbol driven, held BIT_T. SYNC = KJKJKJKK
// (driven symbols, not NRZI). PID/data/CRC use NRZI (0 = transition) with
// bit stuffing: after six consecutive 1s a 0 (extra transition) is inserted.
// EOP = SE0 SE0 J. Bus idles at J.
// ---------------------------------------------------------------------------
module usb_ls_tx (output reg dp, output reg dm);
  parameter BIT_T = 666667; // ns per bit at 1.5 Mb/s
  integer ones, i, nb;
  reg line; // 1 = J, 0 = K
  task drive;
    begin dp = ~line; dm = line; end
  endtask
  initial begin line = 1'b1; drive; end
  task pkt_start; begin ones = 0; end endtask
  // Drive one symbol cell.
  task put_sym;
    input j;
    begin line = j; drive; #(BIT_T); end
  endtask
  // SYNC field: K J K J K J K K.
  task send_sync;
    begin
      put_sym(0); put_sym(1); put_sym(0); put_sym(1);
      put_sym(0); put_sym(1); put_sym(0); put_sym(0);
    end
  endtask
  // One NRZI data bit with stuff counting.
  task send_bit_nrzi;
    input b;
    begin
      if (b == 1'b1) begin
        if (ones == 5) begin
          #(BIT_T);          // 6th consecutive one holds the line
          line = ~line; drive; #(BIT_T); // stuffed 0: extra transition
          ones = 0;
        end else begin
          ones = ones + 1; #(BIT_T);
        end
      end else begin
        line = ~line; drive; #(BIT_T);
        ones = 0;
      end
    end
  endtask
  task send_byte_lsb;
    input [7:0] b;
    begin for (i = 0; i < 8; i = i + 1) send_bit_nrzi(b[i]); end
  endtask
  task send_pid;
    input [3:0] pid;
    begin send_byte_lsb({~pid, pid}); end
  endtask
  task send_eop;
    begin
      dp = 0; dm = 0; #(2*BIT_T); // SE0 x2
      line = 1'b1; drive; #(BIT_T); // J x1, bus back to idle
    end
  endtask
  // IN/OUT/SETUP/SOF token: SYNC + PID + ADDR[6:0] + EP[3:0] + CRC5 + EOP.
  task send_token;
    input [3:0] pid;
    input [6:0] addr;
    input [3:0] ep;
    reg [10:0] field;
    reg [4:0] crc;
    begin
      field = {ep, addr}; // field[0] = addr[0], transmitted first
      crc = usb_crc5_11(field);
      pkt_start; send_sync; send_pid(pid);
      for (i = 0; i < 11; i = i + 1) send_bit_nrzi(field[i]);
      for (i = 0; i < 5; i = i + 1) send_bit_nrzi(crc[i]);
      send_eop;
    end
  endtask
  // DATA0/DATA1: SYNC + PID + payload + CRC16 + EOP.
  task send_data;
    input [3:0] pid;
    input [2047:0] payload; // payload[7:0] = first byte
    input [8:0] nbytes;    // <= 8 for LS (<= 256 here)
    reg [15:0] crc;
    begin
      crc = usb_crc16_n(payload, nbytes);
      pkt_start; send_sync; send_pid(pid);
      for (nb = 0; nb < nbytes; nb = nb + 1)
        send_byte_lsb((payload >> (nb*8)) & 8'hFF);
      send_byte_lsb(crc & 8'hFF);
      send_byte_lsb((crc >> 8) & 8'hFF);
      send_eop;
    end
  endtask
endmodule

// ---------------------------------------------------------------------------
// USB low-speed packet checker. Syncs to the first transition out of idle J,
// verifies SYNC, NRZI-decodes with de-stuffing, then checks PID complement,
// token fields + CRC5 or payload + CRC16, and EOP (SE0 SE0 J).
// ---------------------------------------------------------------------------
module usb_ls_rx (input dp, input dm, output reg [31:0] errors);
  parameter BIT_T = 666667;
  parameter SYNC_WAIT_MAX = 1000000; // BIT_T/100 steps waiting for a packet
  integer i, k, ones;
  reg prev, bitv, t;
  // Symbol: 01 = J, 00 = K, 10 = SE0, 11 = illegal/other.
  function [1:0] sym;
    input dpp, dmm;
    begin
      if (dpp == 1'b0 && dmm == 1'b1) sym = 2'b01;
      else if (dpp == 1'b1 && dmm == 1'b0) sym = 2'b00;
      else if (dpp == 1'b0 && dmm == 1'b0) sym = 2'b10;
      else sym = 2'b11;
    end
  endfunction
  initial errors = 0;
  task clear_errors; begin errors = 0; end endtask
  task wait_packet;
    begin : wblk
      k = 0;
      while (dp === 1'b0 && dm === 1'b1) begin // idle J
        #(BIT_T/100); k = k + 1;
        if (k > SYNC_WAIT_MAX) begin
          errors = errors + 1;
          $display("%0t USB: no packet (still idle J)", $time);
          disable wblk;
        end
      end
    end
  endtask
  // NRZI-decode one cell (already aligned); handles de-stuffing.
  // Returns stuffed=1 if this cell was the inserted stuff bit (drop it).
  task nrzi_bit;
    output b;
    output stuffed;
    reg [1:0] s;
    begin
      #(BIT_T); s = sym(dp, dm);
      if (s == 2'b01) begin b = (prev == 1'b1); stuffed = 0; prev = 1'b1; end
      else if (s == 2'b00) begin b = (prev == 1'b0); stuffed = 0; prev = 1'b0; end
      else begin
        b = 1'b0; stuffed = 0;
        errors = errors + 1;
        $display("%0t USB: SE0/SE1 inside packet", $time);
      end
    end
  endtask
  task check_sync;
    integer j;
    reg [1:0] s;
    begin : yblk
      wait_packet; // returns at first edge out of idle J
      #(BIT_T/2); // mid of first SYNC cell
      // Expect K J K J K J K K.
      for (j = 0; j < 8; j = j + 1) begin
        if (j != 0) #(BIT_T);
        s = sym(dp, dm);
        t = (j == 7) ? 1'b0 : ((j % 2) == 0 ? 1'b0 : 1'b1);
        if (!((s == 2'b01 && t == 1'b1) || (s == 2'b00 && t == 1'b0))) begin
          errors = errors + 1;
          $display("%0t USB: SYNC bit %0d wrong (dp=%b dm=%b)", $time, j, dp, dm);
        end
      end
      prev = 1'b0; // SYNC ends at K
      ones = 0;
    end
  endtask
  // Get next de-stuffed data bit into b (drops stuff bits).
  task get_bit;
    output b;
    begin : gblk
      reg st, stuffb;
      forever begin
        nrzi_bit(b, st);
        if (b == 1'b1) begin
          ones = ones + 1;
          if (ones == 6) begin
            // b is the 6th consecutive one: return it, swallow the
            // stuff cell (must be a 0/transition) with no extra data.
            nrzi_bit(stuffb, st);
            if (stuffb == 1'b1) begin
              errors = errors + 1;
              $display("%0t USB: bit-stuff violation (7 ones)", $time);
            end
            ones = 0;
            disable gblk;
          end else begin disable gblk; end
        end else begin
          ones = 0; disable gblk;
        end
      end
    end
  endtask
  task check_pid;
    output [3:0] pid;
    reg [7:0] w;
    begin : pblk
      integer j;
      for (j = 0; j < 8; j = j + 1) begin get_bit(w[j]); end
      pid = w[3:0];
      if (w[7:4] !== ~pid) begin
        errors = errors + 1;
        $display("%0t USB: PID complement error byte %h", $time, w);
      end
    end
  endtask
  task check_eop;
    begin : eblk
      integer j;
      for (j = 0; j < 2; j = j + 1) begin
        #(BIT_T);
        if (!(dp === 1'b0 && dm === 1'b0)) begin
          errors = errors + 1;
          $display("%0t USB: EOP SE0 byte %0d missing", $time, j);
        end
      end
      #(BIT_T);
      if (!(dp === 1'b0 && dm === 1'b1)) begin
        errors = errors + 1;
        $display("%0t USB: EOP closing J missing", $time);
      end
    end
  endtask
  task expect_token;
    input [3:0] pid_exp;
    input [6:0] addr_exp;
    input [3:0] ep_exp;
    reg [3:0] pid;
    reg [10:0] field;
    reg [4:0] crc_got, crc_want;
    integer j;
    begin
      check_sync; check_pid(pid);
      if (pid !== pid_exp) begin
        errors = errors + 1;
        $display("%0t USB: token PID got %h exp %h", $time, pid, pid_exp);
      end
      field = 11'h0;
      for (j = 0; j < 11; j = j + 1) get_bit(field[j]);
      if (field[6:0] !== addr_exp) begin
        errors = errors + 1;
        $display("%0t USB: token ADDR got %h exp %h", $time, field[6:0], addr_exp);
      end
      if (field[10:7] !== ep_exp) begin
        errors = errors + 1;
        $display("%0t USB: token EP got %h exp %h", $time, field[10:7], ep_exp);
      end
      crc_got = 5'h0;
      for (j = 0; j < 5; j = j + 1) get_bit(crc_got[j]);
      crc_want = usb_crc5_11(field);
      if (crc_got !== crc_want) begin
        errors = errors + 1;
        $display("%0t USB: token CRC5 got %h exp %h", $time, crc_got, crc_want);
      end
      check_eop;
    end
  endtask
  task expect_data;
    input [3:0] pid_exp;
    input [2047:0] payload_exp;
    input [8:0] nbytes_exp;
    reg [3:0] pid;
    reg [2047:0] payload;
    reg [15:0] crc_got, crc_want;
    integer j, kk;
    begin
      check_sync; check_pid(pid);
      if (pid !== pid_exp) begin
        errors = errors + 1;
        $display("%0t USB: data PID got %h exp %h", $time, pid, pid_exp);
      end
      payload = 0;
      for (kk = 0; kk < nbytes_exp; kk = kk + 1)
        for (j = 0; j < 8; j = j + 1) get_bit(payload[kk*8 + j]);
      crc_got = 16'h0;
      for (j = 0; j < 16; j = j + 1) get_bit(crc_got[j]);
      crc_want = usb_crc16_n(payload, nbytes_exp);
      if (crc_got !== crc_want) begin
        errors = errors + 1;
        $display("%0t USB: data CRC16 got %h exp %h", $time, crc_got, crc_want);
      end
      for (kk = 0; kk < nbytes_exp; kk = kk + 1)
        if (((payload >> (kk*8)) & 8'hFF) !== ((payload_exp >> (kk*8)) & 8'hFF)) begin
          errors = errors + 1;
          $display("%0t USB: data byte %0d got %h exp %h", $time, kk,
                   (payload >> (kk*8)) & 8'hFF, (payload_exp >> (kk*8)) & 8'hFF);
        end
      check_eop;
    end
  endtask
endmodule

// ---------------------------------------------------------------------------
// 10BASE-T logical transmitter: differential pair, Manchester per bit
// (1 = high first half, 0 = low first half), preamble 7x55 + SFD D5,
// payload bytes LSB-first, IEEE CRC32 FCS LSB-first. Logical idle = 0,0
// (no link pulses / TP_IDL modeled).
// ---------------------------------------------------------------------------
module eth10_tx (output reg tdp, output reg tdn);
  parameter HALF = 50; // ns half-bit at 10 Mb/s
  integer i, k;
  initial begin tdp = 0; tdn = 0; end
  task send_bit_man;
    input b;
    begin
      tdp = b; tdn = ~b; #(HALF);
      tdp = ~b; tdn = b; #(HALF);
    end
  endtask
  task send_byte_lsb;
    input [7:0] b;
    begin for (i = 0; i < 8; i = i + 1) send_bit_man(b[i]); end
  endtask
  // Full frame: preamble + SFD + dst + src + typ + data + FCS.
  task send_frame;
    input [47:0] dst; // dst[7:0] = first byte on wire
    input [47:0] src;
    input [15:0] typ;
    input [2047:0] data;
    input [8:0] nbytes; // <= 256
    reg [2047:0] body;
    reg [31:0] fcs;
    begin
      body = {data, typ, src, dst};
      fcs = eth_crc32_n(body, 14 + nbytes);
      for (k = 0; k < 7; k = k + 1) send_byte_lsb(8'h55);
      send_byte_lsb(8'hD5); // SFD
      send_byte_lsb(dst & 8'hFF);        send_byte_lsb((dst >> 8) & 8'hFF);
      send_byte_lsb((dst >> 16) & 8'hFF); send_byte_lsb((dst >> 24) & 8'hFF);
      send_byte_lsb((dst >> 32) & 8'hFF); send_byte_lsb((dst >> 40) & 8'hFF);
      send_byte_lsb(src & 8'hFF);        send_byte_lsb((src >> 8) & 8'hFF);
      send_byte_lsb((src >> 16) & 8'hFF); send_byte_lsb((src >> 24) & 8'hFF);
      send_byte_lsb((src >> 32) & 8'hFF); send_byte_lsb((src >> 40) & 8'hFF);
      send_byte_lsb(typ & 8'hFF); send_byte_lsb((typ >> 8) & 8'hFF);
      for (k = 0; k < nbytes; k = k + 1)
        send_byte_lsb((data >> (k*8)) & 8'hFF);
      send_byte_lsb(fcs & 8'hFF); send_byte_lsb((fcs >> 8) & 8'hFF);
      send_byte_lsb((fcs >> 16) & 8'hFF); send_byte_lsb((fcs >> 24) & 8'hFF);
      tdp = 0; tdn = 0; #(4*HALF); // quiet gap
    end
  endtask
endmodule

// ---------------------------------------------------------------------------
// 10BASE-T logical receiver: checks preamble/SFD, decodes Manchester
// (second half must complement the first), reassembles bytes LSB-first,
// verifies IEEE CRC32 and compares header + payload.
// ---------------------------------------------------------------------------
module eth10_rx (input tdp, input tdn, output reg [31:0] errors);
  parameter HALF = 50;
  parameter PRE_WAIT_MAX = 1000000;
  integer i, k;
  reg fh, sh;
  initial errors = 0;
  task clear_errors; begin errors = 0; end endtask
  // Sample one Manchester bit into b (1 = high first half).
  task get_bit;
    output b;
    begin : mblk
      fh = tdp; #(HALF); sh = tdp; #(HALF);
      if (sh !== ~fh) begin
        errors = errors + 1;
        $display("%0t ETH10: Manchester mid-bit violation", $time);
      end
      b = fh;
    end
  endtask
  task get_byte_lsb;
    output [7:0] b;
    begin for (i = 0; i < 8; i = i + 1) get_bit(b[i]); end
  endtask
  task expect_frame;
    input [47:0] dst_exp;
    input [47:0] src_exp;
    input [15:0] typ_exp;
    input [2047:0] data_exp;
    input [8:0] nbytes_exp;
    reg [7:0] b;
    reg [2047:0] body;
    reg [31:0] fcs_got, fcs_want;
    begin : fblk
      k = 0;
      while (tdp !== 1'b1 || tdn !== 1'b0) begin // wait for preamble '1'
        #(HALF/5); k = k + 1;
        if (k > PRE_WAIT_MAX) begin
          errors = errors + 1;
          $display("%0t ETH10: no preamble", $time);
          disable fblk;
        end
      end
      #(HALF/2); // mid of first half-bit
      // Preamble: 56 alternating bits starting with 1 (first bit already
      // aligned: consume it, then check the remaining 55 + SFD).
      get_bit(b[0]);
      if (b[0] !== 1'b1) begin
        errors = errors + 1;
        $display("%0t ETH10: preamble first bit not 1", $time);
      end
      for (k = 1; k < 56; k = k + 1) begin
        get_bit(b[0]);
        if (b[0] !== ((k % 2) == 0 ? 1'b1 : 1'b0)) begin
          errors = errors + 1;
          $display("%0t ETH10: preamble bit %0d wrong", $time, k);
        end
      end
      get_byte_lsb(b);
      if (b !== 8'hD5) begin
        errors = errors + 1;
        $display("%0t ETH10: SFD got %h exp D5", $time, b);
      end
      body = 0;
      for (k = 0; k < 14 + nbytes_exp; k = k + 1) begin
        get_byte_lsb(b); body = body | ({2040'h0, b} << (k*8));
      end
      fcs_got = 0;
      for (k = 0; k < 4; k = k + 1) begin
        get_byte_lsb(b); fcs_got = fcs_got | ({24'h0, b} << (k*8));
      end
      fcs_want = eth_crc32_n(body, 14 + nbytes_exp);
      if (fcs_got !== fcs_want) begin
        errors = errors + 1;
        $display("%0t ETH10: FCS got %h exp %h", $time, fcs_got, fcs_want);
      end
      if ((body & 48'hFFFFFFFFFFFF) !== dst_exp) begin
        errors = errors + 1;
        $display("%0t ETH10: DST mismatch", $time);
      end
      if (((body >> 48) & 48'hFFFFFFFFFFFF) !== src_exp) begin
        errors = errors + 1;
        $display("%0t ETH10: SRC mismatch", $time);
      end
      if (((body >> 96) & 16'hFFFF) !== typ_exp) begin
        errors = errors + 1;
        $display("%0t ETH10: TYPE mismatch", $time);
      end
      for (k = 0; k < nbytes_exp; k = k + 1)
        if (((body >> (112 + k*8)) & 8'hFF) !== ((data_exp >> (k*8)) & 8'hFF)) begin
          errors = errors + 1;
          $display("%0t ETH10: data byte %0d mismatch", $time, k);
        end
    end
  endtask
endmodule

// ---------------------------------------------------------------------------
// CAN node (11-bit standard frames): dominant 0 driven, recessive released.
// Wire `bus` with a pullup in the tb (recessive = 1). Bit order on the wire:
// SOF(0), ID[10:0] MSB-first, RTR, IDE(0), r0(0), DLC[3:0], data bytes
// MSB-first (byte 0 first), CRC15 MSB-first, CRC-delim(1), ACK slot, ACK
// delim(1), EOF(7 ones), intermission(3 ones). Bit stuffing (after 5 equal
// bits) applies to SOF..CRC only. The receiver drives the ACK slot dominant
// when the CRC passes. The transmitter samples the bus while sending ID+RTR
// and flags arb_lost if it sent recessive but read dominant.
// ---------------------------------------------------------------------------
module can_node (inout bus, output reg arb_lost, output reg [31:0] errors);
  parameter BIT_T = 1000; // ns per bit
  parameter SOF_WAIT_MAX = 100000; // BIT_T/10 steps waiting for SOF
  reg oe; // 1 = drive dominant 0
  assign bus = oe ? 1'b0 : 1'bz;
  integer i, k, ones;
  reg [14:0] crc_acc;
  reg b, bitv;
  reg last_tx_bit, last_rx_bit; // bit-stuff run history (module-level: persists)
  initial begin
    oe = 0; arb_lost = 0; errors = 0;
    last_tx_bit = 1'b1; last_rx_bit = 1'b1;
  end
  task clear_errors; begin errors = 0; arb_lost = 0; end endtask
  // CRC15 accumulate one wire-order bit (MSB-first domain).
  task crc_feed;
    input bit_in;
    begin
      crc_acc = ((crc_acc << 1) & 15'h7FFF)
                ^ ((((crc_acc >> 14) & 1'b1) ^ bit_in) ? 15'h4599 : 15'h0000);
    end
  endtask
  // Raw (pre-stuff) bit transmit with arbitration sampling when arb != 0.
  // arb = 1 during ID+RTR: loss sets arb_lost and aborts via disable.
  task tx_raw;
    input bit_in;
    input arb;
    begin : tblk
      oe = ~bit_in; #(BIT_T/2);
      if (arb && bit_in == 1'b1 && bus !== 1'b1) begin
        arb_lost = 1; oe = 0; #(BIT_T/2);
        disable tblk;
      end
      #(BIT_T/2); oe = 0;
    end
  endtask
  // Stuffed transmit over SOF..CRC (insert complementary bit after 5 equal).
  task tx_stuffed;
    input bit_in;
    input arb;
    begin : sblk
      tx_raw(bit_in, arb);
      if (arb_lost) disable sblk;
      if (bit_in == last_tx_bit) begin
        ones = ones + 1;
        if (ones == 4) begin
          tx_raw(~last_tx_bit, 0);
          last_tx_bit = ~last_tx_bit;
          ones = 0;
        end
      end else begin last_tx_bit = bit_in; ones = 0; end
    end
  endtask
  task tx_frame;
    input [10:0] id;
    input rtr;
    input [3:0] dlc;      // 0..8
    input [63:0] data;    // data[63:56] = first byte
    output acked;
    reg [127:0] crcbits;
    reg [14:0] crc;
    integer n, j;
    begin : fblk
      acked = 0; arb_lost = 0;
      crc_acc = 0; last_tx_bit = 1'b0; ones = 0;
      // SOF (dominant). last=0/ones=0 seeds the run so SOF counts toward it.
      crcbits = 0; n = 0;
      tx_raw(1'b0, 0);
      crc_feed(1'b0); crcbits = (crcbits << 1) | 1'b0; n = n + 1;
      for (j = 10; j >= 0; j = j - 1) begin
        tx_stuffed(id[j], 1);
        if (arb_lost) disable fblk;
        crc_feed(id[j]); crcbits = (crcbits << 1) | id[j]; n = n + 1;
      end
      tx_stuffed(rtr, 1);
      if (arb_lost) disable fblk;
      crc_feed(rtr); crcbits = (crcbits << 1) | rtr; n = n + 1;
      tx_stuffed(1'b0, 0); crc_feed(1'b0); crcbits = (crcbits << 1) | 1'b0; n = n + 1; // IDE
      tx_stuffed(1'b0, 0); crc_feed(1'b0); crcbits = (crcbits << 1) | 1'b0; n = n + 1; // r0
      for (j = 3; j >= 0; j = j - 1) begin
        tx_stuffed(dlc[j], 0);
        crc_feed(dlc[j]); crcbits = (crcbits << 1) | dlc[j]; n = n + 1;
      end
      for (i = 0; i < dlc; i = i + 1)
        for (j = 7; j >= 0; j = j - 1) begin
          b = (data >> (56 - i*8 + j)) & 1'b1;
          tx_stuffed(b, 0);
          crc_feed(b); crcbits = (crcbits << 1) | b; n = n + 1;
        end
      crc = can_crc15_n(crcbits, n);
      for (j = 14; j >= 0; j = j - 1) tx_stuffed(crc[j], 0);
      tx_raw(1'b1, 0); // CRC delimiter (no stuffing from here on)
      oe = 0; #(BIT_T/2); // ACK slot: release, sample mid-bit
      if (bus === 1'b0) acked = 1;
      #(BIT_T/2);
      tx_raw(1'b1, 0); // ACK delimiter
      for (j = 0; j < 7; j = j + 1) tx_raw(1'b1, 0); // EOF
      for (j = 0; j < 3; j = j + 1) tx_raw(1'b1, 0); // intermission
    end
  endtask
  // Receive one raw bit (releases bus, samples mid-bit).
  task rx_raw;
    output b;
    begin oe = 0; #(BIT_T/2); b = bus; #(BIT_T/2); end
  endtask
  // De-stuffed receive over SOF..CRC; sets crc_err on 6-equal violation.
  task rx_data_bit;
    output b;
    output crc_err;
    begin : dblk
      rx_raw(b);
      crc_err = 0;
      if (b == last_rx_bit) begin
        ones = ones + 1;
        if (ones == 4) begin
          rx_raw(bitv); // stuff bit: must be complementary
          if (bitv == last_rx_bit) begin
            crc_err = 1; // 6 equal: stuff violation
          end
          // Mirror the transmitter: the run restarts after the stuff
          // bit, so the next data bit behaves like a fresh run.
          last_rx_bit = ~last_rx_bit;
          ones = 0;
        end
      end else begin last_rx_bit = b; ones = 0; end
    end
  endtask
  task rx_frame;
    input [10:0] id_exp;
    input rtr_exp;
    input [3:0] dlc_exp;
    input [63:0] data_exp;
    reg [10:0] id_got;
    reg rtr_got, ide_got, r0_got;
    reg [3:0] dlc_got;
    reg [63:0] data_got;
    reg [127:0] crcbits;
    reg [14:0] crc_got, crc_want;
    reg serr;
    integer n, j;
    begin : rblk
      k = 0;
      while (bus !== 1'b0) begin // wait for SOF
        #(BIT_T/10); k = k + 1;
        if (k > SOF_WAIT_MAX) begin
          errors = errors + 1;
          $display("%0t CAN: no SOF", $time);
          disable rblk;
        end
      end
      crc_acc = 0; ones = 0; crcbits = 0; n = 0;
      rx_data_bit(b, serr); // SOF
      if (b !== 1'b0 || serr) begin
        errors = errors + 1;
        $display("%0t CAN: SOF error", $time);
      end
      crc_feed(1'b0); crcbits = 0; n = 0;
      last_rx_bit = 1'b0; ones = 0; // SOF seeds the de-stuff run
      id_got = 0;
      for (j = 10; j >= 0; j = j - 1) begin
        rx_data_bit(b, serr);
        if (serr) begin errors = errors + 1; $display("%0t CAN: stuff error in ID", $time); end
        id_got[j] = b; crc_feed(b); crcbits = (crcbits << 1) | b; n = n + 1;
      end
      rx_data_bit(rtr_got, serr); crc_feed(rtr_got);
      crcbits = (crcbits << 1) | rtr_got; n = n + 1;
      rx_data_bit(ide_got, serr); crc_feed(ide_got);
      crcbits = (crcbits << 1) | ide_got; n = n + 1;
      rx_data_bit(r0_got, serr); crc_feed(r0_got);
      crcbits = (crcbits << 1) | r0_got; n = n + 1;
      if (ide_got !== 1'b0 || r0_got !== 1'b0) begin
        errors = errors + 1;
        $display("%0t CAN: IDE/r0 not 0 (extended frames unsupported)", $time);
      end
      dlc_got = 0;
      for (j = 3; j >= 0; j = j - 1) begin
        rx_data_bit(b, serr); dlc_got[j] = b; crc_feed(b);
        crcbits = (crcbits << 1) | b; n = n + 1;
      end
      if (dlc_got > 4'd8) begin
        errors = errors + 1;
        $display("%0t CAN: DLC %0d > 8", $time, dlc_got);
        dlc_got = 8;
      end
      data_got = 0;
      for (i = 0; i < dlc_got; i = i + 1)
        for (j = 7; j >= 0; j = j - 1) begin
          rx_data_bit(b, serr);
          data_got[56 - i*8 + j] = b; crc_feed(b);
          crcbits = (crcbits << 1) | b; n = n + 1;
        end
      crc_got = 0;
      for (j = 14; j >= 0; j = j - 1) begin
        rx_data_bit(b, serr); crc_got[j] = b;
      end
      crc_want = can_crc15_n(crcbits, n);
      rx_raw(b); // CRC delimiter must be recessive
      if (b !== 1'b1) begin
        errors = errors + 1;
        $display("%0t CAN: CRC delimiter not recessive", $time);
      end
      if (crc_got !== crc_want) begin
        errors = errors + 1;
        $display("%0t CAN: CRC15 got %h exp %h", $time, crc_got, crc_want);
      end else begin
        oe = 1; #(BIT_T); oe = 0; // ACK slot: dominant, then release
      end
      rx_raw(b); // ACK delimiter recessive
      if (b !== 1'b1) begin
        errors = errors + 1;
        $display("%0t CAN: ACK delimiter not recessive", $time);
      end
      for (j = 0; j < 7; j = j + 1) begin
        rx_raw(b); // EOF all recessive
        if (b !== 1'b1) begin
          errors = errors + 1;
          $display("%0t CAN: EOF bit %0d not recessive", $time, j);
        end
      end
      if (id_got !== id_exp) begin
        errors = errors + 1;
        $display("%0t CAN: ID got %h exp %h", $time, id_got, id_exp);
      end
      if (rtr_got !== rtr_exp) begin
        errors = errors + 1;
        $display("%0t CAN: RTR mismatch", $time);
      end
      if (dlc_got !== dlc_exp) begin
        errors = errors + 1;
        $display("%0t CAN: DLC got %0d exp %0d", $time, dlc_got, dlc_exp);
      end
      for (i = 0; i < dlc_exp; i = i + 1)
        if (((data_got >> (56 - i*8)) & 8'hFF) !== ((data_exp >> (56 - i*8)) & 8'hFF)) begin
          errors = errors + 1;
          $display("%0t CAN: data byte %0d mismatch", $time, i);
        end
    end
  endtask
endmodule

`endif // PE256_CHECKERS_VH
