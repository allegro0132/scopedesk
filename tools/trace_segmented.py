"""NI-SCOPE 26.8, isolated full-rate 1/2/4/8/16 record layout and timestamp test.

The slot count, simulated completion and synthetic edges are inputs. NI k7650,
k8844, k15231, k1212 and k717 run in the pinned x86 emulator. No hardware,
user clients or real DMA pages are used. Numbers below are not device results.
"""
import sys
from trace_analog_windows import FULL, Mode, reference_group
from trace_windows import Board, allocation, timing, k
from trace_capture import decode_record, fetch

MEMORY = 1 << 29
PRE, POST = FULL.pre, FULL.post
TICKS = 170001
LO, HI = 73, 171


QUARTERS = (PRE, (PRE+POST)//4, (PRE+POST)//2, (PRE+POST)*3//4)
def layout(index):
    if isinstance(index, Mode):
        assert index.divisor == 1 and 0 < index.pre < PRE and 0 < index.post < POST
        assert index.pre % 16 == index.post % 16 == 0
        return index
    assert 0<=index<4
    pre = QUARTERS[index]
    post = PRE+POST-pre
    assert pre%16==post%16==0
    return Mode(1, pre, post)


def source(n, analog, origin=0):
    """Events near a slot end, straddling it, and after a circular wrap."""
    span = MEMORY // n
    mode = layout(origin)
    post_ticks = mode.post//8+9
    result = []
    t = 7131098
    rows = []
    for i in range(n):
        dt = (mode.pre//8+6001, span // 64 - 701, span // 64 + mode.pre//8+1, 4000001)[i % 4]
        if n==16:
            # Force the first wrap. Leave a little more than one full
            # aperture per subsequent record within the 40 ms budget.
            dt = span//64-8 if i==0 else mode.pre//8+1024+i*64
        ref = t + dt
        phase = (11 * i + 1) % 16
        fine = ((ref + 3) << 12) | (phase << 8) | ((42 + 29*i) & 255)
        stop = dt + post_ticks + 1
        rows.append([0, ref, fine if analog else 0, t, ref, stop*8])
        for tag, value in ((2,t), (3,ref), (7,ref), (5,fine), (4,stop)):
            if analog or tag != 5:
                result.append((tag << 61) | value)
        t = ref + post_ticks + 50 + i
    if analog:
        # The next start may precede the previous stop cell.
        for i in range(5, len(result), 5):
            result[i-1], result[i] = result[i], result[i-1]
    return result, rows


def configured_controller(n, analog, origin=0, *, tdc=(HI,LO), intervals=None):
    """Return after k7651, before k7650, so route tests can compare both orders."""
    mode = layout(origin)
    assert n in (1,2,4,8,16)
    span = MEMORY // n
    q = Board()
    q.initialize()
    q.slot_bytes = span
    for off, value in ((0,1),(4,int(analog)),(8,tdc[0]),(12,tdc[1]),(0x20,mode.post),
                       (0x24,mode.pre),(0x70,8),(0x9c,4)):
        q.p(q.tcfg+off,value,4)
    q.p(q.tcfg+0x18,n)
    if intervals is None:
        q.p(q.tcfg+0x110,4112)
    else:
        assert len(intervals)==3 and tdc[0]>tdc[1]
        for pos,value in zip((0x48,0x50,0x110), intervals):
            q.p(q.tcfg+pos,value)
    q.p(q.b+0x3c0,0,4)
    q.p(q.b+0xc0+3*20+8,int(analog),4)
    if analog:
        q.p(q.b+0xc0+3*20+12,1,4)
    q.defaults()
    return q


def controller(n, analog, origin=0, *, tdc=(HI,LO), intervals=None):
    q = configured_controller(n, analog, origin, tdc=tdc, intervals=intervals)
    span, mode = q.slot_bytes, layout(origin)
    q.call(7650,q.m,q.status)
    ops=q.section()
    for addr,value in ((0x20290,mode.pre//8),(0x20298,mode.post//8+9),
                       (0x20420,0x30000001),(0x20420,0x08000001),
                       (0x21010,MEMORY),(0x21014,span),(0x202a0,n),(0x202a4,0)):
        assert ops.count(("W",addr,value))==1, (hex(addr),[x for x in ops if x[1]==addr])
    return q, ops


def positions(q, n, analog, words, rows, origin=0, *, tdc=(HI,LO)):
    mode = layout(origin)
    q.hook(8844,lambda:0)
    t = q.g(q.t+0x260)
    dest = q.alloc(n*48)
    q.p(t+0x80,dest)
    q.p(t+0x88,dest+n*48)
    q.p(t+0xf0,int(analog),1)
    q.p(t+0x108,0,4)
    for i, row in enumerate(rows):
        d = decode_record(words, stride=4, tdc=analog, index=i, capacity=n)
        assert d["ready"] and d["slots"]==row, (n, i, analog, row, d)
        for j, val in enumerate(d["slots"]):
            q.p(dest+i*48+j*8,val)
    for j, value in enumerate(d["counters"]):
        q.p(t+0xa0+8*j,value)
    q.handlers.pop(q.syms[k(8849)])
    q.hook(1210,lambda:q.p(q.arg(1),10,4))
    assert allocation(q,2048)[1]==('supplied',16640)
    starts = []
    for i, row in enumerate(rows):
        _, ref, fine, start, _, stop = row
        ready,end,_,first,_,code = timing(q,i,3)
        expected = reference_group(ref-start,fine,tdc[1],tdc[0],mode) if analog else 8*(ref-start)-mode.pre
        assert (ready,first,end)==(1,expected,expected+mode.pre+mode.post), (n,i,analog,expected,first,end,ready)
        assert not analog or code==fine&255
        assert first>=0 and end<=stop
        starts.append(first)
    return starts


WINDOW, WITNESS, STEP, FRAMES = 30976, 16640, 30720, 688
KEEP = 8*(PRE+POST)


def expected(span, slot, first, stop, origin=0):
    """Compute complete DMA envelopes, including both discarded flanks."""
    start = first*8
    base = start-start%128
    point = base+(layout(origin).pre-1024)*8
    live = max(0, stop*8-span)
    for frame in range(FRAMES+1):
        if not frame:
            logical, size = point, WITNESS
        else:
            logical = base+min((frame-1)*STEP,KEEP+128-WINDOW)
            size = WINDOW
        lower = slot*span
        boundary = (logical//span+1)*span
        if logical+size <= boundary:
            parts=[(logical,0,size)]
        else:
            left=boundary-logical
            parts=[(boundary-size,size-left,left),(boundary,0,size-left)]
        assembled=0
        for part,(begin,skip,take) in enumerate(parts):
            assert begin%128==0 and live<=begin and begin+size<=stop*8
            assert logical+assembled==begin+skip and 0<take<=size-skip
            seek=lower+begin%span
            assert lower<=seek and seek+size<=lower+span
            assembled+=take
            yield (frame,part,lower,lower+span,seek,size,skip,take),begin,len(parts)
        assert assembled==size


def walk(q, n, analog, words, rows, starts, executable, all_frames, origin=0, *, tdc=(HI,LO), intervals=None, listener=False, steps=False, fixed_listener=False, wait_ms=None):
    import gc
    import subprocess
    packet = [n,int(analog),tdc[1] if analog else 0,tdc[0] if analog else 0,*words]
    assert not fixed_listener or listener
    assert not listener or (not analog and (n==4 or (n in (8,16) and (not origin or fixed_listener))))
    assert not steps or (not listener and n in (4,8,16) and analog and not origin)
    flag = "--compare-fixed-listener" if fixed_listener else "--compare-steps" if steps else "--compare-listener" if listener else "--compare"
    if wait_ms is not None:
        assert wait_ms in (100,200) and analog and not (steps or listener or fixed_listener)
        flag = '--wait'+str(wait_ms)
    args = [executable,flag] + ([str(origin)] if origin else [])
    output = subprocess.run(args,input=" ".join(map(str,packet))+"\n",
                            text=True,capture_output=True,check=True,timeout=45)
    lines = iter(output.stdout.splitlines())
    span = MEMORY//n
    total = transactions = splits = calls = 0
    assert allocation(q,3840)[1]==('supplied',WINDOW)
    for slot,first in enumerate(starts):
        observed=next(lines)
        assert observed==f"slot {slot} {first}", (analog,origin,slot,first,observed)
        witness = (layout(origin).pre-1024)*8//STEP+1
        probes = {0,1,2,witness-1,witness,witness+1,333,334,335,687,688}
        requests = list(expected(span,slot,first,rows[slot][-1],origin))
        for item,_,parts in requests:
            if parts==2:
                probes.update((item[0]-1,item[0],item[0]+1))
        if slot and all_frames:
            # Isolate each virtual session's allocator. The real input
            # to k717 is still the same register configuration and slot.
            q, _ = controller(n, analog, origin, tdc=tdc, intervals=intervals)
            assert allocation(q,3840)[1]==('supplied',WINDOW)
        for item,begin,parts in requests:
            assert tuple(map(int,next(lines).split()))==item
            frame,part,lower,upper,seek,size,_,_ = item
            total+=1
            splits+=part
            if not all_frames and frame not in probes:
                continue
            p = begin//8
            points = 2048 if frame==0 else 3840
            ops=fetch(size,points=points,records=n,index=slot,slot_bytes=span,window=(q,p,p+points))['ops']
            assert len(ops)==29
            assert [(addr,v) for op,addr,v in ops if op=='W' and addr in (0x2101c,0x21020,0x21018)]==[
                (0x2101c,lower),(0x21020,upper),(0x21018,seek)]
            calls+=1
            transactions+=len(ops)
            if calls%8==0:
                gc.collect()
        if all_frames:
            print('records',n,'analog',analog,'checked slot',slot,'total NI fetches',calls,
                  file=sys.stderr,flush=True)
    assert next(lines,None) is None and total-splits==n*(FRAMES+1)
    return dict(dmaCalls=total, splitFrames=splits, fetches=calls, readoutOperations=transactions)


def verify(executable, all_frames):
    import gc
    from hashlib import sha256
    import json
    results=[]
    for analog in (False,True):
        reference = None
        for n in (2,1,4,8):
            q,ops = controller(n,analog)
            assert len(ops)==319
            if n==2:
                reference=ops
            else:
                changed=[x for x,y in zip(ops,reference) if x!=y]
                assert changed==[("W",0x21014,MEMORY//n),("W",0x202a0,n)],changed
            words,rows = source(n,analog)
            starts = positions(q,n,analog,words,rows)
            checks = walk(q,n,analog,words,rows,starts,executable,all_frames)
            results.append(dict(records=n,source='comparator' if analog else 'local',
                           firstGroups=starts,memoryBytes=MEMORY,slotBytes=MEMORY//n,
                           configuration=len(ops),eventWords=len(words),
                           configurationSHA256=sha256(json.dumps(ops,separators=(',',':')).encode()).hexdigest(),
                           **checks))
            gc.collect()
    print(json.dumps(dict(ni='26.8',source='virtual',allFrames=all_frames,layouts=results),indent=2))


if __name__=='__main__':
    if not __debug__ or len(sys.argv) not in (3,4) or (len(sys.argv)==4 and sys.argv[3]!='--all'):
        sys.exit("usage: python tools/trace_segmented.py NI_LINUX_DIRECTORY SEGMENT_TEST [--all]")
    verify(sys.argv[2],len(sys.argv)==4)
