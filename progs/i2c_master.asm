; pe256/progs_v2/i2c_master.asm -- I2C master: WR(0xA0,0x3C) + Sr + RD(0xA1).
;
; Pins: P0=SDA (OUT_PIN=IN_PIN, OD), P1=SCL (CK_PIN, OD, K with stretch).
; Host CFG (per clock; K I2C rows):
;   60 MHz:  DIV=4, DELAY=1, SP=1, KQUAL=4  (tick 5 clks, h0 10 clks)
;   120 MHz: DIV=9, DELAY=1, SP=1, KQUAL=7  (tick 10 clks, h0 20 clks)
;   CFG1: OUT_PIN=0, IN_PIN=0, CK_PIN=1, MSB_FIRST=1, CODEC=NRZ(0)
;   CFG2: KQUAL as above (50 ns spike rejection: >=4 @60, >=7 @120)
;   CFG5: CODE_TOP=32, WDT=0
; START/Sr/STOP via SET (SDA edges while SCL high). Addr/data are duplex
; (O+I) with prefix ARB; the echo byte is consumed via a blocking take so the
; ACK bit publishes cleanly. ACK bits are listen-only. h0 timer starts on the
; witnessed qualified SCL==0; h1 starts on the qualified rise (clock stretching
; extends the low phase). A dummy high clock precedes Sr/STOP setup so SCL is
; high (the slave releases SDA on the closing fall of the ACK clock).
; TX bytes at 0x100..0x102 (A0 3C A1); RX byte -> 0x104.
; mbox to host: 0x00 ok, 0xFF/0xFE/0xFD NACK at addr/data/addr2.

        .code_top 32
        .budget 15 30
        .org 0x00
        set.z oe_on 0x03        ; OD enables (released while POUT=1)
        ldi ph, 0x01
        ldi bp0, 0x00           ; BP0 = 0x100 (TX: A0 3C A1)
        ldi bp1, 0x04           ; BP1 = 0x104 (RX byte)
        sys msgsel 4, 0         ; SENDs to host
        set clr 0x01 d 1        ; START: SDA fall while SCL high
        ld sr, [bp0+0]+         ; 0xA0
        sys prefix arb
        shift o i k n8 d 1      ; addr (arbitration compare)
        mov x, rxb              ; consume echo byte
        set.z high 0x01         ; release SDA for the listen ACK
        shift i k n1 d 1        ; ACK from target
        mov x, rxb
        jmp z, a1_ok
        ldi msg, 0xFF           ; NACK at addr
        sys end
        sys halt
a1_ok:  ld sr, [bp0+0]+         ; 0x3C
        sys prefix arb
        shift o i k n8 d 1      ; data (arbitration compare)
        mov x, rxb              ; consume echo byte
        set.z high 0x01         ; release SDA for the listen ACK
        shift i k n1 d 1        ; ACK
        mov x, rxb
        jmp z, d_ok
        ldi msg, 0xFE           ; NACK at data
        sys end
        sys halt
d_ok:   shift o k n1 d 1 src=one ; dummy high clock (SCL high for Sr)
        set high 0x01 d 1       ; Sr setup: SDA high (SCL high)
        set clr 0x01 d 1        ; Sr: SDA fall while SCL high
        ld sr, [bp0+0]+         ; 0xA1
        sys prefix arb
        shift o i k n8 d 1      ; addr+R (arbitration compare)
        mov x, rxb              ; consume echo byte
        set.z high 0x01         ; release SDA for the listen ACK
        shift i k n1 d 1        ; ACK
        mov x, rxb
        jmp z, a2_ok
        ldi msg, 0xFD           ; NACK at addr2
        sys end
        sys halt
a2_ok:  set.z high 0x01         ; release SDA (slave drives read byte)
        shift i k n8 d 1        ; read byte
        mov x, rxb
        st x, [bp1+0]           ; RX -> 0x104
        shift o k n1 d 1 src=one ; NACK (release SDA)
        shift o k n1 d 1 src=zero ; SDA-low clock (STOP setup)
        sys end
        set high 0x01 d 1       ; STOP: SDA rise while SCL high
        sys end
        ldi msg, 0x00           ; ok
        sys halt

        .dorg 0x40
txb:    .dword 0xA13CA0         ; bytes A0 3C A1 (little-endian)
rxb:    .dword 0x00
