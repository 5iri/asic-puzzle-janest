# holdfix.py in.v out.v CELL N : post-synthesis hold fix. Chains N CELL delay cells in front of every
# SRAM A_ADDR/A_DIN/A_WEN/A_REN/A_MEN pin (macro hold is 855 ps at the slow corner).
# Use: python3 pe256/rtl/tools/holdfix.py cells_delay.v cells_delay_hf.v sg13cmos5l_dlygate4sd3_1 1 [PIN,PIN..]
# Recommended: pin-level on A_ADDR,A_DIN then holdfix2.py (path-level) for the rest:
#   holdfix.py in.v t.v sg13cmos5l_dlygate4sd3_1 1 A_ADDR,A_DIN && holdfix2.py t.v out.v
import re,sys
src,dst,cell,n=sys.argv[1],sys.argv[2],sys.argv[3],int(sys.argv[4])
PINS=tuple(sys.argv[5].split(",")) if len(sys.argv)>5 else ("A_ADDR","A_DIN","A_WEN","A_REN","A_MEN")
t=open(src).read()
body_spans=[(m.group(1),m.group(2),m.group(3),m.start(2),m.end(2)) for m in re.finditer(r'(RM_IHPSG13_\w+\s+\S+\s*\()(.*?)(\n\s*\);)',t,re.S)]
cells=[]; wires=[]; k=[0]
def fix(net):
    net=net.strip()
    if net.startswith("1'b"): return net
    prev=net
    for j in range(n):
        w="_hold%d_"%k[0]; k[0]+=1; wires.append(w)
        cells.append("  %s hfx%d (.A(%s), .X(%s));"%(cell,k[0],prev,w)); prev=w
    return prev
def rep(mm):
    pin,val=mm.group(1),mm.group(2)
    if pin not in PINS: return mm.group(0)
    if val.startswith("{"):
        return ".%s({%s})"%(pin,", ".join(fix(x) for x in val[1:-1].split(",")))
    return ".%s(%s)"%(pin,fix(val))
for _head,_body,_tail,_bs,_be in reversed(body_spans):
    t=t[:_bs]+re.sub(r'\.(\w+)\((\{[^}]*\}|[^()]*)\)',rep,_body)+t[_be:]
if not body_spans or not wires:
    print("inserted 0"); open(dst,'w').write(t); sys.exit(0)
i=t.index(body_spans[0][0].split()[0], 0)
ins="  wire "+", ".join(wires)+";\n"+"\n".join(cells)+"\n"
t=t[:i]+ins+t[i:]
open(dst,'w').write(t); print("inserted",len(cells))
