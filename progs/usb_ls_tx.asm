; pe256/progs_v2/usb_ls_tx.asm -- USB low-speed DATA packet TX (D+/D-).
;
; Pins: P0=D+ (OUT_PIN), P1=D- (DIFF mate, OUT_PIN^1), both push-pull.
; Host CFG (per clock; 8 TQ/bit rows):
;   60 MHz:  DIV=4, DELAY=7, SP=4   -> 40 clks/bit (8 ticks x 5)
;   120 MHz: DIV=9, DELAY=7, SP=4   -> 80 clks/bit (8 ticks x 10)
;   CFG1: OUT_PIN=0, CODEC=NRZI(1), DIFF=1, MSB_FIRST=0,
;     RL_MAX=6, RL_ONES=1, CRCINV=1
;   CFG2: NRZI_INIT=1 (idle J: D+ high, seeded by RLCLR)
;   CFG5: CODE_TOP=32, WDT=0
; Packet: SYNC 0x80 + PID 0xC3 + DATA [0x3C, 0xF0] + CRC16-USB (SRC=crc).
; SYNC/PID use C=0 (excluded from CRC); DATA uses C=1; all use S=1 stuff.
; EOP = SE0 80 clks + J 40 clks via paced SETs (exact), then END + HALT.
; CRCLD record (POLY 0x80050000, SEED 0xFFFF0000, RES 0x800D0000) in DATA.
; TX bytes at 0x100..0x103. mbox to host: 0x00 ok.

        .code_top 32
        .budget 40 80
        .org 0x00
        set.z oe_on 0x03        ; drive D+/D-
        sys crcld 0x41          ; POLY/SEED/RES + LFSR <= SEED
        sys rlclr               ; NRZI level <= NRZI_INIT (J)
        ldi ph, 0x01
        ldi bp0, 0x00           ; BP0 = 0x100
        sys msgsel 4, 0         ; SENDs to host
        ld sr, [bp0+0]+         ; SYNC 0x80
        shift o n8 src=sr s d 7
        ld sr, [bp0+0]+         ; PID 0xC3
        shift o n8 src=sr s d 7
        ld sr, [bp0+0]+         ; DATA0
        shift o n8 src=sr c s d 7
        ld sr, [bp0+0]+         ; DATA1
        shift o n8 src=sr c s d 7
        shift o n8 src=crc s d 7 ; CRC lo
        shift o n8 src=crc s d 7 ; CRC hi
        set clr 0x03 d 6        ; EOP SE0 (35 clks)
        set clr 0x03 d 6        ; EOP SE0 (35 clks)
        set clr 0x03 d 1        ; EOP SE0 (10 clks) = 80 total
        set high 0x01 d 6       ; J for 35 clks (direct POUT, not NRZI)
        set high 0x01 d 0       ; J for 5 more = 40 total
        sys end
        ldi msg, 0x00
        sys halt

        .dorg 0x40
pkt:    .dword 0xF03CC380       ; bytes 80 C3 3C F0 (little-endian)
crcp:   .dword 0x80050000       ; POLY (CRC-16/USB, left-aligned)
crcs:   .dword 0xFFFF0000       ; SEED
crcr:   .dword 0x800D0000       ; RES
