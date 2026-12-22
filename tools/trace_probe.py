"""Reproduce the Topaz probe-compensation lifecycle on NI's virtual bus.

Local pinned NI kernel image only. No connection to IOKit or the host app.
The resource manager is simulated. This cannot establish the output
pin's routing, impedance, voltage, frequency, or physical enable state.
"""
import json
from pathlib import Path
import sys
from trace_capture import Board
from trace_dma import STUB, k
from trace_probe_binding import construct_probe, supervisor_for


def lifecycle(words=(0,0), *, board=None):
    if board is None:
        q=Board()
        q.setup()
    else:
        q=board
        assert not q.ops
    obj,pool=construct_probe(q)
    vt=q.g(obj)
    assert [q.g(vt+n) for n in (0x30,0x38,0x40)]==[q.syms[k(i)] for i in (5459,5458,5454)]
    manager=q.alloc()
    q.p(manager,manager+0x80)
    q.p(manager+0xb0,STUB+0x9400)
    q.p(manager+0xb8,STUB+0x9408)
    supervisor=supervisor_for(q,manager,words)
    events=[]

    def reserve():
        assert q.arg(0)==manager and not q.g(supervisor+0x28)
        events.append("reserve")
        return pool

    def release():
        assert q.arg(0)==manager and q.g(supervisor+0x28)==obj
        assert q.ops[-1]==("W",0x20e20,1)
        events.append("release")
        return 0

    q.handlers[STUB+0x9400]=reserve
    q.handlers[STUB+0x9408]=release
    q.ops.clear()
    bad=q.alloc()
    q.p(bad+8,0xffffffff,4)
    q.call(9609,supervisor,1,0,0,bad)
    assert not q.ops and q.g(supervisor+0x10,4)==2
    runs=[]
    for phases in ((1,),(2,3),(4,1)):
        q.ops.clear()
        events.clear()
        q.trace.clear()
        q.call(9603,supervisor,q.status)
        assert k(14951) in q.trace
        events.append('resolve')
        assert not q.ops and q.g(supervisor+0x10,4)==3 and q.g(supervisor+0x28)==obj
        states=[3]
        for phase in phases:
            q.call(9609,supervisor,phase,0,0,q.status)
            states.append(q.g(supervisor+0x10,4))
            assert q.g(q.dsf+0x15a8,4)==0
        # k5918 copies both settings. The Topaz virtual method k5459
        # does not send either value to its probe control register.
        assert tuple(q.g(obj+0x20+4*i,4) for i in range(2))==words
        assert states[-1]==5 and q.ops==[("W",0x20e20,2)]
        assert k(5459) in q.trace and k(5918) in q.trace
        q.call(9602,supervisor,q.status)
        assert k(5458) in q.trace
        assert not q.g(supervisor+0x28) and q.g(supervisor+0x10,4)==2
        assert events==["reserve","resolve","release"] and q.g(q.dsf+0x15a8,4)==0
        assert q.ops==[("W",0x20e20,2),("W",0x20e20,1)]
        runs.append(dict(phases=phases,states=states+[2],resources=list(events),ops=list(q.ops)))
    del q.handlers[STUB+0x9400],q.handlers[STUB+0x9408]
    return dict(virtual=True,resourceManager="simulated",physicalOutputVerified=False,runs=runs)


if __name__=="__main__":
    if not __debug__ or len(sys.argv)!=2 or not Path(sys.argv[1]).is_dir():
        sys.exit("usage: python3 tools/trace_probe.py NI_LINUX_DIRECTORY")
    print(json.dumps(lifecycle(),sort_keys=True))

