; pe256/progs_v2/uart_tx.asm -- UART 8N1 transmitter on P0 (push-pull).
;
; Host CFG (set per clock by run_tests_v2.py; rows match timing_examples):
;   60 MHz:  DIV=520, DELAY=0, SP=0  -> 521 clks/bit, err -0.032%
;   120 MHz: DIV=1041, DELAY=0, SP=0 -> 1042 clks/bit
;   CFG1: OUT_PIN=0, IN_PIN=1, MSB_FIRST=0 (LSB first), CODEC=NRZ(0)
;   CFG2: REL_HI=0x01 (idle high on release)
;   CFG5: CODE_TOP=16, WDT=0
; Data: NBYTES bytes at byte 0x100 (word 0x40) ..
; Line: idle high -> start(0) -> 8 data bits LSB-first -> stop(1), per byte.
; Ends with SYS END + SYS HALT (IRQ=1). Static budget: worst control gap 5
; clks (jmp+ld) << 521/1042 slot. Declared below via .budget.

NBYTES = 2

        .code_top 16
        .budget 521 1042
        .org 0x00
        set oe_on 0x01          ; drive P0 (POUT reset 0xFF = idle high)
        ldi ph, 0x01
        ldi bp0, 0x00           ; BP0 = 0x100 (TX base)
        ldi y, NBYTES-1         ; jmp y-- runs Y+1 iterations
byte:   ld sr, [bp0+0]+        ; SR = next byte; BP0++
        shift o n1 d 0 src=zero ; start bit (0)
        shift o n8 d 0 src=sr   ; 8 data bits, LSB first
        shift o n1 d 0 src=one  ; stop bit (1)
        jmp y--, byte
        sys end                 ; clean end of LIVE transaction
        sys halt

        .dorg 0x40
txbuf:  .dword 0x5500          ; little-endian bytes: 0x00 then 0x55
