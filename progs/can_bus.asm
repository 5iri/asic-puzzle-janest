; pe256/progs_v2/can_bus.asm -- CAN 2.0 base frame TX (ID 0x100, DLC 1, 0xA5).
;
; Pins: P0=TXD (OUT_PIN, push-pull), P1=RXD (IN_PIN, test loopback/contender).
; Host CFG (per clock; 12 TQ/bit, SP 83% rows):
;   60 MHz:  DIV=4,  NTQ=12, SP=10 -> 60 clks/bit (12 TQ x 5)
;   120 MHz: DIV=9,  NTQ=12, SP=10 -> 120 clks/bit (12 TQ x 10)
;   CFG1: OUT_PIN=0, IN_PIN=1, MSB_FIRST=1, CODEC=NRZ(0),
;     RL_MAX=5, RL_ONES=0 (equal-bit stuff)
;   CFG2: REL_HI=0x01 (recessive on release)
;   CFG5: CODE_TOP=32, WDT=0
; Frame: SOF(0) + ID 0x100 + RTR(0) + IDE(0) + r0(0) + DLC(1) + DATA 0xA5 +
; CRC15 + delim(1) + ACK slot + adelim(1) + EOF(7). All data ops duplex
; (O+I) with C=1 + crc_in (fold observed RXD); prefix ARB on identifier/RTR
; bits, BCHK elsewhere except the ACK slot; S=1 stuff (not on tail).
; Echo bytes are consumed via blocking takes (no OVR). ACK slot is listen;
; the ACK bit is read from the combined delim/ACK/adelim/EOF byte.
; mbox to host: 0x01 NACK ok, 0x02 ACKed, else BESTAT {cause,bits_done}
; (1 ARB_LOST, 2 BITERR, 3 STFERR) via the abort handler.

        .code_top 32
        .budget 60 120
        .org 0x00
        set.z oe_on 0x01        ; drive TXD (RXD is an input)
        sys msgsel 4, 0         ; SENDs to host
        sys crcld 0x41          ; POLY 0x8B320000, SEED 0, RES 0
        sys rlclr               ; RL/stuff state clear
        sys prefix crc_in
        shift o i n1 src=zero c s d 7  ; SOF (dominant)
        mov x, rxb              ; drain SOF echo (aligns later takes)
        jmp abort, on_abort
        ldi sr, 0x20            ; B0 = ID10..3 (0010 0000)
        sys prefix arb crc_in
        shift o i n8 src=sr c s d 7
        mov x, rxb              ; consume echo
        jmp abort, on_abort
        ldi sr, 0x00            ; B1 = ID2..0,RTR,IDE,r0,DLC3,DLC2
        sys prefix arb crc_in
        shift o i n8 src=sr c s d 7
        mov x, rxb
        jmp abort, on_abort
        ldi sr, 0x69            ; B2 = DLC1,DLC0,DATA7..DATA2 (0xA5)
        sys prefix bchk crc_in
        shift o i n8 src=sr c s d 7
        mov x, rxb
        jmp abort, on_abort
        ldi sr, 0x40            ; B3 = DATA1,DATA0 in SR[7:6] (MSB-first short shifts send SR[7] first per RTL)
        sys prefix bchk crc_in
        shift o i n2 src=sr c s d 7
        mov x, rxb              ; 2-bit publish
        jmp abort, on_abort
        sys prefix bchk crc_in
        shift o i n8 src=crc s d 7   ; CRC hi (SRC=crc; C ignored)
        mov x, rxb
        jmp abort, on_abort
        sys prefix bchk crc_in
        shift o i n7 src=crc s d 7   ; CRC lo (7 bits)
        mov x, rxb
        jmp abort, on_abort
        shift o i n8 src=one d 7     ; delim(1)+ACK+adelim(1)+EOF[0..4]
        mov x, rxb
        jmp abort, on_abort
        shift o n2 src=one d 7 ; EOF remaining, queued while ACK byte still active (no idle gap -> no LATE6 on ACKed path)
        jmp abort, on_abort
        ldi y, 0xBF             ; ACK test: x==0xBF (ACK=0) -> z=1
        mov y, x, xor
        jmp z, acked
        ldi msg, 0x01           ; NACK (no receiver): solo-TX ok
        jmp always, doend
acked:
        ldi msg, 0x02           ; ACKed by a receiver
doend:
        sys end
        sys halt
on_abort:
        sys msgsel 4, 0
        mov msg, bestat         ; mbox = {cause, bits_done}
        sys end
        sys halt

        .dorg 0x41
canp:   .dword 0x8B320000       ; POLY (CRC-15/CAN, left-aligned)
cans:   .dword 0x00000000       ; SEED
canr:   .dword 0x00000000       ; RES
