"""Replay the v197/v198 status words through the pinned NI driver on virtual buses.

The latch inputs, reply order, eight completed slots and progress are fixtures.
The hardware snapshots do not establish when a new status would have appeared.
"""
import json
import sys

from trace_capture import fetch
from trace_rate_chain import acquire, allocation, POINTS, SPAN
from trace_segmented import controller


def statuses():
    q, _ = controller(16, False)
    q.bus.update({0x201f8:0xc01, 0x2109c:64, 0x210a0:0, 0x210a4:8, 0x210a8:0})
    q.hook(8844, lambda:0)
    t = q.g(q.ts+0x18)
    data = q.alloc(48*16)
    q.p(t+0x80, data)
    q.p(t+0x88, data+48*16)
    q.p(t+0x108, 1, 4)
    q.p(t+0xc0, 8)
    q.p(t+0xc8, 8)
    out = q.alloc()
    values = []
    for state in (3,5,6,14,6,3,5):
        q.bus[0x201a0] = state
        expected = [('W',0x20184,0x28), ('R',0x201a0,state), ('W',0x20184,8)]
        q.call(9947, q.ts, q.status)
        assert q.section() == expected and q.g(q.ts+0x30,4)==state
        q.call(9953, q.ts, q.status)
        q.call(1210, q.t, out, q.status)
        assert q.section() == [('R',0x201f8,0xc01), ('W',0x21098,1),
                               ('R',0x2109c,64), ('R',0x210a0,0),
                               ('R',0x210a4,8), ('R',0x210a8,0)] + expected
        row = [q.g(out,4), q.g(q.ts+32), q.g(q.ts+40)]
        assert row == [state,8,0]
        values.append(row)
    return values


def seeks():
    # At the failed seek the card had not granted this window's data.
    # Replay only on a synthetic reader. The Mac driver does not accept
    # 0x53 as a successful seek confirmation.
    size, start = POINTS*8+256, 278*POINTS
    q, _ = acquire(2500, 4, (0,1,2,3))
    assert allocation(q, POINTS)[1] == ('supplied',size)
    q.bus.update({0x201a0:5,0x2109c:8580800,0x210a0:0,0x210a4:0,0x210a8:0})
    results = []
    for first in (0x13,0x53,0x93,0xd3):
        for second in (0x13,0x53,0x93,0xd3):
            ops = fetch(size, seek_status=first, seek_confirm=second, points=POINTS, records=2, index=0,
                        slot_bytes=SPAN, window=(q,start,start+POINTS), acquiring=True)['ops']
            assert len(ops)==29
            assert [(a,v) for op,a,v in ops if op=='W' and 0x21018<=a<=0x21020] == [
                (0x2101c,0), (0x21020,SPAN), (0x21018,start*8)]
            assert [v for op,a,v in ops if op=='R' and a==0x21030]==[first,second]
            results.append([first,second])
    return results


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_latches.py NI_DIRECTORY')
    print(json.dumps(dict(virtual=True, statusCountRows=statuses(), seekOffset=278*POINTS*8,
                          controllerReads=seeks()), indent=2))
