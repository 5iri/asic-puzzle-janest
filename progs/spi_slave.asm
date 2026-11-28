; pe256/progs_v2/spi_slave.asm -- SPI slave (CKEXT), MSB-first, CPOL=0/CPHA=0.
;
; Pins: P4=SCK in (CK_PIN, CKEXT, FASTIN), P5=MOSI in (IN_PIN, FASTIN),
;       P6=MISO out (OUT_PIN), P7=CS_n in.
; Host CFG (both clocks; external SCK timed as synchronous I/O):
;   CFG1: OUT_PIN=6, IN_PIN=5, CK_PIN=4, MSB_FIRST=1, CODEC=NRZ(0), CKEXT=1
;   CFG2: FASTIN bits 4+5 (SCK edge detect + MOSI capture use the wire)
;   CFG5: CODE_TOP=16, WDT=0
; Byte 0x3C from DATA; received byte -> word rxb lane 0. mbox: 0x00 ok.
; Halves are delimited by observed SCK edges (DELAY ignored); the stall
; watchdog bounds the waits. CKEXT has no static slot: no .budget line, the
; test verifies the control gaps against the peer SCK rate dynamically.

        .code_top 16
        .org 0x00
        set.z oe_on 0x40        ; drive MISO only
        ldi ph, 0x01
        ldi bp0, 0x00           ; BP0 = 0x100 (TX byte)
        ldi bp1, 0x04           ; BP1 = 0x104 (RX byte)
        sys msgsel 4, 0         ; SENDs to host
        ld sr, [bp0+0]          ; SR = response byte (preload before CS)
        wait pin 7 == 0 d 0     ; CS_n low
        shift o i k n8 d 0      ; 8 bits timed by external SCK
        sys end                 ; queued before the blocking take
        mov x, rxb
        st x, [bp1+0]
        wait pin 7 == 1 d 0     ; CS_n high again
        sys end
        ldi msg, 0x00
        sys halt

        .dorg 0x40
txb:    .dword 0x3C
rxb:    .dword 0x00
