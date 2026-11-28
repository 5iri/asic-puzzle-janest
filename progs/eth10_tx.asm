; pe256/progs_v2/eth10_tx.asm -- 10BASE-T TX (MAN + DIFF), 72-byte frame via STREAM.
;
; Pins: P0=TD+ (OUT_PIN), P1=TD- (DIFF mate, OUT_PIN^1), both push-pull.
; Host CFG (per clock; 10BASE-T MAN rows):
;   60 MHz:  DIV=0, DELAY=2, SP=1  -> half 3 clks, 6 clks/bit
;   120 MHz: DIV=0, DELAY=5, SP=3  -> half 6 clks, 12 clks/bit
;   CFG1: OUT_PIN=0, MSB_FIRST=0 (LSB first), CODEC=MAN(2), DIFF=1
;   CFG2: REL_HI=0x01 (recessive high on release)
;   CFG5: CODE_TOP=32, WDT=0
; Frame buffer at byte 0x100 (72 B = 7x preamble 0x55 + SFD 0xD5 + 60 B
; IEEE 802.3 frame + 4 B FCS, prepared by the host with zlib; FCS octets
; are bit-reversed per octet for LSB-first wire order). STREAM TX 72 bytes,
; then TP_IDL (TD+/TD- high >= 250 ns: 4x WAIT d7 = 32 clks) + END + HALT.
; mbox to host: 0x00 ok.

        .code_top 32
        .budget 6 12
        .org 0x00
        set.z oe_on 0x03        ; drive TD+/TD-
        sys msgsel 4, 0         ; SENDs to host
        ldi ph, 0x01
        ldi bp0, 0x00           ; BP0 = 0x100 (frame buffer)
        ldi bp1, 0x00           ; BP1 = 0x100 (identical; RX unused but spec
                                ; requires both ranges valid/disjoint)
        ldi x, 0                ; L = {X,Y}+1 = 72 bytes (X high, Y low; RTL dual3)
        ldi y, 71
        sys stream o d 2        ; TX 72 bytes, MAN, gapless
        sys end                 ; clean end (queued while STREAM active)
        set.z high 0x03         ; TP_IDL: TD+/TD- high ...
        wait pin 0 == 1 d 7     ; ... held 4x8 ticks = 32 clks
        wait pin 0 == 1 d 7
        wait pin 0 == 1 d 7
        wait pin 0 == 1 d 7
        sys end
        ldi msg, 0x00
        sys halt

        .dorg 0x40
buf:    .dword 0x55555555       ; placeholder preamble (host overwrites
        .dword 0x55555555       ; the 72-byte buffer with the real frame)
        .dword 0x55555555
        .dword 0x55555555
        .dword 0x5555D555
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
        .dword 0x00000000
