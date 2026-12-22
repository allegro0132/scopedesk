"""Replay the saved event words and NI four-position fetch in isolated x86 emulation.

No DriverKit or device access. The stubs provide memory, timer state, channel
handles, completion status and progress. k730 allocates the input extent and
k734, k1177, k1186, k717 issue the actual virtual readout sequence.
"""
from pathlib import Path
import sys
from trace_capture import Board, decode_record, fetch
from verify_session import window_position, timing_divisor, waited
import json
from trace_dma import k, DMA


def stamps(v, name, tdc):
    # Store each tag in the actual NI k8844 slot order before calling k1212.
    c = json.loads(
        (
            Path(__file__).resolve().parents[1] / "docs" / f"v{v}-session.json"
        ).read_bytes()
    )["cards"][name]
    e = c["recordEvents"]
    words = [int(x["raw"], 16) for x in e["events"]]
    has_tdc=not waited(v)
    if not has_tdc:
        assert not tdc
    q = Board()
    q.initialize()
    if not has_tdc:
        q.p(q.b+0x3c0,0,4)
        q.p(q.b+0xc0+3*20+8,0,4)
    q.p(q.tcfg + 0x18, 2)
    q.p(q.tcfg + 0x20, 1024, 4)
    q.p(q.tcfg + 0x24, 1024, 4)
    q.p(q.tcfg + 0x70, 8, 4)
    q.p(q.tcfg + 0x9C, 4, 4)
    q.p(q.tcfg + 4, tdc, 4)
    q.p(q.tcfg + 0x110, 4096 if v == 40 else 4112)
    q.p(q.tcfg, c["record"]["divisor"], 4)
    q.slot_bytes = 262144
    q.defaults()
    q.call(7650, q.m, q.status)
    q.ops.clear()
    q.hook(8844, lambda: 0)
    t = q.g(q.t + 0x260)
    dest = q.alloc(96)
    q.p(t + 0x80, dest)
    q.p(t + 0x88, dest + 96)
    q.p(t + 0xF0, int(has_tdc), 1)
    q.p(t + 0x108, 0, 4)
    for j in range(2):
        d = decode_record(words, tdc=has_tdc, index=j, stride=4)
        assert d["ready"]
        if not has_tdc:
            assert not decode_record(words, tdc=True, index=j, stride=4)["ready"]
            if v==48:
                start,ref,sync,stop=[int(x['value61']) for x in e["events"][4*j:4*j+4]]
                assert d["slots"]==[0,ref,0,start,sync,stop*8]
                e['segments'].append(dict(start=start,reference=ref,sync=sync,stopCount=stop))
        for i, n in enumerate(d["slots"]):
            q.p(dest + 48 * j + 8 * i, n)
    for i, n in enumerate(d["counters"]):
        q.p(t + 0xA0 + 8 * i, n)
    q.handlers.pop(q.syms[k(8849)])
    # Controller is complete for the archived records.
    q.hook(1210, lambda: q.p(q.arg(1), 10, 4))
    return q, e


def timing(q, j, mode):
    off = q.alloc(16)
    out = [q.alloc(8) for _ in range(6)]
    q.call(1212, q.t, j, mode, off, 0, *out, q.status)
    return [q.g(x) for x in out]


def allocation(q, points, lanes=4):
    from trace_dma import STUB

    f = q.alloc(0x180)
    ch = q.alloc()
    v = q.alloc()
    channels = q.alloc()
    q.p(ch, v)
    q.p(channels, ch)
    q.p(f + 0x28, channels)
    q.p(f + 0x38, q.t)
    q.p(f + 0x40, q.s)
    q.p(f + 0xD8, 1, 4)
    ptr = q.alloc(8)
    buf = q.alloc(max(65536, ((points * 2 * lanes + 256 + 65535) // 65536) * 65536))
    allocation = []
    for a, n in q.ext.items():
        if "getPointerEPi" in n or "getPageLockedPointer" in n:
            q.handlers[a] = lambda: buf
        if "getBlockSize" in n:
            q.handlers[a] = lambda: 0
        if n.startswith("_b4cbe67d"):
            q.handlers[a] = lambda: allocation.append(("allocated", q.arg(1)))
    # Only replace host resource management. NI computes the allocation and usable length.
    q.hook(732, lambda: 0)
    q.hook(719, lambda: 0)
    q.hook(733, lambda: allocation.append(("supplied", q.arg(2))))
    q.handlers[q.syms[k(714) + ".part.0"]] = lambda: 0
    q.p(v + 0x20, STUB + 0x9400)
    q.handlers[STUB + 0x9400] = lambda: allocation.append(
        ("format", q.arg(1), q.arg(2))
    )
    q.call(730, f, 0, points, 2, lanes, 1, ptr, q.status)
    return allocation


def verify_tdc_fields(q, segment, index):
    # v43 A2 had a coarse delta of four. Isolate the field that sets
    # the record origin. Vary the upper bits while preserving the phase.
    table = q.g(q.g(q.t + 0x260) + 0x80)
    address = table + index * 48 + 2 * 8
    original = q.g(address)
    assert original == int(segment["tdc"])
    expected = timing(q, index, 3)
    try:
        for offset in (-1, 0, 1, 2, 3, 4, 5, 6, 100, 65536):
            value = ((int(segment["reference"]) + offset) << 12) | (original & 4095)
            q.p(address, value)
            assert timing(q, index, 3) == expected
    finally:
        q.p(address, original)


def reference_source(mode, private=3, tomic=0):
    """Run two private k7674 commands. Waiting state 5 is an input to this oracle."""
    q = Board()
    q.initialize()
    q.slot_bytes = 262144
    for off, value in ((0,125),(0x20,1024),(0x24,1024),(0x70,8),(0x9C,4),(4,1)):
        q.p(q.tcfg+off,value,4)
    q.p(q.tcfg+0x18,2)
    q.p(q.tcfg+0x110,4112)
    q.p(q.b+0x3C0,tomic,4)
    src=q.b+0xC0+private*20
    assert [q.g(src+i*4,4) for i in range(5)]==[0,0,2,3,0]
    q.p(src+8,mode,4)
    q.defaults()
    q.call(7650,q.m,q.status)
    setup=q.section()
    assert q.g(q.m+0xef8+0x18,4)==tomic
    events=[]
    for _ in range(2):
        q.bus[0x201A0]=5
        q.call(9947,q.ts,q.status)
        q.call(7674,q.m,private,q.status)
        events.append(q.section())
    return setup,events


def verify_reference():
    from trace_trigger import mapping
    commands=mapping(sys.argv[1])
    reference=commands[2]["private"]
    assert reference==3
    baseline,_=reference_source(2,reference,1)
    selected,pulses=reference_source(0,reference)
    previous,_=reference_source(0,commands[0]["private"],1)
    assert [(a,b) for a,b in zip(baseline,previous) if a!=b]==[
        (("W",0x20A50,0x4000),("W",0x20A50,0x18000))]
    diff=[(a,b) for a,b in zip(baseline,selected) if a!=b]
    assert len(baseline)==len(selected)
    assert diff==[(("W",0x20E0C,0x20002C),("W",0x20E0C,0x200020)),
                  (("W",0x20A58,0x4000),("W",0x20A58,0x18000))]
    assert pulses==[[("W",0x20184,0x28),("R",0x201A0,5),("W",0x20184,8),
                     ("W",0x20A58,0x14000),("W",0x20A58,0x18000)]]*2
    _,other=reference_source(0,reference,1)
    assert other==[pulses[0][:3]+[("W",0x20e10,2)]]*2
    return dict(diff=diff,pulses=pulses,commands=commands)


def progress_oracle():
    """While waiting, k9946 latches the cursor without a second ARM."""
    q, _ = stamps(48,"A",0)
    assert [q.g(q.ts+off,4) for off in (0x40,0x48,0x50)]==[4,1,2]
    q.bus[0x201a0]=5
    a,b=q.alloc(),q.alloc()
    q.ops.clear()
    trials=[]
    for record in (0,1):
        for raw in (0,63,64,8256,16448,262080):
            q.bus.update({0x2109c:raw,0x210a0:0,0x210a4:record,0x210a8:0})
            q.call(9946,q.ts,a,b,q.status)
            assert q.section()==[("W",0x21098,1),("R",0x2109c,raw),("R",0x210a0,0),
                                 ("R",0x210a4,record),("R",0x210a8,0)]
            assert (q.g(a),q.g(b))==(record,max(0,raw-64)//8)
            trials.append([record,raw,q.g(b)])
    return trials


def repeat_oracle():
    """Replay two NI ARMs. The idle cursor value is a synthetic input."""
    q=Board();q.initialize();q.slot_bytes=262144
    for off,value in ((0,250),(4,0),(0x20,1024),(0x24,1024),(0x70,8),(0x9c,4)):
        q.p(q.tcfg+off,value,4)
    q.p(q.tcfg+0x18,2)
    q.p(q.tcfg+0x110,4112)
    q.p(q.b+0x3c0,0,4)
    q.p(q.b+0xc0+3*20+8,0,4)
    q.defaults();q.section()
    q.bus[0x201f8]=0xc03
    q.hook(8844,lambda:0)
    runs=[]
    for prior in (0,111552):
        q.bus.update({0x201a0:1,0x2109c:prior,0x210a0:0,0x210a4:0,0x210a8:0})
        q.call(7650,q.m,q.status)
        arm=q.section()
        assert arm[-2:]==[("W",0x20184,1),("W",0x20184,8)]
        assert ("W",0x21098,16) in arm
        assert not any(op=="R" and 0x2109c<=a<=0x210a8 for op,a,_ in arm)
        q.bus[0x201a0]=5
        q.call(9947,q.ts,q.status)
        active=q.section()
        q.bus[0x201a0]=1
        q.call(1225,q.t,q.status)
        stop=q.section()
        assert stop[:6]==[("R",0x201f8,0xc03),("W",0x21098,1),("R",0x2109c,prior),
                          ("R",0x210a0,0),("R",0x210a4,0),("R",0x210a8,0)]
        runs.append(dict(injectedPosition=prior,arm=arm,waiting=active,stop=stop))
    return runs


def credit_sequence(second=(8192,256)):
    """Run channel-start and two additional credit writes via NI's own vtable."""
    q=DMA()
    q.init(0)
    q.p(q.channel+0x160,8192,4)
    q.invoke(11301)
    initial=q.ops[:]
    assert initial[-2:]==[("W",0x24810,8192),("W",0x24800,0x100)]
    for amount in second:
        n=len(q.ops)
        fn=q.g(q.g(q.channel)+0xf0)
        assert fn==q.syms[k(11304)]
        q.call(11304,q.channel,amount)
        assert q.ops[n:]==[("W",0x24810,amount)]
    q.invoke(11298)
    assert q.ops[-5:]==[('W',0x24800,0),('W',0x24800,512),('R',0x24800,1024),
                       ('R',0x24800,1024),('w',0x2158,2)]
    assert sum(v for op,a,v in q.ops if (op,a)==('W',0x24810))==16640
    return q.ops


def live_readout(rate=250,blocks=2,points=2048,span=262144,check_seeks=False,indices=None):
    """Inject ongoing progress. Read the actual ARM and DMA ops from NI."""
    double_window = (rate,blocks,points,span)==(500,326,7680,1<<28)
    assert double_window or (rate in (250,500,750,1250,2500,5000,6250,12500) and
        span in (262144,1048576,16777216,1<<28) and blocks in (2,4,16,264,7813) and points in (2048,3840))
    size=points*8+256
    assert blocks*points*8+256+4096<span
    q=Board()
    q.initialize()
    q.slot_bytes=span
    for off,value in ((0,rate),(4,0),(0x20,1024),(0x24,1024),(0x70,8),(0x9c,4)):
        q.p(q.tcfg+off,value,4)
    q.p(q.tcfg+0x18,2)
    q.p(q.tcfg+0x110,4112)
    q.p(q.b+0x3c0,0,4)
    q.p(q.b+0xc0+3*20+8,0,4)
    q.defaults()
    q.call(7650,q.m,q.status)
    setup=q.section()
    for addr,value in [(0x20e0c,0x200020),(0x20a58,0x18000),(0x20290,128*rate),
                       (0x20298,136*rate+1),(0x20420,0x30000000|rate),(0x20420,0x08000000|rate)]:
        assert ("W",addr,value) in setup, (hex(addr),[k for k in setup if k[1]==addr])
    assert ('W',0x21014,span) in setup and ('W',0x21010,2*span) in setup
    memory_plan=allocation(q,points)
    assert memory_plan[1]==('supplied',size)
    if double_window:
        assert memory_plan==[('allocated',65536),('supplied',61696),('format',2,4)]
    q.bus.update({0x2109c:(blocks+1)*8*points,0x210a0:0,0x210a4:0,0x210a8:0,0x201a0:5})
    results=[]
    if indices is None:
        indices=range(blocks)
    assert sorted(set(indices))==list(indices) and indices[0]>=0 and indices[-1]<blocks
    for idx in indices:
        start=idx*points
        values=(0x13,0x93,0xd3)
        i=start//points
        pair=(values[i//3%3],values[i%3]) if check_seeks else (0xd3,0xd3)
        data=fetch(size,points=points,records=2,index=0,slot_bytes=span,
                   window=(q,start,start+points),acquiring=True,seek_status=pair[0],seek_confirm=pair[1])
        assert [v for op,reg,v in data['ops'] if (op,reg)==('R',0x21030)] == list(pair)
        ops=data["ops"]
        assert len(ops)==29 and ("W",0x21018,start*8) in ops
        assert not any(x[0]=="W" and x[1]==0x20184 for x in ops)
        # fetch() clears and reuses the same list. Freeze this window before
        # the next virtual transfer, then validate the saved sequence.
        results.append(ops.copy())
    seeks=[v for ops in results for op,addr,v in ops if (op,addr)==('W',0x21018)]
    assert seeks==[i*points*8 for i in indices]
    if check_seeks:
        pairs={tuple(v for op,addr,v in ops if (op,addr)==('R',0x21030)) for ops in results}
        assert pairs=={(a,b) for a in values for b in values}
    return results


def verify_seek_transition():
    # v56 A1 stopped before the second read. Use its original timed events
    # and position for each possible completion pair with 0x93. All values
    # after the first read are counterfactual and only test NI behavior.
    results = []
    for first,second in ((0x93,0x13),(0x93,0xd3),(0x93,0x93),(0x13,0x93),(0xd3,0x93)):
        q,e = stamps(56, "A", 1)
        allocation_log = allocation(q, 2048)
        _,end,_,position,_,_ = timing(q,0,3)
        plan=window_position(e['segments'][0], 1)
        assert plan['firstGroup']==position and plan['seekBytes']==1920
        result = fetch(allocation_log[1][1],points=2048,records=2,index=0,
                       slot_bytes=262144,window=(q,position,end),seek_status=first,seek_confirm=second)
        assert ("W",0x21018,1920) in result['ops']
        results.append(result['ops'])
    return results


def validate():
    phases = []
    for v in (40, 41, 42, 43, 44, 45, 46, 48, 49, 50, 56, 57, 58, 59, 60, 61):
        div = timing_divisor(v)
        for name in ("A" if v in (43,48) else "AB"):
            coarse, _ = stamps(v, name, 0)
            q, e = stamps(v, name, 0 if waited(v) else 1)
            allocation_log = allocation(q, 2048)
            assert allocation_log == [
                ("allocated", 65536),
                ("supplied", 16640),
                ("format", 2, 4),
            ]
            for j, segment in enumerate(e["segments"]):
                if v == 43:
                    verify_tdc_fields(q, segment, j)
                    verify_tdc_fields(coarse, segment, j)
                plan = window_position(segment, div, waited(v))
                assert plan["coarseGroup"] == timing(coarse, j, 3)[3]
                ready, end, ref, position, begin, fine = timing(q, j, 3)
                assert (
                    ready == 1
                    and end == position + 2048
                    and position == plan["firstGroup"]
                )
                assert fine == (int(segment["tdc"]) & 255 if not waited(v) else 0)
                assert timing(q, j, 2)[3] - position == 1024
                result = fetch(
                    allocation_log[1][1],
                    points=2048,
                    records=2,
                    index=j,
                    slot_bytes=262144,
                    window=(q, position, end),
                )
                assert ("W", 0x21018, plan["seekBytes"] + j * 262144) in result["ops"]
                phases.append(
                    dict(
                        version=v,
                        card=name,
                        record=j + 1,
                        layout=plan,
                        allocation=allocation_log,
                        sequence=result["ops"],
                    )
                )
    return phases


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        sys.exit("Usage: python3 tools/trace_windows.py build/ni-linux")
    print(json.dumps(dict(virtual=True, windows=validate(), seekTransitions=verify_seek_transition(), reference=verify_reference(),progress=progress_oracle(),live=live_readout(),stream=live_readout(1250,4),longerBlocks=live_readout(1250,4,3840),oneMiB=live_readout(1250,16,3840,1048576),sixteenMiB=live_readout(1250,264,3840,16777216,check_seeks=True),credits=credit_sequence(),two_blocks=credit_sequence((8448,)),rearm=repeat_oracle())))
