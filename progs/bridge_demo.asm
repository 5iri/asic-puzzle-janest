; pe256/progs_v2/bridge_demo.asm -- dual-core SPI-slave -> mailbox -> I2C-master.
;
; Core0 (entry 0x00): SPI slave (CKEXT) on P4=SCK in, P5=MOSI in, P6=MISO out,
; P7=CS_n in. Receives 1 byte (0xA5 from harness), SENDs via mailbox to core1.
; Core1 (entry 0x20): I2C master on P0=SDA, P1=SCL (OD, K with stretch).
; Receives byte via mailbox from core0, WRs (0xA0 + data) to the harness slave.
; Both cores run via RUNM (mask 0x03) after setentry; host checks core0 halted
; clean (cause 0), core1 mbox 0x00, and the I2C slave harness saw 0xA5.
;
; Pins/OWN: core0 owns P6 (MISO out, mode1); P4/P5/P7 inputs (mode0).
; core1 owns P0/P1 OD (mode2, core1). No pin overlap.
; Host CFG (per clock):
;   core0 SPI slave: CFG1 OUT=6 IN=5 CK=4 MSB=1 CODEC=0 CKEXT=1;
;     CFG2 FASTIN bits 4+5; CODE_TOP=64.
;   core1 I2C master: 60MHz DIV=4 DELAY=1 SP=1 KQUAL=4;
;     120MHz DIV=9 DELAY=1 SP=1 KQUAL=7;
;     CFG1 OUT=0 IN=0 CK=1 MSB=1 CODEC=0; CFG5 CODE_TOP=64.
; CKEXT has no static slot; I2C paced ops need budget 15/30.
;
;        .code_top 64
;        .budget 15 30
        .code_top 64
        .budget 15 30
        .org 0x00
; ---- core0 entry: SPI slave -> mailbox ----
        set.z oe_on 0x40        ; drive MISO only
        ldi ph, 0x01
        ldi bp0, 0x00           ; BP0 = 0x100 (TX response 0x3C)
        ldi bp1, 0x04           ; BP1 = 0x104 (RX store)
        sys msgsel 1, 4         ; SEND to core1, RECV from host (unused)
        ld sr, [bp0+0]          ; SR = 0x3C (MISO response)
        wait pin 7 == 0 d 0     ; CS_n low
        shift o i k n8 d 0      ; 8 bits timed by external SCK
        sys end                 ; queued before the blocking take
        mov x, rxb              ; received byte (0xA5)
        st x, [bp1+0]           ; store (debug)
send_retry:
        mov msg, x              ; SEND to core1 (non-blocking)
        jmp !mok, send_retry    ; retry if mailbox full
        wait pin 7 == 1 d 0     ; CS_n high again
        sys end
        sys halt                ; halt clean (host checks cause 0)
; ---- core1 entry: mailbox -> I2C master WR ----
        .org 0x20
        set.z oe_on 0x03        ; OD enables (released while POUT=1)
        ldi ph, 0x01
        ldi bp0, 0x04           ; BP0 = 0x104 (TX addr 0xA0)
        ldi bp1, 0x04           ; BP1 = 0x104 (identical; RX unused)
        sys msgsel 4, 0         ; SEND to host, RECV from core0
wait_msg:
        mov x, msg              ; try mailbox (non-blocking)
        jmp !mok, wait_msg      ; spin until core0 delivers
        mov y, x                ; Y = data byte (0xA5) for I2C WR
        set clr 0x01 d 1        ; START: SDA fall while SCL high
        ld sr, [bp0+0]          ; SR = 0xA0 (addr)
        sys prefix arb
        shift o i k n8 d 1      ; addr (arbitration compare)
        mov x, rxb              ; consume echo
        set.z high 0x01         ; release SDA for ACK
        shift i k n1 d 1        ; ACK from slave
        mov x, rxb
        jmp z, w_ack_ok
        ldi msg, 0xFF           ; NACK at addr
        sys end
        sys halt
w_ack_ok:
        mov sr, y               ; SR = data byte (0xA5)
        sys prefix arb
        shift o i k n8 d 1      ; data
        mov x, rxb
        set.z high 0x01
        shift i k n1 d 1        ; ACK
        mov x, rxb
        jmp z, w_data_ok
        ldi msg, 0xFE           ; NACK at data
        sys end
        sys halt
w_data_ok:
        shift o k n1 d 1 src=zero ; SDA-low clock (STOP setup: SDA low, SCL high)
        sys end
        set high 0x01 d 1       ; STOP: SDA rise while SCL high
        sys end
        ldi msg, 0x00           ; ok
        sys halt
        .dorg 0x40
txb:    .dword 0x0000003C       ; byte 0x3C (SPI MISO response / padding)
addrb:  .dword 0x000000A0       ; byte 0xA0 (I2C addr)
