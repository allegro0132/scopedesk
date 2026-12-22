"""Bandwidth-only commits against the simulated NI-SCOPE kernel.

Use identical bias, comparator and compensation codes to isolate the filter.
Run the real startup and completion paths in virtual RAM with mocked clocks,
P2P, notifications and the same count/status inputs as trace_capture.
"""
from pathlib import Path
import struct
import sys

from trace_joint_updates import Session, neutral, Expert, mapping, cases
from trace_frontend import mirror


def acquire(q):
    q.bus.update({0x201f8:0,0x2109c:2112,0x210a0:0,0x210a4:1,0x210a8:0})
    q.call(7650,q.m,q.status)
    armed=q.section()
    q.hook(8844,lambda:0)
    a,b=q.alloc(),q.alloc()
    q.call(9946,q.ts,a,b,q.status)
    reply=iter([1,1])
    q.bus[0x201a0]=lambda:next(reply,1)
    q.call(9947,q.ts,q.status)
    q.bus[0x201a0]=1
    q.call(1225,q.t,q.status)
    finished=q.section()
    for ops in (armed,finished):
        assert len(ops)>0
        assert not any(k=='W' and off in (0x20e54,0x20e5c,0x20e60) for k,off,_ in ops)


def test(directory):
    data=neutral()
    entries,_,_=mapping()
    for k,pos in entries.items():
        if k.field==12:
            struct.pack_into('<f',data,pos,k.range_mv*.001125)
    expert=Expert(directory,data)
    rows={(r[0],r[3]):r for (r,_),_,_,_,_ in cases() if r[1]==1 and not r[4]}
    assert len(rows)==6
    count=0
    for z in (50,1000000):
        for input in (0,1):
            for source in (0,1):
                sim=Session(directory)
                q=sim.sim.q
                addr=q.g(sim.sim.root+8)+0x218+0x28*input
                cmd=0x0f422410+(input<<18)
                def set_filter(band,level):
                    pair=[rows[1000000,0]]*2
                    pair[input]=rows[z,band]
                    request=[(r[0],0,r[3],1000,0.) for r in pair]
                    return sim.apply(expert.controls(pair,request,source,1,level))
                def transmitted(ops):
                    return [x for key,x in ops if key==cmd]
                initial=transmitted(set_filter(0,0))[-1]
                assert initial==mirror(q.g(addr))
                level=0.
                for band,mask in ((20,1<<30),(175,1<<31),(0,0)):
                    wanted=initial|mask
                    assert not set_filter(band,level)
                    assert mirror(q.g(addr))==wanted
                    acquire(q)
                    assert mirror(q.g(addr))==wanted
                    assert not set_filter(band,level)
                    level=.1-level
                    # A threshold change reissues the three relay slots,
                    # including the non-triggering path, with the new filter.
                    assert transmitted(set_filter(band,level))==[wanted]
                    count+=1
    print('Bandwidth:',count,'shadow-only changes, virtual captures and threshold flushes verified')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_joint_filters.py NI_LINUX_DIRECTORY')
    test(Path(sys.argv[1]))
