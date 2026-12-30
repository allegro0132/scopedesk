"""Exercise the one- and two-slot Live status latch on the pinned NI-SCOPE virtual bus.

State order and counts are fixtures. No inference about time or the next
physical state follows from these inputs. The driver decides when to unlatch.
"""
import json
import sys
from trace_segmented import controller


def status_path(next_state, slots):
    q, _ = controller(slots, False)
    q.bus.update({0x201f8:0xc01, 0x2109c:64, 0x210a0:0, 0x210a4:slots-1, 0x210a8:0})
    q.hook(8844, lambda:0)
    t = q.g(q.ts+0x18)
    data = q.alloc(48*slots)
    q.p(t+0x80, data)
    q.p(t+0x88, data+48*slots)
    q.p(t+0x108, 1, 4)
    q.p(t+0xc0, slots-1)
    q.p(t+0xc8, slots-1)
    out = q.alloc()
    rows = []
    for state in (5,14,next_state):
        prefix = [('W',0x20184,0x28), ('R',0x201a0,state)]
        q.bus[0x201a0] = state
        if state==10:
            q.bus.update({0x2109c:0, 0x210a4:slots})
            q.p(t+0xc0, slots)
            q.p(t+0xc8, slots)
            reply = iter((10,1))
            q.bus[0x201a0] = lambda:next(reply,1)
        q.call(9947, q.ts, q.status)
        assert q.g(q.ts+0x30,4)==state
        if state==10:
            assert q.section()==prefix+[('W',0x20184,0x24), ('R',0x201a0,1), ('W',0x20184,4)]
            rows.append([10,'stop'])
            break
        assert q.section()==prefix+[('W',0x20184,8)]
        q.call(9953, q.ts, q.status)
        q.call(1210, q.t, out, q.status)
        assert q.section()==[('R',0x201f8,0xc01), ('W',0x21098,1),
                             ('R',0x2109c,64), ('R',0x210a0,0),
                             ('R',0x210a4,slots-1), ('R',0x210a8,0)]+prefix+[('W',0x20184,8)]
        assert [q.g(out,4),q.g(q.ts+32),q.g(q.ts+40)]==[state,slots-1,0]
        rows.append([state,'release'])
    return rows


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_live_latch.py NI_DIRECTORY')
    print(json.dumps(dict(virtual=True, paths={slots:[status_path(s,slots) for s in (3,5,6,10,14)]
                                             for slots in (1,2)})))
