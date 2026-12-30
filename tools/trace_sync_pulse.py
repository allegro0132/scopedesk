"""NI-SCOPE 26.8 Topaz clock-pulse measurement on isolated synthetic buses.

The TClk method order, PLL state, completed events and calibration bounds are
test inputs. k803, k801, k800 and the NI record decoder run on virtual memory
only. A slot-selection test cannot prove a physical route or its latency.
"""
import json
import struct
from pathlib import Path
import sys

from trace_capture import decode_record
from trace_dma import STACK, STUB, k
from trace_phase_clock import unchanged_path


def writes(ops, registers=None):
    return [(addr,value) for op,addr,value in ops if op=='W' and
            (registers is None or addr in registers)]


def model(lo, hi):
    b, clock, cfg, shadow = unchanged_path(0)
    t = b.alloc(0x80)
    b.call(805,t,b.dsf,b.m+0xfc8,b.cross,b.timing,b.status)
    for slot,number in ((0x10,10850),(0x30,10867),(0x38,10868),(0x40,10866),
                        (0x48,803),(0x50,800),(0x58,801),(0x60,10851),(0x70,802),
                        (0x88,10854),(0xc0,10856)):
        assert b.g(b.g(t)+slot)==b.syms[k(number)]
    assert b.g(t+0xc,4)==1
    b.bus.update({0x20914:0,0x20910:0x80000000})
    for addr,name in b.ext.items():
        if 'tThreadUtility5yield' in name:
            b.handlers[addr]=lambda:0
    for off,val in ((4,1),(8,hi),(12,lo),(0x9c,4)):
        b.p(b.tcfg+off,val,4)
    b.defaults()
    b.ops.clear()
    b.bus.update({0x20104:0,0x20134:0,0x31004:0,0x20168:0,0x2016c:0,0x20170:0,
                  0x20e24:156250,0x20918:0,0x2091c:0,0x201a0:1,0x201f8:0,
                  0x2109c:16*1024,0x210a0:0,0x210a4:1,0x210a8:0})
    b.p(cfg+0x84,21223,4)
    b.p(shadow,21223,2)
    b.p(clock+24+0x84,21223,4)
    # The separate normal timestamp decoder supplies the parsed slot below.
    b.hook(8844,lambda:0)
    original=b.onwrite

    def update(off,value):
        original(off,value)
        if off==0x20184 and value in (4,8):
            b.bus[0x201a0]={4:1,8:5}[value]
    b.onwrite=update
    return b,t


def pulse_arm_route(directory):
    # NI-MRU controller and NI-SCOPE DSF have separate state. Validate that
    # the dedicated selector can be reserved alongside all four routes.
    from trace_mru import fixture
    from trace_route_fields import Fabric
    from trace_route_requests import Oracle, Reservation

    x,names,edges,rows,through,_=fixture(directory)
    assert names["TDCArm"]==52 and names["Clock10Pulse"]==53
    owner,plan=Reservation(x),Oracle(edges,rows,through)
    used={}
    owner.clear()
    for src,dst,path in ((53,52,[[26,3]]),(9,43,[[0,2]]),(54,44,[[1,0]]),
                         (37,40,[[20,4],[25,0]]),(54,46,[[4,0]])):
        reservation=plan.verify(owner,src,dst,0,1,used)
        assert reservation["selectors"]==path
    assert len(used)==6
    cross=Fabric(rows)
    cross.fresh()
    dst,restore,options=rows[26]
    fields=options[53,0]
    assert dst==52 and fields==[(37,2)] and restore==[(37,0)]
    assert cross.commit(fields)==[("0x20a08","0x2")]
    assert cross.commit(restore)==[("0x20a08","0x0")]
    return fields,restore


def select_arm(b,fields):
    # Route the same crosspoint instance that k803 and k800 will use.
    i,value=fields[0]
    h=b.cross+0x5b0
    assert i==37 and b.g(h+8,4)==0x20a08 and b.g(h+12,4)==i
    methods={addr:name for name,addr in b.syms.items()}
    b.call(methods[b.g(b.g(h)+0x30)],h,0,value,b.status)
    b.call(methods[b.g(b.g(h)+0x18)],h,b.status,0)
    assert b.section()==[('W',0x20a08,value)]


def controls():
    b,t=model(73,171)
    reset=[(0x20910,1),(0x20910,0x100)]
    for number,args,expected in (
        (10850,[40],reset[:1]+[(0x20900,8),(0x20904,8),(0x20908,0x607)]+reset[1:]),
        (10867,[],[(0x20910,2)]),
        (10856,[],reset),
        (10854,[],[(0x20914,0x80)]),
        (10868,[],[(0x20910,0x200)]),
        (10866,[],reset[:1]+[(0x20900,0),(0x20904,0),(0x20908,0)]+reset[1:]+[(0x20910,0x200)])):
        b.call(number,t,*args,b.status)
        ops=b.section()
        assert writes(ops)==expected and all(op=='W' or (op,a,x)==('R',0x20914,0)
                                              for op,a,x in ops)


def divider(b,t,enable):
    """Replay the exact fixed programming/disable sequences, including both
    polls on the shared field. Busy-bit clear is a synthetic response."""
    if enable:
        b.call(10850,t,125,b.status)
        b.call(10867,t,b.status)
    else:
        b.call(10866,t,b.status)
    expected=[]
    profile=(30,25,0x704) if enable else (0,0,0)
    for addr,val in ((0x20910,1),(0x20900,profile[0]),(0x20904,profile[1]),
                     (0x20908,profile[2]),(0x20910,0x100),(0x20910,2 if enable else 0x200)):
        expected.extend([('W',addr,val),('R',0x20914,0)])
        if addr==0x20904:
            expected.append(('R',0x20914,0))
    assert b.section()==expected


def dispatch(b,t):
    """Exercise NI's request dispatcher with a mock module-index input,
    output serializer and controller lookup. Use the original command
    handlers and the selected Topaz controller on a synthetic device.
    """
    ctl,reader,writer=b.alloc(0x240),b.alloc(),b.alloc()
    v,w,o=b.alloc(),b.alloc(),b.alloc()
    b.p(ctl,v);b.p(reader,w);b.p(writer+8,o)
    events=[]
    output=[]
    def select():
        assert b.arg(0)==ctl and b.arg(1)==0 and b.arg(2)==b.status
        events.append('tomic')
        return t
    def index():
        assert b.arg(0)==reader and b.arg(1)==b.status+8
        events.append('reader')
        return 0
    def emit(width):
        def append():
            assert b.arg(0)==writer+8 and b.arg(2)==b.status+8
            output.append((width,b.arg(1)&((1<<width)-1)))
            return 0
        return append
    for at,ptr,fn in ((v+0x78,STUB+0xbe80,select),(w+0x48,STUB+0xbe90,index),
                      (o+0x48,STUB+0xbea0,emit(32)),(o+0x58,STUB+0xbeb0,emit(64))):
        assert ptr not in b.ext and ptr not in b.handlers
        b.p(at,ptr)
        b.handlers[ptr]=fn
    def submit(cmd):
        events.clear()
        output.clear()
        b.call(1545,ctl,cmd,reader,writer if cmd==0x3f2 else 0,b.status)
        assert events==['reader','tomic'],events
        assert [w for w,_ in output]==([32]*4+[64] if cmd==0x3f2 else [])
        return [v for _,v in output]
    return submit


def measure(routes,lo,hi,phase,code,coarse,sync):
    b,t=model(lo,hi)
    route=(0x20a58,0x20e00,0x20910,0x20914)
    select_arm(b,routes[0])
    divider(b,t,True)
    submit=dispatch(b,t)
    submit(0x41a)
    arm=b.section()
    assert writes(arm,route)==[(0x20a58,0x7000),(0x20e00,0x12df),
                               (0x20a58,0x207048),(0x20914,2)]
    assert writes(arm,(0x20290,0x20294,0x20298,0x2029c,0x202a0,0x202a4))==[
        (0x20290,1),(0x20294,0),(0x20298,66),(0x2029c,0),(0x202a0,1),(0x202a4,0)]
    assert (0x20184,0x20004) in writes(arm)
    assert [(off,val) for op,off,val in arm if op=='R' and off==0x201a0][-2:]==[
        (0x201a0,5),(0x201a0,5)]
    b.handlers.pop(b.syms[k(8849)])
    submit(0x42e)
    pulse=b.section()
    assert pulse==[('W',0x20914,128),('R',0x20914,0)]

    start=100000
    ref=start+256
    raw=((ref+coarse)<<12)|(phase<<8)|code
    # STOP is a duration. Exercise the observed SYNC-relative model,
    # including the v366 geometry: +195, -19 and 68. This synthetic
    # injection checks decoding, not how a real device chooses STOP.
    stop=ref+sync-start+68
    payload=[(2<<61)|start,(3<<61)|ref,(7<<61)|(ref+sync),(5<<61)|raw,(4<<61)|stop]
    record=decode_record(payload,tdc=True,capacity=1)
    assert record['ready'] and record['slots']==[0,ref+sync,raw,start,ref,stop*32]
    ts=b.g(b.t+0x260)
    dest=b.alloc(96)
    for off,val,n in ((0x80,dest,8),(0x88,dest+48,8),(0xf0,1,1),(0x108,0,4)):
        b.p(ts+off,val,n)
    for i,x in enumerate(record['slots']):
        b.p(dest+8*i,x)
    for i,x in enumerate(record['counters']):
        b.p(ts+0xa0+8*i,x)
    b.bus[0x201a0]=10
    # k801 starts a separate request in this harness. Give it a fresh
    # synthetic stack so it cannot consume scratch from k1545. Controller
    # state, emulated events, status and PCI shadow are left intact.
    b.u.mem_write(STACK-0x4000,bytes(0x4100))
    result=submit(0x3f2)
    get=b.section()
    numerator=result[0]=struct.unpack('<i',struct.pack('<I',result[0]))[0]
    expected=(16*sync-phase)*(hi-lo)+min(hi,max(lo,code))-lo
    assert result==[expected,hi-lo,code,0,0],(result,expected,lo,hi,phase,code,coarse,sync)
    submit(0x424)
    release=b.section()
    assert not writes(get,route)
    assert writes(release,route)==[(0x20914,0x200),(0x20e00,0x10df),(0x20a58,0x4000)]
    assert writes(release)[-1]==(0x20184,0x10004)
    assert not any(0x20a00<=a<0x20a50 for a,_ in writes(arm+pulse+get+release))
    divider(b,t,False)
    select_arm(b,routes[1])
    return numerator


def main():
    controls()
    routes=pulse_arm_route(Path(sys.argv[1]))
    out=[]
    for lo,hi in ((73,171),(75,178)):
        values=[]
        for phase in range(16):
            for i,code in enumerate((lo-1,lo,lo+1,hi-1,hi,hi+1)):
                coarse=(-19,-1,0,1,2,31)[i]
                sync=(-2,-1,0,1,2,31)[(i+phase)%6]
                values.append(measure(routes,lo,hi,phase,code,coarse,sync))
        for sync in (195,256):
            for phase in (0,7,15):
                for code in (lo,lo+23,hi):
                    values.append(measure(routes,lo,hi,phase,code,-19,sync))
        assert measure(routes,lo,hi,3,lo+23,-19,1)==measure(routes,lo,hi,3,lo+23,100,1)
        out.append(dict(lower=lo,upper=hi,cases=len(values)+2,
                        minNumerator=min(values),maxNumerator=max(values)))
    print(json.dumps(dict(virtual=True,scope='26.8',tdcArm='Clock10Pulse',divider=125,
                          dispatcher=[0x41a,0x42e,0x3f2,0x424],pulseWrites=1,tdc=out)))


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_sync_pulse.py NI_DIRECTORY')
    main()
