#!/usr/bin/env python3
"""NI-TClk 26.8 measurement dispatch and Topaz PXI route cross-check.

Usage: trace_tclk_group.py SCOPE_DIR TCLK_DIR

The user libraries run only in an isolated x86 guest. Session objects and
virtual tables are installed explicitly. Replace locks, session management,
kernel transport and the final correction with stubs. The averaging cases
exercise the wrapped-difference loop with a test period and synthetic times.
"""
import hashlib
import io
import json
from pathlib import Path
import struct
import sys

from elftools.elf.elffile import ELFFile
from unicorn import Uc, UC_ARCH_X86, UC_MODE_64, UC_HOOK_CODE, UC_PROT_EXEC, UC_PROT_READ, UC_PROT_WRITE
from unicorn.x86_const import (UC_X86_REG_RAX as AX, UC_X86_REG_RDI as DI, UC_X86_REG_RSI as SI,
                              UC_X86_REG_RDX as DX, UC_X86_REG_RCX as CX, UC_X86_REG_R8 as R8,
                              UC_X86_REG_R9 as R9, UC_X86_REG_XMM0 as XMM0, UC_X86_REG_RIP as IP, UC_X86_REG_RSP as SP)

TCLK, JEL, SCOPE = 0x1000000, 0x2000000, 0x3000000
RAM, STUB, END = 0x4000000, 0x5000000, 0x6000000
ARM, READ, EMIT, RELEASE = 0x41a, 0x3f2, 0x42e, 0x424


class Program:
    def image(self, file, base, digest):
        blob = file.read_bytes()
        assert hashlib.sha256(blob).hexdigest()==digest, file.name
        elf = ELFFile(io.BytesIO(blob))
        section = elf.get_section_by_name(".text")
        address = base+section["sh_addr"]
        begin = address & ~4095
        end = (address+section["sh_size"]+4095) & ~4095
        self.u.mem_map(begin,end-begin,UC_PROT_READ|UC_PROT_EXEC)
        self.u.mem_write(address, section.data())
        if base==TCLK:
            # Only constants touched by the wrapped-difference calculation.
            section=elf.get_section_by_name(".rodata")
            self.u.mem_map(base+0x79000,4096,UC_PROT_READ)
            for at,v in ((0x79ab8,.25),(0x79ac0,.75)):
                raw=section.data()[at-section["sh_addr"]:at-section["sh_addr"]+8]
                assert struct.unpack("<d",raw)[0]==v
                self.u.mem_write(base+at,raw)
            assert begin==base+0x10000
        if base==SCOPE:
            assert begin==base+0x7d000
            self.u.mem_map(base+0x7b000,8192,UC_PROT_READ|UC_PROT_EXEC)
            # The readout adapter converts a synthetic reply using these
            # two units. Map just the required pages as read-only data.
            ro=elf.get_section_by_name(".rodata")
            self.u.mem_map(base+0x189000,4096,UC_PROT_READ)
            for offset,scale in ((0x189000,2.5e9),(0x189008,1e-7)):
                raw=ro.data()[offset-ro["sh_addr"]:offset-ro["sh_addr"]+8]
                assert struct.unpack("<d",raw)[0]==scale
                self.u.mem_write(base+offset,raw)
        return {base+r["r_offset"]: base+r["r_addend"] for r in
                elf.get_section_by_name(".rela.dyn").iter_relocations() if r["r_info_type"]==8}

    def put(self, address, value):
        self.u.mem_write(address, struct.pack("<Q",value))

    def get(self, address):
        return struct.unpack("<Q",self.u.mem_read(address,8))[0]

    def __init__(self, kit, libraries):
        self.u = Uc(UC_ARCH_X86,UC_MODE_64)
        rel = self.image(libraries/"libnitclk.so.26.8.0", TCLK,
                         "63f59a3c301c9749915fb63ceefea40f6fb3d2965a6c5b10e93415bef086f52f")
        rel.update(self.image(libraries/"libnijelu.so.26.8.0", JEL,
                              "d4d809b2f2267f99275ffa39cbda3d29c71855bfefbfbd202976947706567153"))
        rel.update(self.image(kit/"files/usr/lib/x86_64-linux-gnu/libnihsdru.so.26.8.0", SCOPE,
                              "3947ab95d5ce6f1b5d1cfcbe021d22df6c73c115149cc30277cb7fee6aba3ccf"))
        self.u.mem_map(RAM,0x100000,UC_PROT_READ|UC_PROT_WRITE)
        self.u.mem_map(STUB,4096,UC_PROT_READ|UC_PROT_EXEC)
        self.u.hook_add(UC_HOOK_CODE,self.visit)
        # Private guest copies of the selected ABI slots. The driver client
        # uses a synthetic, zero-offset subobject for its virtual base.
        self.table=RAM+0x2000
        tab=self.table
        for offset,table,slots in (
            (0,TCLK+0xd2280,(0x40,0x48,0x288,0x50)),
            (0x400,TCLK+0xd2730,(0xc0,0xc8,0xd0,0xe0)),
            (0x800,JEL+0x34360,(0,8,16,32)),
            (0x1000,SCOPE+0x1e2f00,(0x68,0x70,0x78,0x98))):
            for slot in slots:
                self.put(tab+offset+slot,rel[table+slot])
        for slot in (0x120,0x128):
            self.put(tab+0x1000+slot,rel[SCOPE+0x1e2ba8+slot])
        self.put(tab+0xc20,STUB)
        self.put(tab+0xc28,STUB+8)
        self.put(tab+0x1518,STUB+16)
        self.session=RAM+0x10000
        self.array=RAM+0x200
        self.put(RAM+0x30,self.array)
        for i in range(9):
            p=self.session+0x1000*i
            self.put(self.array+8*i,p)
            self.put(p,tab)
            self.put(p+0x10,p+0x100)
            self.put(p+0x44,i)
            self.put(p+0x100,tab+0x400)
            self.put(p+0x138,tab+0x800)
            self.put(p+0x140,p+0x200)
            self.put(p+0x200,tab+0xc00)
            self.put(p+0x300,tab+0x1000)
            self.put(p+0x308,p+0x400)
            self.put(p+0x400,tab+0x1500)

    def visit(self,u,where,size,_):
        value=0
        if where in (TCLK+0x2c020,TCLK+0x2c080,TCLK+0x6ee70,JEL+0x123b0,
                     TCLK+0x10560,TCLK+0x1eb70,STUB,SCOPE+0x7b8e0,SCOPE+0x7b5a0):
            pass
        elif where==TCLK+0x1fe10 and not self.rounds:
            # Sequence-only trials stop after one qualification reading.
            pass
        elif where in (TCLK+0x18950,TCLK+0x18b50):
            assert u.reg_read(DX)==self.n
            self.vector+=256
            value=self.vector
            self.u.mem_write(value,bytes(256))
            self.put(u.reg_read(DI)+16,value)
        elif where==TCLK+0x2e070:
            value=1
        elif where==STUB+8:
            value=u.reg_read(DI)+0x100
        elif where==SCOPE+0x7b030:
            # The first item of every request is the zero-based slot.
            self.put(u.reg_read(DI),u.reg_read(SI))
        elif where==SCOPE+0x7c5a0:
            value=self.reply.pop(0)
        elif where==STUB+16:
            index=self.get(u.reg_read(DX))
            assert u.reg_read(DI)==self.session+0x1000*index+0x400 and not self.reply
            command=u.reg_read(SI)
            self.commands.append((index,command))
            if command==READ:
                self.reply=list(self.payloads[index][self.count[index]])
                self.count[index]+=1
        elif where==SCOPE+0x11ca5b:
            time=struct.unpack('<d', struct.pack('<Q',u.reg_read(XMM0)&((1<<64)-1)))[0]
            self.times.append(time)
            return
        else:
            return
        sp=u.reg_read(SP)
        u.reg_write(AX,value)
        u.reg_write(SP,sp+8)
        u.reg_write(IP,self.get(sp))

    def run(self,n,leader,payload=(1106,98,101),rounds=0,period=1e-7,packets=None):
        assert 0<=leader<n<=9
        self.commands=[]
        assert 0<=rounds<=16 and period>0
        self.n=n
        self.rounds=rounds
        self.payloads=packets or [[payload]*(rounds+1) for _ in range(n)]
        self.vector=RAM+0x6000
        self.count=[0]*n
        self.put(RAM+0xc0,RAM+0x7000)
        self.u.mem_write(RAM+0x78,struct.pack("<d",period))
        self.times=[]
        self.reply=[]
        status=RAM+0x500
        sp=RAM+0xf0008
        self.put(sp,END)
        self.put(RAM+0x38,n)
        self.put(RAM+0x50,self.get(self.array+leader*8))
        for reg,value in zip((SP,DI,SI,DX,CX,R8,R9),(sp,RAM,0,n,rounds,RAM+0x9000,status)):
            self.u.reg_write(reg,value)
        self.u.emu_start(TCLK+0x203c0,END,timeout=1000000,count=120000)
        assert self.u.reg_read(IP)==END and self.get(status)==0
        expected=[(j,ARM) for j in range(n)]+[(leader,EMIT)]
        expected.extend((j,READ) for j in range(n))
        for _ in range(rounds):
            expected.extend([(leader,EMIT),(leader,READ)])
            expected.extend((j,READ) for j in range(n) if j!=leader)
        expected.extend((j,RELEASE) for j in range(n))
        assert not self.reply and self.commands==expected, self.commands
        assert self.count==[1+rounds]*n
        if not packets:
            q,w,_=payload
            assert self.times==[1e-7+q/w/2.5e9]*(n*(1+rounds)),self.times
        self.averages=struct.unpack('<%dd'%n,self.u.mem_read(RAM+0x7000,8*n)) if rounds else ()
        return self.commands


def averaging(vm):
    # Hold each input at a known positive TDC value. The qualification
    # reading has arbitrary phase and must not influence the mean. Supply
    # the modulus explicitly; it does not come from a measured ADC rate.
    cases=0
    for n in (2,3,9):
        for sender in range(n):
            samples=4
            for period in (400e-12,100e-9):
                for shift in (-25,0,25):
                    q=[[((i+1)*13,100,87)]+[(100+(shift if i==sender else 0),100,75)]*samples
                        for i in range(n)]
                    vm.run(n,sender,packets=q,rounds=samples,period=period)
                    for i,mean in enumerate(vm.averages):
                        expected=shift*4e-12 if i!=sender else 0.
                        difference=(mean-expected+period/2)%period-period/2
                        assert abs(difference)<1e-17,(i,mean,expected)
                    cases+=1
    for first,second in ((1,-1),(-1,1)):
        q=[[(100+dx,100,91) for dx in (48,first,second)], [(100,100,90)]*3]
        vm.run(2,0,rounds=2,packets=q,period=400e-12)
        # A near-zero pair straddles 0 and 400 ps. The first observation
        # determines which side of the wrap is used for averaging.
        assert abs(vm.averages[1]-(0 if first>0 else 400e-12))<1e-17
        cases+=1
    return cases


def routes(directory):
    from trace_mru import fixture
    from trace_route_fields import Fabric, flatten
    from trace_route_requests import Oracle, Reservation

    x,names,edges,rows,through,_=fixture(directory)
    assert [names[k] for k in ("RTSI0","RTSI7","TDCInput","TDCArm","Clock10Pulse")]==[2,9,43,52,53]
    guest,plan,fabric=Reservation(x),Oracle(edges,rows,through),Fabric(rows)
    choices=[list(options.values()) for _,_,options in rows]
    result={}
    for tx in (False,True):
        guest.clear()
        fabric.fresh()
        used={}
        for s,d in [(9,43),(54,44),(37,40),(54,46)]:
            assert plan.verify(guest,s,d,0,1,used)
        requests=[(53,52),(53,2)] if tx else [(2,52)]
        actions=[]
        for s,d in requests:
            path=plan.verify(guest,s,d,0,1,used)["selectors"]
            actions.append((flatten(choices[r][i] for r,i in path),
                            flatten(rows[r][1] for r,i in reversed(path))))
        assert len(used)==(7 if tx else 6)
        on=flatten(fabric.commit(a) for a,_ in actions)
        off=flatten(fabric.commit(b) for _,b in reversed(actions))
        # NI removes the enable bit. After that the driver must restore
        # the idle selector explicitly before returning the line.
        if tx:
            assert on==[("0x20a08","0x2"),("0x20a10","0x102")]
            assert off==[("0x20a10","0x2"),("0x20a08","0x0")]
            off.extend(fabric.commit([(0x8000006,0)]))
            assert off[-1]==("0x20a10","0x0")
        else:
            assert on==[("0x20a08","0x8")] and off==[("0x20a08","0x0")]
        assert fabric.state()==fabric.initial and not fabric.dirty()
        result["source" if tx else "listener"]=dict(reservations=len(used),active=on,idle=off)
    return result


def main(kit, libraries):
    vm=Program(kit,libraries)
    groups=[vm.run(n,leader) for n in range(1,10) for leader in range(n)]
    assert len(groups)==45 and sum(map(len,groups))==900
    pair=vm.run(2,1)
    for numerator in (0,1,48,98,1106,65535,0x7fffffff,0x80000000,0xffffffff):
        vm.run(1,0,(numerator,98,101))
    print(json.dumps(dict(virtual=True,scope="26.8",groups=len(groups),calls=sum(map(len,groups)),
                          pair=[(i,hex(c)) for i,c in pair],reader="tChuckDriverClient",
                          ticksPerSecond=2500000000,offsetNS=100,numeratorBits=32,
                          numeratorUnsigned=True,syntheticReadCases=9,averagingCases=averaging(vm),
                          selectors=routes(kit),
                          apertureMeasured=False),indent=2))


if __name__=="__main__":
    if not __debug__ or len(sys.argv)!=3:
        sys.exit("usage: python tools/trace_tclk_group.py SCOPE_DIR TCLK_DIR")
    main(Path(sys.argv[1]),Path(sys.argv[2]))
