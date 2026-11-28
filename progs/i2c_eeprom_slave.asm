; pe256/progs_v2/i2c_eeprom_slave.asm -- I2C EEPROM target (CKEXT slave).
;
; Pins: P0=SDA (OUT_PIN=IN_PIN, OD), P1=SCL (CK_PIN, CKEXT in, FASTIN).
; Host CFG (both clocks; CKEXT slave, external clock timed as sync I/O):
;   CFG1: OUT_PIN=0, IN_PIN=0, CK_PIN=1, MSB_FIRST=1, CODEC=NRZ(0), CKEXT=1
;   CFG2: FASTIN bits 0+1, KQUAL as peer (spike immunity on K is N/A for
;     CKEXT; the peer provides clean edges)
;   CFG3 (MON0 START/Sr): PA=SDA(0), PB=SCL(1), OLD=3, NEW=2, MSK=3,
;     QUAL=0, ACT=terminate, EVEN=mon0, REL=1
;   CFG4 (MON1 STOP): PA=SDA(0), PB=SCL(1), OLD=2, NEW=3, MSK=3,
;     QUAL=0, ACT=terminate, EVEN=mon1, REL=1
;   (CKEXT + terminate monitor requires QUAL=0 at activation; a QUAL=1
;   image is rejected by the sim with FAULT, verified in run_tests_v2.)
;   CFG5: CODE_TOP=32, WDT=0
; Flow: START -> addr (0xA0 write / 0xA1 read else NACK+idle) -> ACK ->
; memaddr -> ACK -> [data -> ACK]* -> Sr/START/STOP (terminate, REL drops
; stale ACK drive). Random read: Sr + addr|R + ACK + [data + master-ACK]*
; with master NACK to stop. EEPROM = 256 B at byte 0x140 (word 0x50).
; SDA is explicitly released (SET.Z) before every listen op following a
; driven ACK, so no stale pull corrupts the next byte.

        .code_top 64
        .org 0x00
        set.z oe_on 0x03        ; OD enables (released while POUT=1)
        sys msgsel 4, 0         ; SENDs to host (unused; mbox stays 0)
        ldi ph, 0x01
idle:
        jmp mon0, got_start     ; Sr/START sticky from a monitor abort (cause set, wait already satisfied)
        sys clrf                ; clear stale cause/stickies
        wait mon0 d 6           ; START/Sr (consumes sticky); 7-tick slot
                                ; covers SET.Z+PREFIX setup (CKEXT waits for
                                ; edges, so the slot costs no bits)
got_start:
        sys clrf                ; clear abort cause + consumed Sr sticky
        set.z high 0x01         ; release SDA (drop any stale pull)
        sys prefix even=both
        shift i k n8 d 0        ; addr byte
        mov x, rxb              ; blocking take
        jmp abort, idle
        ldi y, 0xA0
        mov y, x, xor           ; y = 0xA0 ^ addr
        jmp z, is_write
        ldi y, 0xA1
        mov y, x, xor           ; y = 0xA1 ^ addr
        jmp z, is_read
        jmp always, idle        ; address mismatch: NACK (stay released)
is_write:
        sys prefix even=both
        shift o k n1 d 0 src=zero ; ACK (pull SDA)
        jmp abort, idle
        set.z high 0x01         ; release SDA after ACK
        sys prefix even=both
        shift i k n8 d 0        ; memaddr byte
        mov x, rxb
        jmp abort, idle
        sys prefix even=both
        shift o k n1 d 0 src=zero ; ACK the memaddr
        jmp abort, idle
        ldi ph, 0x01            ; BP0 = 0x140 + memaddr
        ldi bp0, 0x40
        mov y, x                ; y = memaddr (saved: Sr random-read resets BP0)
pos:    jmp x--, do_adv
        jmp always, wdata
do_adv: ld sr, [bp0+0]+         ; dummy read, BP0++ (advances pointer)
        jmp always, pos
wdata:
        set.z high 0x01         ; release SDA (drop stale ACK pull)
        sys prefix even=both
        shift i k n8 d 0        ; data byte
        mov x, rxb
        jmp abort, idle
        sys prefix even=both
        shift o k n1 d 0 src=zero ; ACK
        jmp abort, idle
        st x, [bp0+0]+          ; EEPROM[ptr++] = data (R=1: X)
        jmp always, wdata       ; until Sr/START/STOP aborts
is_read:
        sys prefix even=both
        shift o k n1 d 0 src=zero ; ACK
        jmp abort, idle
        ldi bp0, 0x40           ; BP0 = 0x140 + memaddr (ph is 0x01)
        mov x, y                ; x = saved memaddr (random reread)
pos2:   jmp x--, do_adv2
        jmp always, rdata
do_adv2: ld sr, [bp0+0]+        ; dummy read, BP0++ (re-advance pointer)
        jmp always, pos2
rdata:
        ld sr, [bp0+0]+         ; preload TX byte (BP0++)
        sys prefix even=both
        shift o k n8 d 0        ; TX data byte
        jmp abort, idle
        set.z high 0x01         ; release SDA for the ACK listen
        sys prefix even=both
        shift i k n1 d 0        ; master ACK (0) / NACK (1)
        mov x, rxb
        jmp abort, idle
        jmp z, rdata            ; ACK=0: next byte
        jmp always, idle        ; NACK=1: done (STOP ends bus use)

        .dorg 0x50
eeprom: .dword 0, 0, 0, 0, 0, 0, 0, 0
        .dword 0, 0, 0, 0, 0, 0, 0, 0
        .dword 0, 0, 0, 0, 0, 0, 0, 0
        .dword 0, 0, 0, 0, 0, 0, 0, 0
        .dword 0, 0, 0, 0, 0, 0, 0, 0
        .dword 0, 0, 0, 0, 0, 0, 0, 0
        .dword 0, 0, 0, 0, 0, 0, 0, 0
        .dword 0, 0, 0, 0, 0, 0, 0, 0
