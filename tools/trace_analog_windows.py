"""Offline comparison of two TDC-bearing, delayed analog references.

Synthetic input and a saved v90 event packet. Run NI k7650, k8844, k15231, k1212,
k734 and the original virtual readout path. No device accesses.
"""
import sys
from trace_windows import Board, allocation, timing, k
from trace_capture import decode_record, fetch
from dataclasses import dataclass

SPAN = 1 << 28
SIZE = 16640


@dataclass(frozen=True)
class Mode:
    divisor: int
    pre: int
    post: int


SLOW = Mode(1250, 1024, 1024)
FULL = Mode(1, 1280000, 1359936)


def fixture(dt0, dt1, phase, mode=SLOW):
    result = []
    for i, ticks in enumerate((dt0,dt1)):
        start = 100000 + i * (dt0 + 200000)
        ref = start + ticks
        fine = ((ref + 3) << 12) | ((phase ^ (15*i)) << 8) | 0xa5
        stop = (ticks + 170001) // mode.divisor + 1
        for tag,value in ((2,start),(3,ref),(7,ref),(5,fine),(4,stop)):
            result.append((tag << 61) | value)
    result[4],result[5] = result[5],result[4]
    return result


def reference_group(dt, raw, lo, hi, mode=SLOW):
    width=hi-lo
    clipped=min(max(raw&255,lo),hi)-lo
    return (((dt*16+((raw>>8)&15))*width-clipped)//(2*mode.divisor*width))-mode.pre


def replay(words, lo=80, hi=180, stress=False, mode=SLOW, extra=None, timing_check=None):
    assert mode in (SLOW,FULL) and len(words)==10
    assert 0<=lo<hi<=255
    q = Board()
    q.initialize()
    q.slot_bytes = SPAN
    for off,value in ((0,mode.divisor),(4,1),(8,hi),(12,lo),(0x20,mode.post),(0x24,mode.pre),(0x70,8),(0x9c,4)):
        q.p(q.tcfg+off,value,4)
    q.p(q.tcfg+0x18,2)
    q.p(q.tcfg+0x110,4112)
    q.p(q.b+0x3c0,0,4)
    q.p(q.b+0xc0+3*20+8,1,4)
    # Same initial edge selector as Capture::setup(true). Detect::mux
    # subsequently overrides it with trace_edge_path's three routes.
    q.p(q.b+0xc0+3*20+12,1,4)
    q.defaults()
    q.call(7650,q.m,q.status)
    ops=q.section()
    for addr,value in ((0x20a58,0x10000),(0x20290,160000),(0x20298,170001),
                       (0x20420,0x30000000|mode.divisor),(0x20420,0x08000000|mode.divisor),
                       (0x21010,2*SPAN),(0x21014,SPAN)):
        assert ("W",addr,value) in ops, (hex(addr),[x for x in ops if x[1]==addr])
    q.hook(8844,lambda:0)
    t=q.g(q.t+0x260)
    dest=q.alloc(96)
    q.p(t+0x80,dest)
    q.p(t+0x88,dest+96)
    q.p(t+0xf0,1,1)
    q.p(t+0x108,0,4)
    segments=[]
    for j in range(2):
        d=decode_record(words,tdc=True,index=j,stride=4)
        assert d['ready']
        for i,value in enumerate(d['slots']):
            q.p(dest+j*48+i*8,value)
        _,ref,fine,start,sync,end=d["slots"]
        assert ref==sync and start<ref and end%8==0
        segments.append((start,ref,fine,end))
    for i,n in enumerate(d['counters']):
        q.p(t+0xa0+i*8,n)
    q.handlers.pop(q.syms[k(8849)])
    q.hook(1210,lambda:q.p(q.arg(1),10,4))
    assert allocation(q,2048)[1]==('supplied',SIZE)
    # k7651 passes fields 35 and 36 to k1231 via the timing descriptor.
    # Check the original committed state, with no post-setup patch.
    assert (q.g(q.t+0x28,4),q.g(q.t+0x2c,4))==(hi,lo)
    if timing_check is not None:
        timing_check(q, dest, segments)
    checks=[]
    for j,(start,ref,tdc,groups) in enumerate(segments):
        if stress:
            for phase in range(16):
                for code in (0,lo,lo+1,hi-1,hi,255):
                    raw=(tdc&~4095)|(phase<<8)|code
                    q.p(dest+j*48+16,raw)
                    wanted=reference_group(ref-start,raw,lo,hi,mode)
                    if wanted<0: # An incomplete pretrigger is rejected locally.
                        continue
                    ready,end,_,first,_,fine=timing(q,j,3)
                    assert (ready,first,end,fine)==(1,wanted,wanted+mode.pre+mode.post,code), (
                        'TDC boundary',ref-start,lo,hi,phase,code,ready,first,end,fine,wanted)
            q.p(dest+j*48+16,tdc)
        ready,end,_,first,_,fine=timing(q,j,3)
        wanted=reference_group(ref-start,tdc,lo,hi,mode)
        assert ready==1 and first==wanted and end==first+mode.pre+mode.post and fine==tdc&255, (ready,first,wanted,end)
        assert 0<=first<end<=groups and (groups-first)*8<=SPAN
        assert timing(q,j,2)[3]==first+mode.pre
        if mode == SLOW:
            assert groups*8<=SPAN
        elif extra:
            extra(q,j,first,end,groups)
        first+=mode.pre-1024
        seek=((first//16)*128)%SPAN
        assert first//16*128+SIZE<=groups*8
        readout=fetch(SIZE,points=2048,records=2,index=j,slot_bytes=SPAN,window=(q,first,first+2048))
        ops=readout['ops']
        assert len(ops)==29 and ('W',0x21018,j*SPAN+seek) in ops
        checks.append((first,seek))
    return checks


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python tools/trace_analog_windows.py NI_LINUX_DIRECTORY")
    from pathlib import Path
    import json
    # This is a saved event packet. Virtual RAM and all bus reads are synthetic.
    d=json.loads((Path(__file__).resolve().parents[1]/'docs'/'v90-session.json').read_bytes())
    actual=d['analog']['capture-a']
    words=[int(k,16) for k in actual['events']]
    assert replay(words,73,171,True)==[(34827,278528),(64328,514560)]
    # Hold sync/phase/code fixed, exercise the same lead in the full-rate layout.
    full=fixture(300000,600000,8,FULL)
    early=[x-(22<<12) if x>>61==5 else x for x in full]
    assert replay(early,73,171,True,FULL)==replay(full,73,171,False,FULL)
    print('NI TDC: v90 physical events and full-rate synthetic lead matched')
    total=0
    for lo,hi in ((80,180),(74,173),(0,255),(117,118)):
        total+=len(replay(fixture(5000000,5100312,0),lo,hi,True))
    for dt0,dt1 in ((160001,160157),(5000001,5100312),(7843751,15625000),(17000312,23437500),
                    (20480157,41250000),(24531249,30000222),(28000003,31487048),(36500002,37000001)):
        for phase in (0,7,8,15):
            total+=len(replay(fixture(dt0,dt1,phase)))
    print("NI TDC: synthetic delayed references,", total, "windows, all seeks and 768 fine timing boundaries matched")

