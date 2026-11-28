; pe256/progs_v2/uart_rx.asm -- UART 8N1 receiver on P1, 2 bytes, back-to-back.
;
; Host CFG (per clock; rows match timing_examples UART RX, 8 ticks/bit):
;   60 MHz:  DIV=64, DELAY=7, SP=4  -> 520 clks/bit, backdated edge latch
;   120 MHz: DIV=129, DELAY=7, SP=4 -> 1040 clks/bit
;   CFG1: OUT_PIN=0, IN_PIN=1, MSB_FIRST=0, CODEC=NRZ(0)
;   CFG2: 0x00 ; CFG5: CODE_TOP=16, WDT=0
; Every decision reads a committed RX result through the blocking RXB take,
; never LB. The next WAIT is accepted well before the stop slot ends
; (no LATE); its edge latch arms at the stop sample so a back-to-back START
; is not lost. Received bytes -> byte 0x100, 0x101 (word 0x40).
; mbox to host: 0x00 ok, 0xFE framing error, 0xFD false-start overflow (unused).

        .code_top 16
        .budget 520 1040
        .org 0x00
        set oe_on 0x01          ; drive P0 only (P1 is an input)
        ldi ph, 0x01
        ldi bp1, 0x00           ; BP1 = 0x100 (RX base)
        sys msgsel 4, 0         ; SENDs go to host
rx0:    wait pin 1 == 0 s edge d 0   ; START edge, backdated phase
        shift i n1 d 7          ; START bit
        mov x, rxb              ; blocks until START sample commits (mid-bit)
        jmp !z, rx0             ; START != 0: false start, wait again
        shift i n8 d 7          ; data, LSB first
        mov x, rxb              ; X = data byte
        shift i n1 d 7          ; STOP bit
        mov y, rxb              ; blocks until STOP commits
        jmp z, framing           ; STOP == 0: framing error
        st x, [bp1+0]+          ; store data (R=1: X, no RXB stall)
rx1:    wait pin 1 == 0 s edge d 0
        shift i n1 d 7
        mov x, rxb
        jmp !z, rx1
        shift i n8 d 7
        mov x, rxb
        shift i n1 d 7
        mov y, rxb
        jmp z, framing
        st x, [bp1+0]+
        ldi msg, 0x00           ; status ok -> host
        sys end
        sys halt
framing:
        ldi msg, 0xFE
        sys end
        sys halt

        .dorg 0x40
rxbuf:  .dword 0x0000
