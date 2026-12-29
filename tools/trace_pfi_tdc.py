"""NI 26.8 PFI 0 fine timing and PFI acquisition events, virtual bus only.

The expert and kernel execute separately. Injected values include the
terminal string, calibration bounds, the other channels' inactive state and
the chosen order of field commits. No pins, edges or elapsed times measured.
"""
from pathlib import Path
import struct
import sys
import json
from trace_trigger_binding import BoundTiming, Routing
from trace_edge_path import Analog
from trace_mru import fixture
from trace_route_clocks import DSF
from trace_route_fields import Fabric, flatten
from trace_route_requests import Oracle, Reservation

class PFI(BoundTiming):
    def mock(self,u,addr,*args):
        if addr!=0x19bd80:
            return super().mock(u,addr,*args)
        assert self.arg(1)==self.dep[0x130]+8
        key=self.source.encode("utf-32-le")
        pos=self.allocate(128)
        self.u.mem_write(pos,key+bytes(4))
        self.u.mem_write(self.arg(0),struct.pack('<4Q',pos,pos+len(key),0,0))
        self.constructed+=1
        self.ret(self.arg(0))

    def digital(self,name,lo,hi):
        self.source=name
        self.constructed=0
        self.time={35:hi,36:lo}
        self.writes,self.reads={},[]
        for pos in (0xe0,0xe8,0xf0,0xf8,0x110,0x118,0x120,0x128,0x130,0x138):
            self.dep_value(pos,0)
        self.dep_value(0x100,0x27a6)
        self.u.mem_write(self.config,b"x"*0x700)
        self.call(0x360750,self.obj,self.status)
        assert self.constructed==1 and self.reads==[{'field':36},{'field':35}]
        flag=int(name.upper()=="PFI0")
        assert {k:v&0xffffffff for k,v in self.writes.items()}=={
            0xf0:lo,0xf8:hi,0x118:lo,0x120:hi,0xe0:flag,0xe8:flag,0x110:flag,0x128:flag}
        assert self.get(self.config+0x3c0,4)==flag
        return flag


def kernel(rt,sim,name,edge,flag):
    rt.attr(0x2c60,0x27a6)
    assert rt.outputs[rt.get(rt.root+0x6120+0xf0)]==0x37e8
    rt.attr(0x37e8,10280 if edge else 10171)
    rt.attr(0x3a40,10171 if edge else 10280)
    rt.attr(0xe478,0x27f6)
    rt.attr(0x3598,10050)
    rt.text(0x3940,"0")
    rt.u.mem_write(rt.providers[0x3498]+8,struct.pack("<d",1e6))
    start=rt.settings+0x3a8
    rt.u.mem_write(start,bytes(4*21))
    for ai,offset in [(0x266050,0x6120),(0x2665f0,0x5cd8),(0x374470,0x90a0),(0x266cd0,0x91f8),(0x263a40,0x5dd0)]:
        rt.call(ai,rt.root+offset,rt.status)
    rt.put(start+24,flag,4)
    vals=[rt.get(start+4*i,4) for i in range(9)]
    assert vals==[0,0,0,edge,1,0,flag,0,1] and rt.get(start+68,4)==2
    q=sim.q
    cfg=q.b+0x3a8
    settings=vals+sim.trigger[9:]
    settings[17]=rt.get(start+68,4)
    for k,v in enumerate(settings):q.p(cfg+4*k,v,4)
    q.ops.clear()
    q.call(3626,q.m+0x448,cfg,q.status)
    # Only the edge and TDC gating are used by the Mac implementation.
    # NI also rewrites analog channel defaults; do not replay these.
    observed=[v for a,v in sim.flush() if a==0x20e0c]
    expected=0x200020 | (12 if flag else 0) | (2 if edge else 0)
    assert observed==[expected]
    return dict(source=name,rising=bool(edge),tdc=bool(flag),control=hex(expected))


def replay(directory):
    x,names,edges,rows,through,_=fixture(directory)
    guest=Reservation(x)
    oracle=Oracle(edges,rows,through)
    f=Fabric(rows)
    dsf=DSF()
    choices=[list(inputs.values()) for _,_,inputs in rows]

    def select(a,b):
        guest.clear()
        found=oracle.verify(guest,a,b,0,1,{})
        path=found["selectors"]
        assert found["nodes"]==([37,69,40] if a==37 else [a,b])
        return flatten(choices[r][i] for r,i in path),flatten(rows[r][1] for r,_ in reversed(path))

    blob=(directory/"files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0").read_bytes()
    timer=PFI(blob)
    timer.connect()
    rt=Routing(blob)
    rt.routed(("0","1","TRIG"))
    sim=Analog(directory,band=20)
    gates=[]
    for name in ("PFI0","PFI1","PXI_Trig0","pfi0","PFI","PFI0x"):
        for lo,hi in ((80,180),(61,198)):
            timer.digital(name,lo,hi)
    for name in ("PFI1","PFI0"):
        for rising in (1,0):
            gates.append(kernel(rt,sim,name,rising,timer.digital(name,80,180)))
    # Reference edge selection is delegated to the TDC on this route.
    # Test the reference crosspoint with the same reference shadow as NI.
    q=sim.q
    for i,v in enumerate((0,0,1,3,0)):
        q.p(q.b+0xc0+3*20+i*4,v,4)
    q.ops.clear()
    q.call(2286,q.m+0xef8,q.b+0xc0,1,q.status)
    q.call(3755,q.m+0x800,q.status)
    q.call(3759,q.m+0x800,q.status)
    init=q.section()
    assert ("W",0x20a58,0) in init and ("W",0x20b1c,15) in init
    sim.route(20,37)
    sim.route(25,69)
    sim.route(0,12)
    writes=q.section()
    assert writes==[("W",0x20a58,0x200148),("W",0x20b1c,0x6000f),("W",0x20e00,0x109f)]
    assert names["PFI0"]==12 and names["TDCInput"]==43 and (13,0) not in rows[0][2]
    assert names["TDCOutputEnabled"]==37 and names["ReferenceTrigger"]==40
    fine,_=select(12,43)
    clock,_=select(46,11)
    assert dsf.commit(0x10df,tuple(fine))[:2]==(0x109f,1)
    assert dsf.commit(0x10df,tuple(fine+clock))[:2]==(0x109b,1)
    assert dsf.commit(0x10df,tuple(clock+fine))[:2]==(0x109b,1)
    setup,_=select(37,40)
    outputs=[]
    for pin in (0,1):
        for name,node,code in (("AcquisitionRunningEvent",22,0x58),("AcquisitionActiveEvent",23,0x5a),
                               ("ReferenceTrigger",40,0x22)):
            assert names[name]==node
            on,off=select(node,12+pin)
            f.fresh()
            # The fixture starts at reset (0x4000). The actual reference
            # configuration above has cleared that field already.
            assert f.commit([((8<<27)|2,0)]+setup)==[("0x20a58","0x200148"),("0x20b1c","0x6000f")]
            adr=hex(0x20a30+4*pin)
            enable=f.commit(sorted(on,key=lambda x:x[0]&0x7ffffff))
            assert enable==([("0x20a58","0x640148")] if node==40 else [])+[(adr,hex(code|0x100))]
            assert f.commit(off)==[(adr,hex(code))]
            assert f.commit([(k,0) for k,_ in on if k&0x7ffffff in (14,15)])==[(adr,"0x0")]
            clear=f.commit([(k,0) for k,_ in on if k&0x7ffffff==2])
            assert clear==([("0x20a58","0x200148")] if node==40 else [])
            outputs.append(dict(pin=pin,event=name,select=enable,disable=hex(code),clearReceiver=clear))
    return dict(virtual=True,digitalMode="0x27a6",terminalChecks=12,polarity=gates,
                referenceRoute=[(hex(a),hex(v)) for _,a,v in writes],outputs=outputs)


if __name__=="__main__":
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python3 -B tools/trace_pfi_tdc.py NI_LINUX_DIRECTORY")
    print(json.dumps(replay(Path(sys.argv[1])),indent=2))
