"""Run the NI 26.8 holdoff builders and Topaz setup on a virtual bus.

Attribute storage, device timing inputs, and the TClk lookup are test
doubles. The builder dependencies, interval rounding and register writes
run from the digest-pinned NI objects. No driver or instrument is opened.
"""
from pathlib import Path
import io
import json
import math
import re
import struct
import sys

from elftools.elf.elffile import ELFFile
from trace_edge_levels import Builder,bits,fp
from trace_calibration import STACK,regid,Machine,READ_EXEC
from trace_probe_route import DMF

# public ID, start/end of registration, internal ID, dependency node,
# builder input and location in the complete settings structure.
FIELDS={
 'TRIGGER_HOLDOFF':(0x1312e0,0xdcd51,0xdcd6c,0x1484,0x2f80,0xe8,0x1f8),
 'START_TO_REF_TRIGGER_HOLDOFF':(0x118c97,0xdcd7e,0xdcd99,0x21c0,0x3298,0xf0,0x200),
}

def attributes(directory):
    header=(directory/'files/usr/include/niScope.h').read_text(encoding='latin1')
    data=(directory/'files/usr/lib/x86_64-linux-gnu/libniscopedmf2u.so.26.8.0').read_bytes()
    m=Machine(data,DMF)
    m.u.mem_map(0xdc000,0x3000,READ_EXEC)
    m.u.mem_write(0xdc000,data[0xdc000:0xdf000])
    for name,(number,start,stop,internal,*_) in FIELDS.items():
        pattern=rf'^#define\s+NISCOPE_ATTR_{name}\s+.*//\s*{number}\s+\(0x{number:x}\),\s*ViReal64\s*$'
        assert len(re.findall(pattern,header,re.M))==1
        m.run(start,stop)
        assert [m.arg(k) for k in range(1,5)]==[number,internal,1,4]

def release(blob):
    # Resolve the unstripped type identity and its last virtual method.
    elf=ELFFile(io.BytesIO(blob))
    r=elf.get_section_by_name('.rela.dyn')
    dyn=elf.get_section(r['sh_link'])
    symbols={i:x['st_value'] for i,x in enumerate(dyn.iter_symbols())}
    v={loc:(add if meta==8 else symbols[meta>>32]+add)
       for loc,meta,add in struct.iter_unpack('<QQq',r.data())}
    tag=v[0x490c38]
    assert tag==0x4907e8 and b'tLizardHoldoffSettingsBuilder' in blob[v[tag+8]:v[tag+8]+96]
    assert v[0x490c40+0x58]==0x278a30
    tag=v[0x490900-8]
    assert tag==0x490740 and b'tLizardBoardRateSettingsBuilder' in blob[v[tag+8]:v[tag+8]+96]
    assert v[0x490900+0x58]==0x275980
    return v[0x490c40+0x58]

class Holdoff(Builder):
    relative=0x1370
    def __init__(self,blob):
        super().__init__(blob)
        self.params=self.allocate(0xe00)
        self.dispatch=release(blob)
        self.bank=self.allocate(0x1b000)
        self.parent=self.allocate(0x7800)
        self.out=self.allocate(0x5b8)
        self.obj=self.parent+self.relative
        self.cal=self.allocate(0x100)
        self.put(self.cal,self.access)
        self.main={}
        self.entries={}
        self.put(self.params+0x5d0,16,4)
        self.put(self.params+0x5d8,1,4)
        self.hook(0x2461d0,self.header)
        self.bind()

    def piece(self,pc,end,**regs):
        self.u.reg_write(regid('rsp'),STACK-8)
        for name,value in regs.items():
            self.u.reg_write(regid(name),value)
        self.run(pc,end,20000)

    def bind(self):
        for (lo,hi),(_,_,_,internal,node,_,_) in zip(((0x1bc77c,0x1bc798),(0x1bc552,0x1bc56d)),FIELDS.values()):
            self.piece(lo,hi,rbx=self.bank)
            assert self.arg(0)==internal and self.arg(1)==self.bank+node
            self.piece(0x19bae2,0x19bb1a,rbx=self.bank+node)
            assert self.get(self.bank+node+0xf8)==0x45efc0
        for field in (0x3078,0x3390,0x3288,0x3180,0x2050,0xa4a8,0xa5b0,
                      0x16e28,0x16720,0x176e0,0x177a8,0x172e8,0x173b8,0x17088):
            self.put(self.bank+field,self.access)
        self.piece(0x1e8809,0x1e8832,rbx=self.parent,rbp=self.params,
                   r12=self.bank,r13=self.status,r14=self.out,r15=self.cal)
        for _,_,_,_,node,field,offset in FIELDS.values():
            assert self.get(self.obj+field)==self.main[node+0xf8]
            assert self.get(self.obj+(0x170 if field==0xe8 else 0x168))==self.out+offset
        assert self.get(self.obj+0x160)==self.main[0x17088]

    def header(self,*_):
        assert (self.arg(0),self.arg(1),self.arg(2))==(self.obj,self.params,self.status)
        self.put(self.obj+0xd8,self.params)
        self.put(self.obj+0xd0,1,4)
        self.ret()

    def ext(self,u,addr,*_):
        assert addr==0x150310 and 'tEEPromID' in self.proxies[addr]
        pair=self.arg(1)
        assert self.get(pair,4)==0x1d
        self.ret(self.arg(0))

    def proxy(self,u,addr,*_):
        p=self.arg(0)
        method=addr-0x600000
        if method==0x10 or (method==0x20 and p-self.bank in (0xa4a8,0xa5b0)):
            assert p-self.bank not in self.main and self.arg(1)==self.obj and self.arg(2)==self.status
            x=self.allocate(0x20)
            self.put(x,self.access)
            self.main[p-self.bank]=x
            self.entries[x]=p-self.bank
            return self.ret(x)
        if method==0x98:
            assert p==self.cal and self.arg(2)==self.status
            return self.ret(0)
        field=self.entries[p]
        if method==0x20 and field in (0xa4a8,0xa5b0):
            assert self.arg(2)==self.status
            self.published[field]=fp(self.get(self.arg(1)))
            return self.ret()
        assert method in (0x20,0x28) and self.arg(1)==self.status,(hex(method),hex(field))
        self.seen.add(field)
        return self.ret(p+8)

    def evaluate(self,seconds,start,unit,*,pre=1280000,post=1359936):
        self.seen=set()
        self.published={}
        for field,val in ((0x3078,seconds),(0x3390,start),(0x3288,27.5),(0x3180,0.),
                          (0x2050,0.),(0x16e28,0),(0x16720,0),(0x176e0,pre),(0x177a8,post),
                          (0x172e8,1.25e9),(0x173b8,2.5e9),(0x17088,unit)):
            self.put(self.main[field]+8,bits(val) if isinstance(val,float) else val)
        self.u.mem_write(self.out,b'\x5a'*0x5b8)
        self.call(self.dispatch,self.obj,self.status)
        assert {0x3078,0x3390,0x17088}<=self.seen
        expected=(math.ceil(seconds/unit),math.ceil(start/unit))
        raw=bytes(self.u.mem_read(self.out,0x5b8))
        assert raw==b'\x5a'*0x1f8+struct.pack('<QQ',*expected)+b'\x5a'*(0x5b8-0x208)
        return struct.unpack_from('<QQ',raw,0x1f8)

class Timebase(Holdoff):
    relative=0x6f48

    def bind(self):
        self.fields=(0x1c48,0x7578,0x7680,0x16ef0,0x16fb8,0x17088,0x173b8,0x17488,0x19db0,0x17550)
        for field in self.fields:
            self.put(self.bank+field,self.access)
        self.piece(0x349ac7,0x349af8,rbx=self.parent,rbp=self.out+0x1b0,
                   r12=self.params,r13=self.bank,r14=self.status,r15=self.out)
        for i,field in enumerate(self.fields):
            assert self.get(self.obj+0xe0+8*i)==self.main[field]
        assert self.get(self.obj+0x148)==self.out+0x1b0+0x120

    def proxy(self,u,addr,*_):
        p=self.arg(0)
        method=addr-0x600000
        if method in (0x10,0x18):
            assert (method==0x18)==(p-self.bank in (0x17088,0x173b8,0x17488))
            return super().proxy(u,0x600010)
        field=self.entries[p]
        if method==0x20 and field in (0x17088,0x173b8,0x17488):
            assert self.arg(2)==self.status
            self.published[field]=fp(self.get(self.arg(1)))
            return self.ret()
        return super().proxy(u,addr)

    def quantum(self,hi,lo,base,interleave):
        self.seen=set()
        self.published={}
        # Enter after clock selection. The divisors for two independent
        # published frequencies are fixtures and do not feed the quantum.
        for field,value in ((0x7680,bits(base)),(0x16ef0,hi),(0x16fb8,lo),(0x17550,interleave)):
            self.put(self.main[field]+8,value)
        self.put(self.params+0x318,8,4)
        self.put(self.params+0x868,1,4)
        self.piece(0x275a27,0x275b5c,rbx=self.obj,rbp=self.status,r12=1)
        assert self.seen=={0x7680,0x16ef0,0x16fb8,0x17550}
        unit=self.published[0x17088]
        assert unit==fp(self.get(self.out+0x1b0+0x120))==1./base/interleave/(hi-lo)
        return unit

def sweep(directory, deadline=40000):
    assert deadline in (40000,100000,200000)
    from trace_rate_binding import Clock
    from trace_segmented import controller
    attributes(directory)
    blob=(directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    clock=Clock(directory,2)
    clock.bind_flags()
    divider,rows,w=clock.issue(1,3,0)
    assert divider==1 and len([r for r in rows if r[1:3]==(2,4)])>=2
    hz=fp(w[0xe8])
    assert hz==2.5e9
    tick=Timebase(blob)
    hold=Holdoff(blob)
    rates=[]
    count=probes=nonzero=0
    for hi,lo in ((171,73),(178,75)):
        unit=tick.quantum(hi,lo,hz/2,2)
        assert tick.quantum(hi,lo,hz,1)==unit
        intervals={}
        for us in (0,2500,5000,10000,20000):
            first,second=hold.evaluate(us/1e6,0.,unit)
            wanted=us*625//4
            assert wanted*4==us*625 and not second and first==wanted*16*(hi-lo)
            intervals[us]=(first,second,257*16*(hi-lo))
            rates.append(dict(lo=lo,hi=hi,holdoffUS=us,interval=first,referenceTicks=wanted))
        for slots in ((2,4,8) if deadline==40000 else (2,4,8,16)):
            for origin in range(4):
                control=None
                for us,values in intervals.items():
                    # A hardware aperture covers 330001 ticks, just over
                    # 2112 us. A zero delay retains the native spacing.
                    if max(330001,us*625//4)*(slots-1)+330001 >= deadline*625//4:
                        continue
                    _,ops=controller(slots,True,origin,tdc=(hi,lo),intervals=values)
                    writes=[(a,x) for op,a,x in ops if op=='W']
                    selected=[(a,x) for a,x in writes if a in (0x201c8,0x201cc,0x201d0)]
                    assert selected==[(0x201cc,us*625//4),(0x201c8,0),(0x201d0,257)]
                    # All of the baseline writes, including the advance
                    # interval, must be preserved in the same order.
                    if us==0:
                        control=writes
                    else:
                        assert writes==[(a,x if a!=0x201cc else us*625//4) for a,x in control]
                        nonzero+=1
                    count+=1
        # Positive control for the distinct start-to-reference property.
        first,second=hold.evaluate(0.,.0025,unit)
        assert not first and second==intervals[2500][0]
        _,ops=controller(2,True,tdc=(hi,lo),intervals=(first,second,257*16*(hi-lo)))
        assert [(a,x) for op,a,x in ops if op=='W' and a in (0x201cc,0x201c8,0x201d0)]==[
            (0x201cc,0),(0x201c8,390625),(0x201d0,257)]
        probes+=1
    assert (count,nonzero,probes)=={40000:(96,72,2),100000:(136,104,2),200000:(152,120,2)}[deadline]
    return dict(source='NI-SCOPE 26.8 offline, synthetic inputs and bus',
                attributes={name:spec[0] for name,spec in FIELDS.items()},
                fullRate=int(hz),configurations=count,nonzero=nonzero,
                startToReferenceControls=probes,advanceTicks=257,intervals=rates)

if __name__=='__main__':
    if __debug__ and len(sys.argv)==3 and sys.argv[2]=='--wait':
        print(json.dumps(dict(source='simulation',physicalDMA=False,
                              hostWaitVerified=False,windows=[
            dict(waitUS=t,**sweep(Path(sys.argv[1]),t)) for t in (100000,200000)]),indent=2))
        sys.exit(0)
    if not __debug__ or len(sys.argv) not in (2,3):
        sys.exit('run with assertions enabled: trace_holdoff.py DIRECTORY [OUTPUT.json]')
    data=sweep(Path(sys.argv[1]))
    if len(sys.argv)==3:
        Path(sys.argv[2]).write_text(json.dumps(data,indent=2)+'\n')
    print('NI holdoff: 96 setups, 72 nonzero intervals, 2 start-to-reference controls')
