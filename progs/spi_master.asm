; pe256/progs_v2/spi_master.asm -- SPI master, MSB-first, SCK at Fclk/2, gapless.
;
; Pins: P0=MOSI (OUT_PIN), P1=MISO (IN_PIN, FASTIN), P2=SCK (CK_PIN, K),
;       P3=CS_n (SIDE_PIN, active low).
; Host CFG (per clock and mode; CPOL/CPHA in CFG1, DIV=0 both clocks):
;   60/120 MHz: DIV=0, DELAY=0, SP=0, ISKEW=0 (half = 1 clk; timed capture)
;   CFG1: OUT_PIN=0, IN_PIN=1, CK_PIN=2, SIDE_PIN=3, MSB_FIRST=1, CODEC=NRZ(0)
;   CFG2: FASTIN bit1 (MISO)
;   CFG5: CODE_TOP=16, WDT=0
; Duplex 0x96/0x3C against alternating MISO in all four CPOL/CPHA modes.
; One gapless n8 K op. CS is driven through SIDE so POE/POUT/CS/SCK all take
; effect atomically at the SHIFT activation (no SCK setup glitch): the K
; engine owns SCK from the first half-clock. END is queued before the
; blocking RXB take; CS is raised through SET.Z merged into the second END.
; mbox to host: 0x00 ok.

        .code_top 16
        .budget 2 2
        .org 0x00
        set.z oe_on 0x0D        ; POE for MOSI/SCK/CS (POUT reset = idle high)
        ldi ph, 0x01
        ldi bp0, 0x00           ; BP0 = 0x100 (TX byte)
        ldi bp1, 0x04           ; BP1 = 0x104 (RX byte, word rxb lane 0)
        sys msgsel 4, 0         ; SENDs to host
        ld sr, [bp0+0]          ; SR = TX byte
        sys prefix side=low     ; CS_n low at the SHIFT activation boundary
        shift o i k n8 d 0      ; duplex 8 bits, SCK Fclk/2, first paced op
        sys end                 ; queued before the blocking RXB take
        mov x, rxb              ; RX byte (unblocks at last-bit commit)
        st x, [bp1+0]           ; store RX (R=1: X, no RXB stall)
        set.z high 0x08         ; CS_n high ...
        sys end                 ; ... applied at this END boundary
        ldi msg, 0x00
        sys halt

        .dorg 0x40
txb:    .dword 0x96
rxb:    .dword 0x00
