"""Compare the complete fixed front-end SPI sweep with NI k3579 and timers.

Every address is in the trace_capture virtual board. Inputs come from a
synthetic C++ test, including both unchanged and saturated DAC words.
"""
from itertools import product
import json
from pathlib import Path
import subprocess
import sys

from trace_frontend import Inputs
from trace_frontend_commit import verify


def default_selection():
    rows=json.loads((Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json').read_bytes())['rows']
    fixed=[row for row in rows if row[0]==1000000 and row[1]==1 and row[3:5]==[0,0]]
    assert len(fixed)==1
    trace=[]
    verify(Path(sys.argv[1]),fixed*2,0,True,route=10,trace=trace)
    result=[]
    for op,v in trace[:7]:
        if op==0x2520701:
            result.extend([(0x20e5c,v),(0x20e54,op)])
        else:
            assert op in (0x2024c,'us')
            result.append((0 if op=='us' else op,v))
    assert len(result)==10 and result[0]==(0x2024c,16)
    return result


def check():
    executable=Path(__file__).resolve().parents[1]/'build/tests/tomic_caps'
    lines=subprocess.check_output([executable,'--wire'],text=True).splitlines()
    prefix=default_selection()
    q=Inputs()
    original={pos:q.g(q.cfg+pos,4) for pos in (0,16,20,24,28,32)}
    assert original=={0:0,16:1,20:1000000,24:21,28:0,32:32768}
    cases=list(product(range(4),(0,1,32767,65535),(0,1,32768,65535)))
    assert len(lines)==len(cases)
    total=reads=0
    timers=set()
    for params,line in zip(cases,lines):
        mask,a,b,*payload=map(int,line.split())
        assert (mask,a,b)==params and not len(payload)%2
        actual=list(zip(payload[::2],payload[1::2]))
        wanted=prefix.copy()
        for ch,step in ((0,0),(1,0),(0,1),(0,-1),(0,0),(1,1),(1,-1),(1,0),(0,None),(1,None)):
            initial=32768 if (mask>>ch)&1 else 32733+45*ch
            if step is None:
                row=original
                cap=0
            else:
                row={0:17,16:0,20:1000000,24:18,28:1,32:initial+step*(6000-10*ch)}
                cap=(a,b)[ch]
            q.p(q.cfg+0x74*ch+8,cap,4)
            ops=q.apply(ch,row)
            for op,addr,value in ops:
                if op=='R':
                    assert (addr,value)==(0x20e58,1)
                    reads+=1
                elif op=='W':
                    wanted.append((addr,value))
                else:
                    assert op=='T' and value==2
                    wanted.append((0,addr))
                    timers.add(addr)
            assert sum(op=='R' for op,_,_ in ops)==2*sum(op=='W' and r==0x20e54 for op,r,_ in ops)
        # Return to this test board's startup state after k3579. This
        # restoration is a local invariant, outside the NI commit.
        wanted.extend([(0x20e5c,0x80),(0x20e54,0x02520701),(0,10000),(0x2024c,2)])
        assert wanted==actual,(params,len(wanted),len(actual),[(i,u,v) for i,(u,v) in
                              enumerate(zip(wanted,actual)) if u!=v][:4])
        total+=len(wanted)
    assert timers=={6650,10650,30000,30650,40650}
    print('NI selection 10, k3579 and local restore: 64 complete front-end cycles, 640 settings,',total,
          'writes or waits,',reads,'ready checks',sorted(timers))


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_cap_cycle.py NI_LINUX_DIRECTORY')
    check()
