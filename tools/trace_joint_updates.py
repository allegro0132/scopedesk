"""Compare warm Tomic changes with NI-SCOPE's Linux kernel and expert in RAM.

The first and subsequent calls share one simulated 5160. Never edit a
vector still referenced by the previous configuration. Settings in
different commits have separate storage, even with the mocked k6500 copy.
Only the default expert selector and two active input paths are covered.
"""
from pathlib import Path
import struct
import subprocess
import sys

from trace_joint_setup import Expert, image, cases, decode, mapping, run_kernel
from trace_frontend_commit import serial, adc_vector
from trace_edge_path import Analog


class Session:
    def __init__(self,directory):
        self.sim=Analog(directory)
        self.first=True

    def apply(self,controls):
        q=self.sim.q
        paths,adc,trigger,term,selection=controls
        assert selection==10 and q.g(q.cli+0x6c,4)==0
        assert len(paths)==2 and len(trigger)==36 and len(term)==4
        if self.first:
            assert q.g(q.cli+4,4)==2
            q.p(q.cli+4,selection,4)
            q.u.mem_write(q.b+0x3a8,struct.pack('<21I',*self.sim.trigger))
        else:
            assert q.g(q.cli+4,4)==selection
            old=q.cfg
            assert q.g(q.setupcfg+0x4d0)==old
            q.cfg=q.alloc(3*0x74)
            q.copyfill(q.cfg,old,3*0x74)
            for i in range(3):
                q.p(q.b+0x4d0+8*i,q.cfg+(3*0x74 if i else 0))
        for ch,path in enumerate(paths):
            assert len(path)==36
            q.u.mem_write(q.cfg+ch*0x74,path)
        adc_vector(q,adc)
        q.u.mem_write(q.b+0x3a8,trigger)
        q.u.mem_write(q.b+0x3ec,term)
        if self.first:
            q.defaults()
            self.first=False
        else:
            q.call(7651,q.m,q.b,q.status)
        assert q.g(q.setupcfg+0x4d0)==q.cfg
        return serial(q.section())


def neutral():
    # Distinguish a changed range key from a changed compensation code.
    # Identical midpoints and zero residuals isolate the filter-only case.
    data=image()
    entries,_,_=mapping()
    for key,addr in entries.items():
        if key.field==11:
            struct.pack_into('<I',data,addr,32768)
        if key.field==13:
            struct.pack_into('<f',data,addr,0.)
    for i in range(6):
        struct.pack_into('<I',data,692+4*i,0x7100+i//3)
    return data


def sequence(equal):
    jobs=list(cases())
    if not equal:
        for i,item in enumerate(jobs):
            yield item
            if i%9==0:
                yield item
        # Alter the source, front end, coupling and direction together.
        for i in range(102):
            yield jobs[(i*137+91)%len(jobs)]
        return
    rows=[j[0][0] for j in jobs[::4]]
    def row(z=1000000,mv=1000,ac=0,f=0):
        return next(x for x in rows if (x[0],round(1000*x[1]),x[4],x[3])==(z,mv,ac,f))
    def simple(a,b,src=0,r=1,level=0.,off=0.):
        pair=[a,b]
        request=[(x[0],x[4],x[3],round(1000*x[1]),off if not i else 0.) for i,x in enumerate(pair)]
        return pair,request,src,r,level
    yield simple(row(),row())
    for f in (20,175,175,0,20):
        yield simple(row(f=f),row())
    for opts in [(0,1,0.1),(0,1,0.),(0,0),(1,0),(1,1),(0,0),(0,1),
                 (0,1,0.,0.125),(0,1,0.,-0.125)]:
        yield simple(row(f=20),row(),*opts)
    for active in (0,1):
        for a in rows:
            yield simple(a,row(),active)
            yield simple(row(),a,active)
        for i in range(len(rows)):
            yield simple(rows[(i*31+1)%102],rows[(i*59+17)%102],active,i%2)


def cold_checks(directory):
    rows=[j[0][0] for j in list(cases())[::4]]
    exe=Path(__file__).resolve().parents[1]/'build/tests/tomic_setup'
    count=total=0
    for bias in (32768,32769):
        for cap in (0,1):
            data=neutral()
            entries,_,_=mapping()
            for k,v in entries.items():
                if k.field==11:
                    struct.pack_into('<I',data,v,bias)
            for j in range(6):
                struct.pack_into('<I',data,692+4*j,cap)
            expert=Expert(directory,data)
            for n,(z,mv) in enumerate(((50,1000),(1000000,1000),(1000000,20000),(1000000,50000))):
                row=next(x for x in rows if (x[0],round(x[1]*1000),x[3],x[4])==(z,mv,0,0))
                paths=[(z,0,0,mv,0.)]*2
                source,rising=n//2,n%2
                request=' '.join(map(str,(*paths[0],*paths[1],source,rising,0.)))+'\n'
                actual=run_kernel(directory,expert.controls([row,row],paths,source,rising,0.),False)
                packet=subprocess.run([exe,'--compare'],input=bytes(data)+request.encode(),
                                      stdout=subprocess.PIPE,check=True,timeout=10)
                assert decode(packet.stdout)==actual
                count+=1
                total+=len(actual)
    print('Constructor DAC defaults:',count,'combinations,',total,'kernel actions')


def check(directory,equal):
    jobs=list(sequence(equal))
    data=neutral() if equal else image()
    exe=Path(__file__).resolve().parents[1]/'build/tests/tomic_setup'
    request=''.join(' '.join(map(str,(*a,*b,i,r,v)))+'\n' for _,(a,b),i,r,v in jobs)
    out=subprocess.run([exe,'--updates'],input=bytes(data)+request.encode(),
                       stdout=subprocess.PIPE,check=True,timeout=30)
    raw=out.stdout.splitlines()
    assert len(raw)==len(jobs)-1
    expert=Expert(directory,data)
    sim=Session(directory)
    cold=sim.apply(expert.controls(*jobs[0]))
    initial=subprocess.run([exe,'--compare'],input=bytes(data)+(request.splitlines()[0]+'\n').encode(),
                           stdout=subprocess.PIPE,check=True,timeout=10)
    assert cold==decode(initial.stdout)
    actions=deferred=quiet=0
    for i,line in enumerate(raw,1):
        emitted,held,steps=line.split(maxsplit=2)
        actual=sim.apply(expert.controls(*jobs[i]))
        expected=decode(steps,warm=True)
        if expected!=actual:
            for j in range(max(len(expected),len(actual))):
                assert expected[j:j+1]==actual[j:j+1],(equal,i,j,jobs[i-1][1:],jobs[i][1:],
                                                       expected[j:j+1],actual[j:j+1],actual)
        mask=sum(1<<ch for ch in (0,1) if any(k==0xf422410+(ch<<18) for k,_ in actual))
        assert mask==int(emitted)
        filt=sum(1<<ch for ch in (0,1) if jobs[i-1][1][ch][2]!=jobs[i][1][ch][2])
        assert filt&~mask==int(held)
        actions+=len(actual)
        quiet+=not actual
        deferred+=bool(int(held))
    assert quiet>0
    if equal:
        assert deferred>0
    print('Stable DACs' if equal else 'Variable DACs',len(raw),'changes,',actions,'actions,',
          quiet,'no write,',deferred,'filter edits without a relay flush')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_joint_updates.py NI_LINUX_DIRECTORY')
    cold_checks(Path(sys.argv[1]))
    for fixed in (True,False):
        check(Path(sys.argv[1]),fixed)
