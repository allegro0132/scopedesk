"""Compare Tomic mode-4 ADC updates with NI 26.8 k11774 offline.

The NI kernel sees four synthetic, independently initialized previous
descriptors. Compare every poll, command and write with the C++ transport.
The timer and chip responses are simulated. No PCI accesses or hardware.
"""
from pathlib import Path
import struct
import subprocess
import sys

from trace_frontend import Inputs

QUERY=0xffffffff


def values(flags):
    raw=bytearray()
    for lane in range(4):
        f=flags>>(3*lane)
        raw.extend(struct.pack('<4I',600 if f&1 else 512+lane,601 if f&2 else 520+lane,
                               602 if f&4 else 530+lane,7))
    return bytes(raw)


def steps(words,responses):
    ready=('R',0x20e58,1)
    for word in words:
        if word==QUERY:
            yield from (ready,('W',0x20e5c,17),('W',0x20e54,0x02020f10),ready,
                        ready,('W',0x20e54,0x02031710),ready,('R',0x20e5c,next(responses)))
        else:
            yield from (ready,('W',0x20e5c,word),('W',0x20e54,0x02021710),ready)


def test():
    sim=Inputs()
    adc=sim.m+0x710
    assert sim.g(adc+8,4)==4 and sim.g(adc+0xec,4)==1
    previous=sim.g(adc+0x28)
    assert sim.g(adc+0x30)-previous==64
    desc,data=sim.alloc(24),sim.alloc(64)
    for i in range(3):
        sim.p(desc+8*i,data+(64 if i else 0))
    timers=[]
    sim.hook(12094,lambda: timers.append(tuple(sim.arg(i) for i in (1,2,3))) or 0)

    def issue(force,flags,sequence):
        timers.clear()
        sim.ops.clear()
        sim.p(adc+0xec,force,4)
        sim.u.mem_write(previous,values(0))
        sim.u.mem_write(data,values(flags))
        response=iter(sequence)
        sim.bus[0x20e5c]=lambda: next(response)
        sim.call(11774,adc,desc,sim.status)
        assert all(t==(10000,3,1) for t in timers)
        assert bytes(sim.u.mem_read(data,64))==values(flags)
        return sim.ops

    busy=[]
    for i in range(32):
        ops=issue(1,0,[1<<i]+[0]*8)
        polls=sum(x[:2]==('R',0x20e5c) for x in ops)
        assert polls in (8,9)
        if polls==9:
            busy.append(i)
    assert busy==[0]
    jobs=[(0,n,(n//11)%4) for n in range(4096)]
    jobs+=[(1,n,b) for n in (0,1,7,63,585,1170,2340,4095) for b in (0,1,3,9,127)]
    text=''.join(f'{f} {n} {b}\n' for f,n,b in jobs)
    path=Path(__file__).resolve().parents[1]/'build/tests/tomic_adjust'
    output=subprocess.run([path,'--compare'],input=text.encode(),stdout=subprocess.PIPE,check=True,timeout=25)
    rows=output.stdout.splitlines()
    assert len(rows)==len(jobs)
    count=0
    for job,line in zip(jobs,rows):
        force,flags,b=job
        length,*fields=line.split()
        assert int(length)==len(fields)
        active=4 if force else sum(bool((flags>>(3*i))&7) for i in range(4))
        sequence=([0x4281]*b+[0x4280,0x4280])*active
        wanted=list(steps((int(word,16) for word in fields),iter(sequence)))
        actual=issue(force,flags,sequence)
        assert len(timers)==active
        if actual!=wanted:
            first=next(i for i in range(max(len(wanted),len(actual))) if actual[i:i+1]!=wanted[i:i+1])
            raise AssertionError((job,first,actual[first:first+1],wanted[first:first+1]))
        count+=len(actual)
    print('Tomic ADC commit:',len(rows),'cases,',count,'kernel bus operations and 32 status inputs matched')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 tools/trace_adc_updates.py NI_LINUX_DIRECTORY')
    test()

