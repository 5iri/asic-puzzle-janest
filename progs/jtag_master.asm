; pe256/progs_v2/jtag_master.asm -- JTAG master, LSB-first, TCK Fclk/2, 7+1 TMS.
;
; Pins: P0=TCK (CK_PIN, K), P1=TMS (SIDE_PIN), P2=TDI (OUT_PIN),
;       P3=TDO (IN_PIN, FASTIN).
; Host CFG (both clocks; Fclk/2 K):
;   CFG1: OUT_PIN=2, IN_PIN=3, CK_PIN=0, SIDE_PIN=1, MSB_FIRST=0 (LSB first),
;     CODEC=NRZ(0), CPOL=0, CPHA=0, CKEXT=0
;   CFG1 DIV=0, DELAY=0, SP=0, ISKEW=0 (half = 1 clk; timed capture)
;   CFG2: FASTIN bit3 (TDO)
;   CFG5: CODE_TOP=16, WDT=0
; 7 bits with TMS low then 1 bit with TMS high (Exit1), back-to-back gapless
; K ops; TMS returns low via prefix merged into END. TDI byte 0xA5 from DATA;
; TDO bytes -> 0x104, 0x105. mbox to host: 0x00 ok.

        .code_top 16
        .budget 2 2
        .org 0x00
        set.z oe_on 0x07        ; drive TCK, TMS, TDI
        ldi ph, 0x01
        ldi bp0, 0x00           ; BP0 = 0x100 (TDI byte)
        ldi bp1, 0x04           ; BP1 = 0x104 (TDO bytes)
        sys msgsel 4, 0         ; SENDs to host
        ld sr, [bp0+0]          ; SR = TDI byte 0xA5
        sys prefix side=low     ; TMS low for the first 7 captures
        shift o i k n7 d 0      ; 7 bits, TMS low
        sys prefix side=high    ; TMS high only for the 8th capture
        shift o i k n1 d 0      ; 8th bit, TMS high (Exit1)
        sys prefix side=low     ; TMS low again ...
        sys end                 ; ... applied at this END boundary
        mov x, rxb              ; TDO byte 0 (7 bits)
        st x, [bp1+0]+
        mov x, rxb              ; TDO byte 1 (1 bit)
        st x, [bp1+0]+
        ldi msg, 0x00
        sys halt

        .dorg 0x40
tdi:    .dword 0xA5
tdo:    .dword 0x00
