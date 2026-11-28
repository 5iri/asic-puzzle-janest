; pe256/progs_v2/usb_ls_rx.asm -- USB low-speed receiver (D+/D-) with DPLL.
;
; Pins: P0=D+ (IN_PIN), P1=D- (pair, DIFF).
; Host CFG (per clock; 8 TQ/bit rows):
;   60 MHz:  DIV=4, DELAY=7, SP=4, MON1 QUAL=20
;   120 MHz: DIV=9, DELAY=7, SP=4, MON1 QUAL=40
;   CFG1: IN_PIN=0, CODEC=NRZI(1), DIFF=1, MSB_FIRST=0,
;     RL_MAX=6, RL_ONES=1, CRCINV=1
;   CFG2: NRZI_INIT=1 (idle J)
;   CFG3 (MON0 phase, PGATE=0): PA=D+(0), PB=D-(1), OLD=J(1), NEW=K(2),
;     MSK=3, BIDIR=1, QUAL=0, ACT=phase(2)
;   CFG4 (MON1 SE0 terminate): PA=D+(0), PB=D-(1), ANY_OLD=1, NEW=SE0(0),
;     MSK=3, QUAL=20/40, ACT=terminate(3), EVEN=mon1, REL=0
;   CFG5: CODE_TOP=32, WDT=0
; Flow: WAIT D+ fall (SYNC K) -> 6x SHIFT I (SYNC/PID/DATA/DATA/CRC/CRC,
; destuff, EVEN=mon1) with blocking takes -> dribble-catcher SHIFT ->
; SE0 aborts it (rollback to CRC checkpoint, LFSR covers whole bytes) ->
; CRC_OK decides mbox. SE1 -> BITERR. A legal dribble bit before SE0 onset
; therefore cannot corrupt the residue.
; RX bytes -> 0x100.. (word 0x40). mbox: 0x00 CRC_OK, 0xFF bad.

        .code_top 32
        .budget 40 80
        .org 0x00
        sys crcld 0x41          ; POLY/SEED/RES + LFSR <= SEED
        sys rlclr               ; NRZI <= NRZI_INIT (J)
        ldi ph, 0x01
        ldi bp1, 0x00           ; BP1 = 0x100 (RX base)
        sys msgsel 4, 0         ; SENDs to host
        wait pin 0 == 0 s edge d 0  ; SYNC K edge (J->K), backdated phase
        sys prefix even=mon1
        shift i n8 s d 7          ; SYNC (excluded from CRC)
        mov x, rxb
        sys prefix even=mon1
        shift i n8 s d 7          ; PID (excluded from CRC)
        mov x, rxb
        sys prefix even=mon1
        shift i n8 c s d 7        ; DATA0
        mov x, rxb
        st x, [bp1+0]+
        sys prefix even=mon1
        shift i n8 c s d 7        ; DATA1
        mov x, rxb
        st x, [bp1+0]+
        sys prefix even=mon1
        shift i n8 c s d 7        ; CRC lo
        mov x, rxb
        sys prefix even=mon1
        shift i n8 c s d 7        ; CRC hi
        mov x, rxb
        sys prefix even=mon1
        shift i n8 c s d 7        ; dribble catcher (SE0 aborts: rollback)
        jmp abort, eop_ok
        mov x, rxb              ; unexpected: completed (consume, avoid OVR)
        wait mon1 d 7           ; wait SE0 (consumes sticky; d7 gives branch/msg/END 40 clks, no LATE6 @60MHz)
eop_ok:
        jmp crc_ok, good
        ldi msg, 0xFF           ; CRC mismatch (incl. SE1 BITERR path)
        sys end
        sys halt
good:
        ldi msg, 0x00           ; CRC_OK over committed whole bytes
        sys end
        sys halt

        .dorg 0x41
crcp:   .dword 0x80050000       ; POLY (CRC-16/USB, left-aligned)
crcs:   .dword 0xFFFF0000       ; SEED
crcr:   .dword 0x800D0000       ; RES
