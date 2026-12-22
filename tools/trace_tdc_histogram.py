"""NI 26.8 two-input Tomic TDC histogram reducer, virtual CPU only.

Pinned subranges of the calibration manager operate on private, synthetic
histograms. No hardware calls, data programming, or calibration run. Stop
before diagnostics and table updates. Test only well-populated histograms.
"""
from pathlib import Path
from elftools.elf.elffile import ELFFile
import io
import math
import struct
import sys

from trace_calibration import Machine, STACK, READ_EXEC, regid, rip, rsp

DIGEST="bf3b4878c754e0d1c18787826bb015a80e7d8e17afc05e39742aeecebaf7ec3d"


class Hist(Machine):
    def __init__(self,directory):
        blob=(directory/'files/usr/lib/x86_64-linux-gnu/libnihsdcu.so.26.8.0').read_bytes()
        super().__init__(blob,DIGEST)
        # tTomic2ChCalibrationManager primary virtual table +0x40.
        rela=ELFFile(io.BytesIO(blob)).get_section_by_name('.rela.dyn')
        assert [r['r_addend'] for r in rela.iter_relocations() if r['r_offset']==0x17a0b0]==[0xffda0]
        for offset in (0x100000,0x101000,0x136000):
            self.u.mem_map(offset,4096,READ_EXEC)
            self.u.mem_write(offset,blob[offset:offset+4096])
        self.put(self.obj,self.obj+0x400)
        for stop in (0x100bbb,0x100d44,0x100e00,0x100e20,0x10134d):
            self.hook(stop,lambda u,pc,*_:u.emu_stop() if pc!=self.start else None)
        self.nodes=self.allocate(257*64)
        self.bins=self.allocate(256*4)

    def reduce(self,start,end,count):
        self.start=start
        self.u.emu_start(start,end,count=count)

    def limits(self,bins):
        assert 2<=len(bins)<=256
        ordered=sorted(bins.items())
        size=len(ordered)
        assert all(0<=k<=255 and 1<=n<100000 for k,n in ordered)
        # Ordered map header and a sorted tree. Only the in-order iterator
        # fields are used by this code. Header is red, root points back.
        self.u.mem_write(self.nodes,bytes(257*64))
        head=self.nodes+256*64
        self.put(head+8,self.nodes)
        self.put(head+16,self.nodes)
        self.put(head+24,self.nodes+64*(size-1))
        for i,(k,n) in enumerate(ordered):
            addr=self.nodes+i*64
            self.put(addr,1,4)
            self.put(addr+8,head if i==0 else addr-64)
            if i<size-1:
                self.put(addr+24,addr+64)
            self.put(addr+32,k,4)
            self.put(addr+36,n,4)
            self.put(self.bins+4*i,n,4)
        self.put(STACK+0x58,head)
        for name,value in [('rbp',self.obj),('rbx',self.status),('rdx',self.bins+4*size),('r13',self.bins)]:
            self.u.reg_write(regid(name),value)
        self.u.reg_write(rsp,STACK)
        cpu=self.u
        self.reduce(0x100b36,0x100bbb,count=16000)
        assert cpu.reg_read(rip)==0x100bbb
        mean=struct.unpack('<d',cpu.reg_read(regid("xmm2")).to_bytes(16,'little')[:8])[0]
        self.u.mem_write(STACK+16,struct.pack('<d',mean))
        deviation=struct.unpack('<d',cpu.mem_read(STACK,8))[0]
        assert mean>=2*deviation
        # Skip only the diagnostic log calls. Capture the comparison
        # threshold here since r10 later holds the upper endpoint.
        self.reduce(0x100cbd,0x100d44,count=100)
        assert cpu.reg_read(rip)==0x100d44
        floor=cpu.reg_read(regid('r10d'))
        self.reduce(0x100d44,0x100e00,count=20000)
        assert cpu.reg_read(rip)==0x100e00,hex(cpu.reg_read(rip))
        lo,hi=(cpu.reg_read(regid(r)) for r in ('ecx','r8d'))
        self.reduce(0x100e07,0x100e20,count=30)
        assert cpu.reg_read(rip) in (0x100e20,0x10134d)
        return mean,deviation,floor,lo,hi,cpu.reg_read(rip)==0x100e20

def check(q,counts):
    mean,std,gate,low,high,ok=q.limits(counts)
    n=len(counts)
    average=sum(counts.values())/n
    deviation=math.sqrt(sum((value-average)**2 for value in counts.values())/n)
    assert abs(mean-average)<1e-10 and abs(deviation-std)<1e-10
    threshold=int(average-2*deviation)
    assert threshold==gate>=0
    # For the lower side the x86 walk retains the last predecessor's
    # code. A single low outlier therefore leaves the lower bound intact.
    bins=sorted(counts)
    accepted=[i for i,k in enumerate(bins) if counts[k]>=gate]
    expected=(bins[max(0,accepted[0]-1)],bins[accepted[-1]])
    assert (low,high)==expected,(gate,low,high,expected)
    assert ok==(low>=60 and high<=200)
    return int(ok)


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python tools/trace_tdc_histogram.py NI_LINUX_DIRECTORY")
    q=Hist(Path(sys.argv[1]))
    seen=eligible=0
    for lo,hi in [(59,200),(60,201),(60,200),(74,172),(77,180),(80,180),(63,199),(0,255)]:
        for sparse in (False,True):
            keys=[v for v in range(lo,hi+1) if not sparse or (v-lo)%5!=3 or v==hi]
            for below in (0,1,2,4):
                for above in (0,1,2,4):
                    observations={k:100+(k%7) for k in keys}
                    for i in range(below):
                        observations[keys[i]]=3
                    for i in range(above):
                        observations[keys[-1-i]]=2
                    eligible+=check(q,observations)
                    seen+=1
    assert 0<eligible<seen
    print("Tomic calibration histogram:",seen,"synthetic distributions,",eligible,"inside manager bounds")

