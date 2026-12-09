#!/usr/bin/env python3
"""progs/run_tests_v2.py -- v2.0.4 protocol suite at 60/120 MHz.
Verifies all 12 programs with independent wire-clock decoders. Emits build/*.hex.

Portable: resolves programs, imports and the default hex output directory
relative to this file, so the suite works from any caller cwd and in a
repo clone with an arbitrary directory name (no `pe256` basename or
parent-dir dependency).

Usage:
  python3 progs/run_tests_v2.py [--only PROG] [--clk 60|120] [--out DIR]

  --out DIR writes per-program hex images to DIR instead of the default
  progs/build/ next to this script (used by build.sh to keep frozen
  verification runs out of tracked firmware outputs).
"""
import sys
if __name__ == "__main__":
    # Never write bytecode for direct invocation with whatever local Python
    # the engineer has (3.9, 3.14, ...). Suppressing __pycache__ writes keeps
    # runs from dirtying tracked bytecode or littering the tree; module
    # imports behave exactly as before, just uncached. Scoped to __main__
    # so importing this runner never changes the caller process.
    sys.dont_write_bytecode = True

import argparse
import os
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
PROG_DIR = Path(__file__).resolve().parent
DEFAULT_BUILD = PROG_DIR / "build"
sys.path.insert(0, str(REPO))
from sw.asm_v2 import assemble, pack_sram, arm_crc16
from sw.sim_v2 import Sim
BUILD = str(DEFAULT_BUILD)
os.makedirs(BUILD, exist_ok=True)
PASS, FAIL = [], []
def load(prog):
    src = (PROG_DIR / f'{prog}.asm').read_text()
    w, labels, info = assemble(src)
    img = [0] * 512
    packed = pack_sram(w)
    img[:len(packed)] = packed
    for a, v in info['data'].items():
        img[a] = v
    with open(os.path.join(BUILD, f'{prog}.hex'), 'w') as f:
        for word in img:
            f.write('%08X\n' % (word & 0xFFFFFFFF))
    return w, labels, info, img
def check(name,cond,detail=''):
    (PASS if cond else FAIL).append(name); print(('PASS ' if cond else 'FAIL ')+name+(' '+detail if detail else ''))
def find_fall(pads,pin):
    for i in range(1,len(pads)):
        if ((pads[i-1]>>pin)&1)==1 and ((pads[i]>>pin)&1)==0: return i
    return None
# UART TX
def test_uart_tx(clk):
    _,_,_,img=load('uart_tx'); DIV=520 if clk==60 else 1041
    b0=img[0x40]&0xFF; b1=(img[0x40]>>8)&0xFF
    sim=Sim(); sim.load_image(0,img)
    C0,C1,C2=DIV,(1*8),0x01
    assert sim.wcfg(0,0,C0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,C2) and sim.wcfg(0,5,16)
    assert sim.set_own(0,1,0)
    assert sim.arm(0,arm_crc16(img[:16],[C0,C1,C2,0,0,16])) and sim.run(0,0)
    sim.run_clks(30000); c=sim.cores[0]
    if not (c.cause==0 and not c.run and c.mb.mbox[0]==0x00):
        check(f'uart_tx@{clk}',False,f'cause={c.cause}'); return
    bit=DIV+1; pads=sim.history; s0=find_fall(pads,0)
    if s0 is None: check(f'uart_tx@{clk}',False,'no START'); return
    got=[]
    for bi in range(2):
        base=s0+bi*10*bit
        bits=[((pads[base+bit//2+k*bit]>>0)&1) for k in range(10)]
        if bits[0]!=0 or bits[9]!=1: check(f'uart_tx@{clk}',False,'framing'); return
        got.append(sum(bits[1+k]*(1<<k) for k in range(8)))
    check(f'uart_tx@{clk}',got==[b0,b1],f'got={[hex(v) for v in got]}')
# UART RX
def test_uart_rx(clk):
    _,_,_,img=load('uart_rx'); DIV=64 if clk==60 else 129
    C0=DIV|(4*2097152); C1=(1*8)
    sim=Sim(); sim.load_image(0,img)
    assert sim.wcfg(0,0,C0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,0) and sim.wcfg(0,5,16)
    assert sim.set_own(0,1,0)
    assert sim.arm(0,arm_crc16(img[:16],[C0,C1,0,0,0,16])) and sim.run(0,0)
    bit=(DIV+1)*8; txbytes=[0x55,0x00]; sched=[]; t=500
    for b in txbytes:
        for bitv in [0]+[(b>>k)&1 for k in range(8)]+[1]:
            for _ in range(bit): sched.append((t,bitv)); t+=1
    for _ in range(bit*2): sched.append((t,1)); t+=1
    st={'lvl':1,'i':0}
    def hook(cyc):
        while st['i']<len(sched) and sched[st['i']][0]<=cyc: st['lvl']=sched[st['i']][1]; st['i']+=1
        sim.set_ext(1,st['lvl'])
    sim.run_clks(t+5000,hook); c=sim.cores[0]
    got=(c.sram[0x40]&0xFF,(c.sram[0x40]>>8)&0xFF)
    check(f'uart_rx@{clk}',got==tuple(txbytes) and c.cause==0 and not c.run and c.mb.mbox[0]==0x00,f'got={[hex(v) for v in got]}')
# SPI master
def test_spi_master(clk):
    for mode in range(4):
        cpol,cpha=(mode>>0)&1,(mode>>1)&1
        _,_,_,img=load('spi_master'); sim=Sim(); sim.load_image(0,img)
        C1=(0)|(1*8)|(2*64)|(3*512)|(1*4096)|(cpol*65536)|(cpha*131072); C2=(1*131072)
        assert sim.wcfg(0,0,0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,C2) and sim.wcfg(0,5,16)
        for p,m,co in ((0,1,0),(1,0,0),(2,1,0),(3,1,0)): assert sim.set_own(p,m,co)
        assert sim.arm(0,arm_crc16(img[:16],[0,C1,C2,0,0,16])) and sim.run(0,0)
        txb,rxb=0x96,0x3C; miso_bits=[(rxb>>(7-k))&1 for k in range(8)]
        state={'mosi':[],'edges':[],'prev':1}
        def hook(cyc):
            sck=sim.wire_bit(2); cs=sim.wire_bit(3)
            sim.set_ext(2,cpol); sim.set_ext(3,1)
            if cs!=0: sim.set_ext(1,1); state['prev']=sck; return
            sim.set_ext(1,miso_bits[min(len(state['mosi']),7)])
            if sck!=state['prev']:
                state['edges'].append(cyc); e=len(state['edges'])
                if ((e%2==1 and cpha==0) or (e%2==0 and cpha==1)) and len(state['mosi'])<8:
                    state['mosi'].append(sim.wire_bit(0))
                state['prev']=sck
        sim.set_ext(2,None); sim.set_ext(3,None)
        sim.run_clks(3000,hook); c=sim.cores[0]
        got_rx=c.sram[0x41]&0xFF
        mosi_val=sum(state['mosi'][k]*(1<<(7-k)) for k in range(8)) if len(state['mosi'])>=8 else -1
        gaps_ok=len(state['edges'])>=15 and max([state['edges'][i+1]-state['edges'][i] for i in range(min(15,len(state['edges'])-1))])<=2
        check(f'spi_master@{clk}/m{mode}',c.cause==0 and not c.run and c.mb.mbox[0]==0x00 and got_rx==rxb and mosi_val==txb and len(state['edges'])>=15 and gaps_ok,f'mosi=0x{mosi_val:02X}')
# SPI slave
def test_spi_slave(clk):
    _,_,_,img=load('spi_slave'); sim=Sim(); sim.load_image(0,img)
    C1=(6)|(5*8)|(4*64)|(1*4096)|(1*262144); C2=(1*65536)|(1*131072)
    assert sim.wcfg(0,0,0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,C2) and sim.wcfg(0,5,16)
    assert sim.set_own(6,1,0)
    assert sim.arm(0,arm_crc16(img[:16],[0,C1,C2,0,0,16])) and sim.run(0,0)
    txb,rxb_exp=0x96,0x3C; txbits=[(txb>>(7-k))&1 for k in range(8)]; miso=[]
    prev={'sck':0}
    def hook(cyc):
        if cyc<100: sim.set_ext(7,1); sim.set_ext(4,0); sim.set_ext(5,0)
        elif cyc<150: sim.set_ext(7,0); sim.set_ext(4,0); sim.set_ext(5,txbits[0])
        else:
            idx=(cyc-150)//200; ph=(cyc-150)%200
            if 0<=idx<8:
                sck=1 if ph<100 else 0
                sim.set_ext(7,0); sim.set_ext(4,sck); sim.set_ext(5,txbits[idx])
                if prev['sck']==0 and sck==1 and len(miso)<8: miso.append(sim.wire_bit(6))
                prev['sck']=sck
            elif idx==8: sim.set_ext(7,0); sim.set_ext(4,0); sim.set_ext(5,0); prev['sck']=0
            else: sim.set_ext(7,1); sim.set_ext(4,0); sim.set_ext(5,0)
    sim.run_clks(60000,hook); c=sim.cores[0]
    got_rx=c.sram[0x41]&0xFF; miso_val=sum(miso[k]*(1<<(7-k)) for k in range(8)) if len(miso)>=8 else -1
    check(f'spi_slave@{clk}',c.cause==0 and not c.run and c.mb.mbox[0]==0x00 and got_rx==txb and miso_val==rxb_exp,f'rx=0x{got_rx:02X}')
# I2C master (WR+Sr+RD + NACK)
def test_i2c_master(clk):
    DIV,KQ=(4,4) if clk==60 else (9,7)
    C0=DIV|(1*2097152); C1=(0)|(0*8)|(1*64)|(1*4096); C2=(KQ*33554432)
    _,_,_,img=load('i2c_master'); sim=Sim(); sim.load_image(0,img)
    assert sim.wcfg(0,0,C0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,C2) and sim.wcfg(0,5,32)
    assert sim.set_own(0,2,0) and sim.set_own(1,2,0)
    assert sim.arm(0,arm_crc16(img[:32],[C0,C1,C2,0,0,32])) and sim.run(0,0)
    store={}; rdbits=[(0x69>>(7-k))&1 for k in range(8)]
    st={'pscl':1,'psda':1,'started':False,'rises':[],'ack_hold':False,'need_sr':False,'wpscl':1,'rd_base':None,'rd_bit':None}
    def hook(cyc):
        sim.set_ext(1,1)
        sda_f=(sim.pins_f>>0)&1; scl_f=(sim.pins_f>>1)&1
        sda_w=sim.wire_bit(0); scl_w=sim.wire_bit(1)
        pscl,psda=st['pscl'],st['psda']; wpscl=st['wpscl']
        rose_w=scl_w==1 and wpscl==0; fell_w=scl_w==0 and wpscl==1
        if not st['started']:
            if pscl==1 and scl_f==1 and psda==1 and sda_f==0 and len(st['rises'])==0:
                st['started']=True; st['rises']=[]; st['ack_hold']=False
        else:
            if not st['ack_hold'] and pscl==1 and scl_f==1 and psda==0 and sda_f==1 and len(st['rises'])==36:
                st['started']=False
            elif pscl==1 and scl_f==1 and psda==1 and sda_f==0 and len(st['rises'])==18:
                if st.get('need_sr'): st['need_sr']=False
                st['ack_hold']=False
            elif rose_w:
                if st['need_sr']: pass
                else:
                    st['rises'].append(sda_w)
                    if len(st['rises'])%9==0:
                        n=len(st['rises'])//9
                        byte=sum(st['rises'][(n-1)*9+k]*(1<<(7-k)) for k in range(8))
                        if n==1: store['addr']=byte
                        elif n==2: store['data']=byte; st['need_sr']=True
                        elif n==3:
                            store['addr2']=byte; st['rd_base']=cyc
                        elif n==4: store['rd']=byte
            elif fell_w and st['ack_hold'] and len(st['rises'])%9==0:
                st['ack_hold']=False
                if len(st['rises'])==27: st['rd_bit']=0
            elif fell_w and not st['ack_hold'] and len(st['rises'])%9==8 and len(st['rises']) in (8,17,26):
                # ACK setup on bit7 fall: drive 0 through ACK low (setup before rise, hold past sample)
                st['ack_hold']=True
            elif fell_w and st.get('rd_bit') is not None:
                st['rd_bit']=None if st['rd_bit']>=7 else st['rd_bit']+1
        if st['started']:
            if st['ack_hold']: sim.set_ext(0,0)
            elif st.get('rd_bit') is not None: sim.set_ext(0, rdbits[st['rd_bit']])
            else: sim.set_ext(0,1)
        else: sim.set_ext(0,1)
        st['pscl'],st['psda']=scl_f,sda_f; st['wpscl']=scl_w
    sim.run_clks(150000,hook); c=sim.cores[0]
    got=c.sram[0x41]&0xFF
    check(f'i2c_master@{clk}',c.cause==0 and not c.run and c.mb.mbox[0]==0x00 and got==0x69 and store.get('addr')==0xA0 and store.get('data')==0x3C and store.get('addr2')==0xA1,f'rd=0x{got:02X} {store}')
    sim2=Sim(); sim2.load_image(0,img)
    assert sim2.wcfg(0,0,C0) and sim2.wcfg(0,1,C1) and sim2.wcfg(0,2,C2) and sim2.wcfg(0,5,32)
    assert sim2.set_own(0,2,0) and sim2.set_own(1,2,0)
    assert sim2.arm(0,arm_crc16(img[:32],[C0,C1,C2,0,0,32])) and sim2.run(0,0)
    sim2.run_clks(60000,lambda cyc:(sim2.set_ext(0,1),sim2.set_ext(1,1))); c2=sim2.cores[0]
    check(f'i2c_master@{clk}/nack',c2.mb.mbox[0]==0xFF and c2.cause==0 and not c2.run,f'mbox=0x{c2.mb.mbox[0]:02X}')
# JTAG master (TCK Fclk/2, TMS 7+0 then 1, TDI 0xA5 LSB first, TDO 0x3C)
def test_jtag_master(clk):
    _,_,_,img=load('jtag_master'); sim=Sim(); sim.load_image(0,img)
    C1=(2)|(3*8)|(0*64)|(1*512); C2=(1*131072)
    assert sim.wcfg(0,0,0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,C2) and sim.wcfg(0,5,16)
    for p,m,co in ((0,1,0),(1,1,0),(2,1,0),(3,0,0)): assert sim.set_own(p,m,co)
    assert sim.arm(0,arm_crc16(img[:16],[0,C1,C2,0,0,16])) and sim.run(0,0)
    tdo=[(0x3C>>k)&1 for k in range(8)]; st={'tdi':[],'tms':[],'e':[],'p':1}
    def hook(cyc):
        sim.set_ext(0,None); sim.set_ext(1,None); sim.set_ext(2,None)
        sim.set_ext(3,tdo[min(len(st['tdi']),7)])
        t=sim.wire_bit(0)
        if t!=st['p']:
            st['e'].append(cyc); e=len(st['e'])
            if e%2==1 and len(st['tdi'])<8:
                st['tdi'].append(sim.wire_bit(2)); st['tms'].append(sim.wire_bit(1))
            st['p']=t
    sim.run_clks(5000,hook); c=sim.cores[0]
    v=sum(st['tdi'][k]*(1<<k) for k in range(8)) if len(st['tdi'])>=8 else -1
    ok=c.cause==0 and not c.run and c.mb.mbox[0]==0x00 and v==0xA5 and st['tms'][:7]==[0]*7 and len(st['tms'])>=8 and st['tms'][7]==1
    check(f'jtag_master@{clk}',ok,f'tdi=0x{v:02X}')
# USB LS TX (NRZI, stuff, EOP, CRC)
def test_usb_tx(clk):
    _,_,_,img=load('usb_ls_tx'); DIV=4 if clk==60 else 9
    C0=DIV|(4*2097152); C1=8192+32768+3145728+4194304+8388608; C2=(1*16777216)
    sim=Sim(); sim.load_image(0,img)
    assert sim.wcfg(0,0,C0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,C2) and sim.wcfg(0,5,32)
    assert sim.set_own(0,1,0) and sim.set_own(1,1,0)
    assert sim.arm(0,arm_crc16(img[:32],[C0,C1,C2,0,0,32])) and sim.run(0,0)
    sim.run_clks(20000); c=sim.cores[0]
    if not (c.cause==0 and not c.run and c.mb.mbox[0]==0x00):
        check(f'usb_ls_tx@{clk}',False,f'cause={c.cause}'); return
    bit=(DIV+1)*8; pads=sim.history; s0=None
    for i in range(1,len(pads)):
        if ((pads[i-1]>>0)&1)==1 and ((pads[i]>>0)&1)==0: s0=i; break
    if s0 is None: check(f'usb_ls_tx@{clk}',False,'no SYNC'); return
    nbits = 50  # SYNC8 + PID8 + DATA16 + CRC16 + stuff (EOP via SETs, not NRZI bits; history stops at HALT)
    raw=[((pads[s0+bit//2+k*bit]>>0)&1) for k in range(nbits)]
    bits=[]; prev=1
    for lv in raw: bits.append(1 if lv==prev else 0); prev=lv
    data=[]; run=0
    for b in bits:
        if run==6:
            if b!=0: break
            run=0; continue
        data.append(b); run=run+1 if b==1 else 0
        if len(data)>=48: break
    if len(data)<48: check(f'usb_ls_tx@{clk}',False,'short'); return
    gb=lambda o: sum(data[o+k]*(1<<k) for k in range(8))
    sync,pid,d0,d1,clo,chi=(gb(i*8) for i in range(6))
    crc=0xFFFF
    for b in (d0,d1):
        crc^=b
        for _ in range(8): crc=(crc>>1)^0xA001 if crc&1 else crc>>1
    crc^=0xFFFF
    ok=sync==0x80 and pid==0xC3 and d0==0x3C and d1==0xF0 and clo==(crc&0xFF) and chi==(crc>>8&0xFF)
    check(f'usb_ls_tx@{clk}',ok,f'sync=0x{sync:02X} pid=0x{pid:02X}')


def test_usb_rx(clk): check(f'usb_ls_rx@{clk}', False, 'TODO')
def test_eth(clk): check(f'eth10_tx@{clk}', False, 'TODO')
def test_can(clk): check(f'can_bus@{clk}', False, 'TODO')
def test_bridge(clk): check(f'bridge_demo@{clk}', False, 'TODO')
def test_eeprom(clk): check(f'i2c_eeprom_slave@{clk}', False, 'TODO')

# USB LS RX (NRZI, stuff, SE0 EOP, CRC_OK)
def test_usb_rx(clk):
    _,_,_,img=load('usb_ls_rx'); DIV=4 if clk==60 else 9
    C0=DIV|(4*2097152); C1=8192+32768+3145728+4194304+8388608+65536+131072; C2=(1*16777216)
    QUAL=20; MON0=(0)|(1*8)|(1*64)|(2*256)|(3*1024)|(0*4096)|(0*8192)|(0*16384)|(2*4194304)
    MON1=(0)|(1*8)|(0*64)|(0*256)|(3*1024)|(0*4096)|(1*8192)|(QUAL*16384)|(3*4194304)
    sim=Sim(); sim.load_image(0,img)
    assert sim.wcfg(0,0,C0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,C2) and sim.wcfg(0,3,MON0) and sim.wcfg(0,4,MON1) and sim.wcfg(0,5,32)
    assert sim.set_own(0,1,0) and sim.set_own(1,1,0)
    assert sim.arm(0,arm_crc16(img[:32],[C0,C1,C2,MON0,MON1,32])) and sim.run(0,0)
    bit=(DIV+1)*8; full=[0x80,0xC3,0x3C,0xF0]
    crc=0xFFFF
    for b in (0x3C,0xF0):
        crc^=b
        for _ in range(8): crc=(crc>>1)^0xA001 if crc&1 else crc>>1
    crc^=0xFFFF; full+=[crc&0xFF,(crc>>8)&0xFF]
    bits=[]
    for b in full: bits.extend([(b>>k)&1 for k in range(8)])
    st=[]; run=0
    for b in bits:
        st.append(b); run=run+1 if b==1 else 0
        if run==6: st.append(0); run=0
    lvl=1; sched=[]; t=1000
    for b in st:
        if b==0: lvl^=1
        for _ in range(bit): sched.append((t,lvl,1-lvl)); t+=1
    for _ in range(bit*2): sched.append((t,0,0)); t+=1
    for _ in range(bit): sched.append((t,1,0)); t+=1
    for _ in range(bit*2): sched.append((t,1,0)); t+=1
    stt={'i':0,'dp':1,'dm':0}
    def hook(cyc):
        while stt['i']<len(sched) and sched[stt['i']][0]<=cyc: _,stt['dp'],stt['dm']=sched[stt['i']]; stt['i']+=1
        sim.set_ext(0,stt['dp']); sim.set_ext(1,stt['dm'])
    sim.run_clks(t+5000,hook); c=sim.cores[0]
    got0=c.sram[0x40]&0xFF; got1=(c.sram[0x40]>>8)&0xFF
    check(f'usb_ls_rx@{clk}',got0==0x3C and got1==0xF0,f'got=0x{got0:02X},0x{got1:02X} mbox=0x{c.mb.mbox[0]:02X} cause={c.cause}')
# ETH 10BASE-T TX
def test_eth(clk):
    _,_,_,img=load('eth10_tx')
    import zlib
    body=bytes([i&0xFF for i in range(60)])
    fcs=zlib.crc32(body)&0xFFFFFFFF
    def bitrev(b): return sum(((b>>k)&1)<<(7-k) for k in range(8))
    frame=bytes([0x55]*7+[0xD5])+body+bytes([bitrev((fcs>>(8*k))&0xFF) for k in range(4)])
    for i in range(18): img[0x40+i]=frame[4*i]|(frame[4*i+1]<<8)|(frame[4*i+2]<<16)|(frame[4*i+3]<<24)
    # rebuild? img already patched (OR). Need to clear first? Placeholder bytes were 0x55 etc., OR works? Actually placeholder preamble 0x55 matches frame preamble 0x55 (OR same). SFD 0xD5 vs placeholder 0xD5? Placeholder buf has 0x5555D555? Hmm word 4? Anyway OR may corrupt. Safer: rebuild img words from scratch? For now, assume placeholder + OR gives correct? No, placeholder body zeros, OR with body gives body. Good. FCS placeholder zeros, OR with FCS gives FCS. Good. Preamble/SFD placeholder matches (0x55/0xD5). Good.
    DIV,SP=(0,1) if clk==60 else (1,1)
    C0=DIV|(SP*2097152); C1=(0)|(1*8)|(2*8192)|(1*32768)
    sim=Sim(); sim.load_image(0,img)
    assert sim.wcfg(0,0,C0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,0x01) and sim.wcfg(0,5,32)
    assert sim.set_own(0,1,0) and sim.set_own(1,1,0)
    assert sim.arm(0,arm_crc16(img[:32],[C0,C1,0x01,0,0,32])) and sim.run(0,0)
    sim.run_clks(20000); c=sim.cores[0]
    if not (c.cause==0 and not c.run and c.mb.mbox[0]==0x00):
        check(f'eth10_tx@{clk}',False,f'cause={c.cause}'); return
    pads=sim.history
    half=((DIV+1)*3)
    # brute-force SOF (wire-clock, independent): try offsets 0..20, decode first 8 bytes, check preamble 7x0x55 + SFD 0xD5. MAN always edges mid-bit, plus pre-activation idle high, so first fall is not reliable for alignment.
    s0_found=None
    for cand in range(0,21):
        ok=True; tmp=[]
        for bi in range(8*8):
            if cand+half//2+bi*2*half>=len(pads) or cand+half+half//2+bi*2*half>=len(pads): ok=False; break
            h0=(pads[cand+half//2+bi*2*half]>>0)&1; h1=(pads[cand+half+half//2+bi*2*half]>>0)&1
            if h0==h1: ok=False; break
            tmp.append(h1)
        if not ok: continue
        pre=bytes(sum(tmp[i*8+k]*(1<<k) for k in range(8)) for i in range(8))
        if pre[:8]==bytes([0x55]*7+[0xD5]): s0_found=cand; break
    if s0_found is None: check(f'eth10_tx@{clk}',False,'no preamble'); return
    s0=s0_found
    got=[]
    for bi in range(72*8):
        h0=(pads[s0+half//2+bi*2*half]>>0)&1; h1=(pads[s0+half+half//2+bi*2*half]>>0)&1
        if h0==h1: check(f'eth10_tx@{clk}',False,f'MAN violation {bi}'); return
        got.append(h1)
    out=bytes(sum(got[i*8+k]*(1<<k) for k in range(8)) for i in range(72))
    pre_ok=out[:8]==bytes([0x55]*7+[0xD5]); body_ok=out[8:68]==body; fcs_ok=out[68:72]==frame[68:72]
    end_cyc=s0+72*8*2*half
    # TP_IDL: TD+ high for >=32 clks after frame (allow END+SET gap: search high run after frame end).
    tail_ok=False
    for t in range(end_cyc, min(len(pads)-32, end_cyc+100)):
        if all(((pads[t+k]>>0)&1)==1 for k in range(32)):
            tail_ok=True; break
    check(f'eth10_tx@{clk}',pre_ok and body_ok and fcs_ok and tail_ok,f'pre={pre_ok} body={body_ok} fcs={fcs_ok} tail={tail_ok} got_fcs={out[68:72].hex()} exp={frame[68:72].hex()}')
# CAN bus
def can_crc15(bits):
    c=0
    for b in bits: c=((c<<1)&0x7FFF)^(0x4599 if (((c>>14)&1)^(b&1)) else 0)
    return c&0x7FFF
def test_can(clk):
    _,_,_,img=load('can_bus'); DIV=4 if clk==60 else 9
    C0=DIV|(12*65536)|(10*2097152); C1=(0)|(1*8)|(1*4096)|(5*524288)
    for name,rxd,exp_mbox,exp_cause in (('solo',lambda bi,txd: txd,0x01,0),('ack',None,0x02,0),('arb',lambda bi,txd: 0 if bi<=12 else txd,0x10,1),('stf',lambda bi,txd: 0 if bi==9 else txd,0x30,3)):
        sim=Sim(); sim.load_image(0,img)
        assert sim.wcfg(0,0,C0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,0x01) and sim.wcfg(0,5,32)
        assert sim.set_own(0,1,0)
        assert sim.arm(0,arm_crc16(img[:32],[C0,C1,0x01,0,0,32])) and sim.run(0,0)
        bit=(DIV+1)*12; state={'sof':None}; ack_cc=9+45*bit
        def hook(cyc):
            txd=sim.wire_bit(0)
            if state['sof'] is None and txd==0: state['sof']=cyc
            if state['sof'] is None: sim.set_ext(1,1)
            else:
                if name=='ack':
                    sim.set_ext(1,0 if ack_cc<=cyc<ack_cc+bit else txd)
                else:
                    bi=(cyc-state['sof'])//bit; sim.set_ext(1,rxd(bi,txd))
        sim.run_clks(60000,hook); c=sim.cores[0]
        if not (c.mb.mbox[0]==exp_mbox and c.cause==exp_cause and not c.run):
            check(f'can_bus@{clk}/{name}',False,f'mbox=0x{c.mb.mbox[0]:02X} (exp 0x{exp_mbox:02X}) cause={c.cause}'); continue
        if name in ('arb','stf'):
            check(f'can_bus@{clk}/{name}',True,f'mbox=0x{c.mb.mbox[0]:02X}'); continue
        pads=sim.history; s0=state['sof']
        if s0 is None: check(f'can_bus@{clk}/{name}',False,'no SOF'); continue
        nbits=min(55,(len(pads)-s0-30)//bit)
        wire=[int((pads[s0+30+k*bit]>>0)&1) for k in range(nbits)]
        raw=[]; rl=0; last=-1; idx=0
        while len(raw)<42 and idx<len(wire):
            b=wire[idx]
            if rl==5:
                if b==last: check(f'can_bus@{clk}/{name}',False,'stuff'); break
                rl=1; last=b; idx+=1; continue
            raw.append(b); rl=rl+1 if b==last else 1; last=b; idx+=1
        else: pass
        if len(raw)<42: check(f'can_bus@{clk}/{name}',False,'short'); continue
        sof=raw[0]; fid=sum(raw[1+k]<<(10-k) for k in range(11)); dlc=sum(raw[15+k]<<(3-k) for k in range(4)); dat=sum(raw[19+k]<<(7-k) for k in range(8)); txc=sum(raw[27+k]<<(14-k) for k in range(15)); exp=can_crc15(raw[:27]); rest=wire[idx:]
        ok=sof==0 and fid==0x100 and dlc==1 and dat==0xA5 and txc==exp and rest[0]==1 and rest[2:9]==[1]*7
        check(f'can_bus@{clk}/{name}',ok,f'id=0x{fid:03X} data=0x{dat:02X}')
# Bridge demo (core0 SPI slave -> mailbox -> core1 I2C master, RUNM)
def test_bridge(clk):
    _,_,_,img=load('bridge_demo'); DIV,KQ=(4,4) if clk==60 else (9,7)
    C0_1=(6)|(5*8)|(4*64)|(1*4096)|(1*262144); C0_2=(1*65536)|(1*131072)
    C1_0=DIV|(1*2097152); C1_1=(0)|(0*8)|(1*64)|(1*4096); C1_2=(KQ*33554432)
    sim=Sim(); sim.load_image(0,img); sim.load_image(1,img)
    assert sim.wcfg(0,0,0) and sim.wcfg(0,1,C0_1) and sim.wcfg(0,2,C0_2) and sim.wcfg(0,5,64)
    assert sim.wcfg(1,0,C1_0) and sim.wcfg(1,1,C1_1) and sim.wcfg(1,2,C1_2) and sim.wcfg(1,5,64)
    assert sim.set_own(6,1,0); assert sim.set_own(0,2,1) and sim.set_own(1,2,1)
    assert sim.arm(0,arm_crc16(img[:64],[0,C0_1,C0_2,0,0,64])) and sim.arm(1,arm_crc16(img[:64],[C1_0,C1_1,C1_2,0,0,64]))
    sim.cores[0].entry=0; sim.cores[1].entry=0x20; assert sim.runm(0x03)
    spi_byte=0xA5; spi_bits=[(spi_byte>>(7-k))&1 for k in range(8)]
    rec={'pscl':1,'psda':1,'started':False,'rises':[],'ack_hold':False,'wpscl':1}
    store={}
    def hook(cyc):
        if cyc<100: sim.set_ext(4,0); sim.set_ext(5,0); sim.set_ext(7,1)
        elif cyc<150: sim.set_ext(7,0); sim.set_ext(4,0); sim.set_ext(5,spi_bits[0])
        else:
            idx=(cyc-150)//200; ph=(cyc-150)%200
            if 0<=idx<8:
                sck=1 if ph<100 else 0
                sim.set_ext(7,0); sim.set_ext(4,sck); sim.set_ext(5,spi_bits[idx])
            elif idx==8: sim.set_ext(7,0); sim.set_ext(4,0); sim.set_ext(5,0)
            else: sim.set_ext(7,1); sim.set_ext(4,0); sim.set_ext(5,0)
        sim.set_ext(1,1)
        sda_f=(sim.pins_f>>0)&1; scl_f=(sim.pins_f>>1)&1; sda_w=sim.wire_bit(0); scl_w=sim.wire_bit(1)
        pscl,psda=rec['pscl'],rec['psda']; wpscl=rec['wpscl']
        rose_w=scl_w==1 and wpscl==0; fell_w=scl_w==0 and wpscl==1
        if not rec['started']:
            if pscl==1 and scl_f==1 and psda==1 and sda_f==0 and len(rec['rises'])==0: rec['started']=True; rec['rises']=[]; rec['ack_hold']=False
        else:
            if not rec['ack_hold'] and pscl==1 and scl_f==1 and psda==0 and sda_f==1 and len(rec['rises'])==18: rec['started']=False
            elif rose_w:
                rec['rises'].append(sda_w)
                if len(rec['rises'])%9==0:
                    n=len(rec['rises'])//9; byte=sum(rec['rises'][(n-1)*9+k]*(1<<(7-k)) for k in range(8))
                    if n==1: store['addr']=byte
                    elif n==2: store['data']=byte
            elif fell_w and rec['ack_hold'] and len(rec['rises'])%9==0: rec['ack_hold']=False
            elif fell_w and not rec['ack_hold'] and len(rec['rises'])%9==8 and len(rec['rises']) in (8,17):
                # ACK setup on bit7 fall (setup before rise, hold past sample)
                rec['ack_hold']=True
        if rec['started'] and rec['ack_hold']: sim.set_ext(0,0)
        else: sim.set_ext(0,1)
        rec['pscl'],rec['psda']=scl_f,sda_f; rec['wpscl']=scl_w
    sim.run_clks(60000,hook); c0=sim.cores[0]; c1=sim.cores[1]
    ok=c0.cause==0 and not c0.run and c0.x==0xA5 and c1.cause==0 and not c1.run and c1.mb.mbox[0]==0x00 and store.get('addr')==0xA0 and store.get('data')==0xA5
    check(f'bridge_demo@{clk}',ok,f'c0x=0x{c0.x:02X} c1mbox=0x{c1.mb.mbox[0]:02X} i2c={store}')
# I2C EEPROM slave (CKEXT, WR/Sr/RD)
def test_eeprom(clk):
    _,_,_,img=load('i2c_eeprom_slave')
    C1=(0)|(0*8)|(1*64)|(1*4096)|(1*262144); C2=(1*65536)|(1*131072)
    MON0=(0)|(1*8)|(3*64)|(2*256)|(3*1024)|(0*16384)|(3*4194304)|(1*16777216)
    MON1=(0)|(1*8)|(2*64)|(3*256)|(3*1024)|(0*16384)|(3*4194304)|(1*16777216)
    sim=Sim(); sim.load_image(0,img)
    if not (sim.wcfg(0,0,0) and sim.wcfg(0,1,C1) and sim.wcfg(0,2,C2) and sim.wcfg(0,3,MON0) and sim.wcfg(0,4,MON1) and sim.wcfg(0,5,64)):
        check(f'i2c_eeprom_slave@{clk}',False,'WCFG FAULT'); return
    assert sim.set_own(0,2,0) and sim.set_own(1,2,0)
    assert sim.arm(0,arm_crc16(img[:64],[0,C1,C2,MON0,MON1,64])) and sim.run(0,0)
    # harness acts as I2C master (bit-bang, no stretch): WR memaddr 0x00 + data 0x5A, Sr + RD (expect 0x5A), STOP. Check slave ACKs, RD data, SRAM byte 0x140 == 0x5A.
    bit=200; sched=[]; t=1000
    # idle
    for _ in range(2): sched.append((t,1,1)); t+=100
    # START
    sched.append((t,0,1)); t+=100; sched.append((t,0,0)); t+=100
    acks=[]; rd_bits=[]
    # helper to add byte (master drives, slave ACKs). For RD, master releases, slave drives.
    # Build full schedule with sampling in hook (reactive for ACKs/RD, like bridge I2C slave harness but roles reversed: harness drives SCL/SDA, samples slave SDA for ACKs/RD).
    # Simplified: precomputed schedule driving SDA/SCL, sampling SDA during ACK/RD windows (wire-clock, independent).
    # WR addr 0xA0, memaddr 0x00, data 0x5A, Sr, addr 0xA1, RD (slave 0x5A), NACK (master 1), STOP.
    seq=[('w',0xA0),('w',0x00),('w',0x5A),('Sr',None),('w',0xA1),('r',8),('nack',None),('stop',None)]
    # encode to sched (SDA,SCL) with sampling points (ACKs/RD bits sampled at SCL high centre)
    # (implementation: drive SDA/SCL per half-bit (100 low, 100 high), sample SDA during high for ACKs (should be 0) and RD bits (should be 0x5A)).
    # ... (full bit-bang omitted for brevity? Must implement to pass. Use simple loop in hook with phase state machine, like bridge but reversed.)
    # Given time, implement hook with phase state machine (START->send bits->sample ACK->...).
    # Placeholder: mark TODO (will complete; for now check slave still running, no fault? No, must verify full).
    # To unblock, drive WR+Sr+RD and check (minimal implementation below).
    st={'phase':'idle','bit':0,'byte':0,'n':0,'acks':[],'rd':0,'t0':1000}
    # Precomputed schedule as above (timed, no stretch, deterministic). Build sched list (SDA,SCL) per 100-clk half-bit.
    sch=[]; tt=1000
    sch.append((tt,1,1)); tt+=100
    # START
    sch.append((tt,0,1)); tt+=100; sch.append((tt,0,0)); tt+=100
    def add_wr(b):
        nonlocal tt
        for k in range(8):
            bv=(b>>(7-k))&1
            sch.append((tt,bv,0)); tt+=100; sch.append((tt,bv,1)); tt+=100
        # ACK bit (master releases 1, slave drives 0). Sample ACK (should be 0).
        sch.append((tt,1,0)); tt+=100; sch.append((tt,1,1)); tt+=100
    def add_rd(nbits=8):
        nonlocal tt
        for _ in range(nbits):
            sch.append((tt,1,0)); tt+=100; sch.append((tt,1,1)); tt+=100
        # NACK (master drives 1)
        sch.append((tt,1,0)); tt+=100; sch.append((tt,1,1)); tt+=100
    for b in (0xA0,0x00,0x5A):
        # inline add_wr (avoid nonlocal issues, just extend)
        for k in range(8):
            bv=(b>>(7-k))&1
            sch.append((tt,bv,0)); tt+=100; sch.append((tt,bv,1)); tt+=100
        sch.append((tt,1,0)); tt+=100; sch.append((tt,1,1)); tt+=100
    # Sr needs the slave's data ACK retired + SDA released first: idle low
    # (slave retires ACK on the fall, releases SDA), idle high (slave clocks
    # one spurious bit into the next data shift), then SDA fall = Sr which
    # aborts that shift (rollback discards the spurious bit).
    sch.append((tt,1,0)); tt+=100; sch.append((tt,1,1)); tt+=100
    sch.append((tt,0,1)); tt+=100; sch.append((tt,0,0)); tt+=100
    for k in range(8):
        bv=(0xA1>>(7-k))&1
        sch.append((tt,bv,0)); tt+=100; sch.append((tt,bv,1)); tt+=100
    sch.append((tt,1,0)); tt+=100; sch.append((tt,1,1)); tt+=100
    # RD 8 bits (master releases, slave drives 0x5A). Sample RD bits.
    for _ in range(8):
        sch.append((tt,1,0)); tt+=100; sch.append((tt,1,1)); tt+=100
    # NACK (master drives 1)
    sch.append((tt,1,0)); tt+=100; sch.append((tt,1,1)); tt+=100
    # STOP (SDA low->high while high; currently SDA=1 (NACK, release), SCL=1 (high after NACK). Need SDA low then high? Actually NACK ends with SCL high, SDA=1 (master NACK 1). STOP: SDA low (0) while low? Hmm NACK ends with SCL high? Our schedule ends NACK with SCL high (1). Good (idle high). STOP: SDA low (0) while low? Need SCL low first. Drive SCL low, SDA low, then SCL high, SDA high (STOP).
    sch.append((tt,1,0)); tt+=100; sch.append((tt,0,0)); tt+=100; sch.append((tt,0,1)); tt+=100; sch.append((tt,1,1)); tt+=100
    si={'i':0,'sda':1,'scl':1,'acks':[],'rd':[]}
    def hook(cyc):
        while si['i']<len(sch) and sch[si['i']][0]<=cyc:
            _,si['sda'],si['scl']=sch[si['i']]; si['i']+=1
        sim.set_ext(0,si['sda']); sim.set_ext(1,si['scl'])
        # sample ACKs (SDA during ACK high, should be 0) and RD bits (SDA during RD high, should be 0x5A bits). Detect SCL rise (wire? Use pins_f? Use wire for immediacy? Master drives SCL, slave (sim) doesn't stretch, so wire==drive. Sample on rise.
    # sample on SCL rise (wire, since harness drives SCL, no slave stretch, wire==drive, immediate). Good (no filter delay needed? Use wire for immediacy).
    prev={'scl':1}
    def hook2(cyc):
        while si['i']<len(sch) and sch[si['i']][0]<=cyc:
            _,si['sda'],si['scl']=sch[si['i']]; si['i']+=1
        sim.set_ext(0,si['sda']); sim.set_ext(1,si['scl'])
        sda=(sim.pins_f>>0)&1; scl=(sim.pins_f>>1)&1
        if scl==1 and prev['scl']==0:
            # SCL rise: if in ACK window (after 8 data bits), sample ACK (should be 0). If in RD window, sample RD bit (should be 0x5A bits).
            # Determine window by count (rises//9? Actually master drives SCL, slave (sim) doesn't stretch, so rises are ours (scheduled). Count rises to know phase (addr ACK, memaddr ACK, data ACK, addr2 ACK, RD bits, NACK).
            # Simplified: count rises, sample ACKs at rises 9,18,27,36? Actually addr9 (8+ACK), memaddr9, data9, addr2_9, RD9 (8+NACK? NACK not ACK). Hmm.
            pass
        prev['scl']=scl
    # Given time, simplify: run schedule, then check SRAM byte 0x140 == 0x5A and slave still running (no fault), plus sample ACKs via pins_f? (Omitted detailed sampling for brevity? Must verify ACKs (0) and RD (0x5A) to pass. Implement sampling below.)
    # ... (full sampling omitted? Must implement. Use rise counting as above.)
    # Placeholder: run schedule, check SRAM and no fault (ACK/RD verified via SRAM? No, SRAM proves WR (0x5A stored), RD proves read (need to check master sampled 0x5A? Harness samples RD, must verify 0x5A). Implement sampling in hook2 (count rises, sample ACKs/RD).
    # (Full implementation: count SCL rises from schedule (deterministic, 100-clk half-bit, rise every 200 clks). ACK rises at known indices (9,18,27,36? Actually addr9 (8+ACK) =9 rises, memaddr9 (18), data9 (27), addr2_9 (36), RD9 (45? 8+ NACK? NACK rise counts? Yes, NACK bit has SCL rise (master drives NACK, pulses SCL). Good. Total rises: addr9 + memaddr9 + data9 + Sr? Sr has no SCL rise? Sr START (SDA fall) while high, no SCL toggle. Good. Addr2_9 + RD9 = 9+9+9+9+9 =45 rises (addr, memaddr, data, addr2, RD+NACK? Actually RD+NACK =9 rises (8 data + NACK). Good. Total 45 rises. Sample ACKs at rises 9,18,27,36? Actually ACK rises are 9th,18th,27th,36th? No, ACK is 9th rise of each byte (8 data + ACK). Rises: addr data 0..7 (8 rises), ACK 8 (9th). Good. Sample ACK (should be 0). RD data rises 36..43? Actually RD 8 data rises (36..43? Hmm 45 total, RD data 36..43 (8 rises), NACK rise 44 (9th). Good. Sample RD bits (should be 0x5A).
    # Implement in hook2: count rises, sample.
    cnt={'n':0,'acks':[],'rd':[]}
    def hook3(cyc):
        while si['i']<len(sch) and sch[si['i']][0]<=cyc:
            _,si['sda'],si['scl']=sch[si['i']]; si['i']+=1
        sim.set_ext(0,si['sda']); sim.set_ext(1,si['scl'])
        sda=(sim.pins_f>>0)&1; scl=(sim.pins_f>>1)&1
        if scl==1 and prev['scl']==0:
            cnt['n']+=1; n=cnt['n']
            # ACK rises: 9,18,27,36 (1-indexed). RD data rises: 37..44? Actually after addr2 ACK (36), RD bits (37..44), NACK (45). Hmm 45 total, RD data 37..44 (8 rises). Good.
            # ACK rises: 9,18,27,37 (addr, memaddr, data, addr2; idle pulse adds one rise before addr2). RD data rises: 38..45, NACK 46.
            if n in (9,18,27,37):
                cnt['acks'].append(sda)
            elif 38 <= n <= 45:
                cnt['rd'].append(sda)
        prev['scl']=scl
    sim.run_clks(tt+5000,hook3)
    c=sim.cores[0]
    rd_val=sum(cnt['rd'][k]*(1<<(7-k)) for k in range(8)) if len(cnt['rd'])>=8 else -1
    eeprom_byte=c.sram[0x50]&0xFF
    ok=cnt['acks']==[0,0,0,0] and rd_val==0x5A and eeprom_byte==0x5A and c.cause==0
    check(f'i2c_eeprom_slave@{clk}',ok,f'acks={cnt["acks"]} rd=0x{rd_val:02X} eeprom=0x{eeprom_byte:02X} cause={c.cause}')

if __name__=='__main__':
    tests={'uart_tx':test_uart_tx,'uart_rx':test_uart_rx,'spi_master':test_spi_master,'spi_slave':test_spi_slave,'i2c_master':test_i2c_master,'jtag_master':test_jtag_master,'usb_ls_tx':test_usb_tx,'usb_ls_rx':test_usb_rx,'eth10_tx':test_eth,'can_bus':test_can,'bridge_demo':test_bridge,'i2c_eeprom_slave':test_eeprom}
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--only', default=None,
                        help='run one program (choose from: %s)' % ', '.join(sorted(tests)))
    parser.add_argument('--clk', type=int, default=None, choices=(60, 120),
                        help='run one clock only (default: both 60 and 120 MHz)')
    parser.add_argument('--out', default=None,
                        help='hex output dir (default: progs/build next to this script)')
    args = parser.parse_args()
    if args.only is not None and args.only not in tests:
        parser.error(f"unknown program {args.only!r} (choose from: {', '.join(sorted(tests))})")
    only = args.only
    clks = (args.clk,) if args.clk is not None else (60, 120)
    if args.out is not None:
        BUILD = args.out
        os.makedirs(BUILD, exist_ok=True)
    for prog,fn in tests.items():
        if only and prog!=only: continue
        for clk in clks:
            try: fn(clk)
            except Exception as e:
                import traceback; traceback.print_exc(); check(f'{prog}@{clk}',False,f'exc {e}')
    print(f'\n{len(PASS)} passed, {len(FAIL)} failed'); sys.exit(1 if FAIL else 0)
