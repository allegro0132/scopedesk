"""Check the NI 26.8 active-read address and credit after a slot rollover.

The program runs against isolated instruction emulators. Board position,
running state, host allocation and PCI completions are supplied by the test.
No statement about hardware at a live rollover follows from the trace alone.
"""
import json
import sys
from trace_capture import Board, fetch
from trace_windows import allocation

POINTS = 3840
STEP = POINTS * 8
PAYLOAD = STEP + 256
READY = (0x13, 0x93, 0xD3)


def cursor_check(q, span):
    """Exercise NI's cursor conversion independently of the fetch shim."""
    assert [q.g(q.ts+off,4) for off in (0x40,0x48,0x50)]==[4,1,2]
    q.bus[0x201a0]=5
    records,groups=q.alloc(),q.alloc()
    q.section()
    cursor=set([0,1,63,64,72,128,360007680,384000000,1440000000,1536000000])
    for edge in (*(span*k for k in range(1,6)),1<<32):
        cursor.update(edge+delta for delta in (-PAYLOAD,-128,-64,-8,0,8,64,128,PAYLOAD))
    for complete in (0,1):
        for raw in sorted(cursor):
            low,high=raw&0xffffffff,raw>>32
            q.bus.update({0x2109c:low,0x210a0:high,0x210a4:complete,0x210a8:0})
            q.call(9946,q.ts,records,groups,q.status)
            ops=q.section()
            assert ops==[("W",0x21098,1),("R",0x2109c,low),("R",0x210a0,high),
                         ("R",0x210a4,complete),("R",0x210a8,0)]
            actual=(q.g(records),q.g(groups))
            expected=(complete,max(0,raw-64)//8)
            assert actual==expected,(raw,actual,expected)
    return dict(cases=2*len(cursor),highCounter=max(cursor),operations=5)


def run(span, divisor, laps):
    assert span in (1 << 24, 1 << 28) and 1 <= laps <= 32
    assert divisor in (1250, 6250)
    q = Board()
    q.initialize()
    q.slot_bytes = span
    for offset, value in [(0,divisor),(4,0),(0x20,1024),(0x24,1024),(0x70,8),(0x9c,4)]:
        q.p(q.tcfg+offset, value, 4)
    q.p(q.tcfg+0x18, 2)
    q.p(q.tcfg+0x110, 4112)
    q.p(q.b+0x3c0, 0, 4)
    q.p(q.b+0xc0+3*20+8, 0, 4)
    q.defaults()
    q.call(7650, q.m, q.status)
    setup = q.section()
    assert ('W',0x21014,span) in setup and ('W',0x21010,2*span) in setup
    assert ('W',0x20420,0x08000000 | divisor) in setup
    assert allocation(q, POINTS)[1] == ('supplied', PAYLOAD)
    checked = cursor_check(q, span)
    cases = []
    # Compare the original routine with explicit in-slot reads on both sides.
    # Include positions past the first revolution as absolute byte counts.
    for lap in range(1,laps+1):
        boundary = span*lap
        k = (boundary-PAYLOAD)//STEP
        tail = boundary-PAYLOAD
        head = boundary
        positions = (k*STEP-STEP, k*STEP, tail, tail, head, head, (k+2)*STEP, (k+3)*STEP)
        for i, start in enumerate(positions):
            assert start % 128 == 0 and start%span <= span-PAYLOAD, (lap, start)
            written = start + PAYLOAD + 8192
            q.bus.update({0x2109c:written&0xffffffff,0x210a0:written>>32,
                          0x210a4:0,0x210a8:0,0x201a0:5})
            pair = READY[len(cases)//3%3], READY[len(cases)%3]
            out = fetch(PAYLOAD, points=POINTS, records=2, index=0, slot_bytes=span,
                        window=(q,start//8,start//8+POINTS), acquiring=True,
                        seek_status=pair[0], seek_confirm=pair[1])
            ops = out['ops']
            seek = [(a, x) for op,a,x in ops if op=='W' and 0x21018<=a<=0x21020]
            assert seek == [(0x2101c,0),(0x21020,span),(0x21018,start%span)]
            assert [x for op,a,x in ops if op=='R' and a==0x21030] == list(pair)
            assert len(ops)==29 and not any(op=='W' and a==0x20184 for op,a,x in ops)
            assert [x for op,a,x in ops if op=='W' and a==0x24810][-1:] == [PAYLOAD]
            cases.append((start,start%span,pair))
    return dict(cursors=checked,bytesPerSlot=span,divisor=divisor,physicalReads=len(cases),laps=laps,
                lastLogical=cases[-1][0],lastSeek=cases[-1][1],
                statusPairs=len({p for _,_,p in cases}),opsPerRead=29,bytesPerRead=PAYLOAD)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv)!=2:
        raise SystemExit('usage: python3 tools/trace_rolling.py build/ni-linux (without -O)')
    rows=[run(s,d,n) for s,n in ((1<<24,4),(1<<28,5)) for d in (1250,6250)]
    print(json.dumps(dict(hardware=False, emulatedProgress=True, rows=rows), indent=2))
