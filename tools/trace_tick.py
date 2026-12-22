"""Combine the NI counter lifecycle and internal reference route on one virtual board.

Never writes a front-panel or backplane output. The virtual bus models
control registers only. It cannot establish the oscillator frequency or
whether ReferenceTrigger receives the signal on a physical digitizer.
The probe compensation commands are identical with either receiver.
These traces do not show which FPGA net, if any, carries their output.
"""
import json
from pathlib import Path
import sys
from trace_probe_route import Routes, tables, lifecycle


def run(rows, mode, slope, idle, source=36):
    assert source in (36,51)
    selection={36:0x130,51:0x133}[source]
    assert rows[20][2][source,0]==[(0x18000002,1),(0x08000002,selection&127),
                                   (0x68000002,0),(0x3800001f,6)]
    route=Routes(rows,mode,slope)
    q=route.q

    def pins():
        return tuple(q.g(route.point(n)+16,4) for n in (14,15))

    def values():
        return q.g(route.point(2)+16,4),q.g(route.point(31)+16,4)

    def quiet():
        assert pins()==(0,0)
        assert q.g(q.dsf+0x15a8,4)==0

    quiet()
    assert values()==(idle,15)
    writes=list(route.apply(20,source))
    assert writes==[('W',0x20a58,idle|selection),('W',0x20b1c,0x6000f)]
    assert route.apply(25,69)==[] and route.apply(20,source)==[]
    assert values()==(idle|selection,0x6000f)
    quiet()
    stages=lifecycle((9999,5000),board=q)['runs']
    quiet()
    assert len(stages)==3 and q.section()==[('W',0x20e20,2),('W',0x20e20,1)]
    for item in stages:
        assert item['ops']==[('W',0x20e20,2),('W',0x20e20,1)]
        writes.extend(item['ops'])
    assert values()==(idle|selection,0x6000f)
    assert route.apply(25)==[]
    writes+=route.apply(20)
    assert writes[-1]==('W',0x20a58,idle) and values()==(idle,0x6000f)
    route.restore_field(31,7,0,0x20b1c,15)
    writes.append(('W',0x20b1c,15))
    assert values()==(idle,15)
    quiet()
    assert len(writes)==10 and {r for k,r,v in writes}=={0x20a58,0x20b1c,0x20e20}
    return dict(inputMode=mode,edge=slope,initial=hex(idle),
                writes=[[hex(r),hex(v)] for _,r,v in writes])


def main(directory,source=36):
    names,edges,rows=tables(directory)
    assert names['FrequencyOut']==36 and names['TestTone']==51 and source in (36,51)
    assert {(a,b,r) for a,b,_,r in edges}.issuperset({(36,69,20),(51,69,20),(69,40,25)})
    inputs=[(1,1,0x10000),(1,2,0x20000),(None,3,0x4000),(0,3,0x18000)]
    checks=[run(rows,*s,source=source) for s in inputs]
    print(json.dumps(dict(virtual=True,frequencyMeasured=False,route=[source,69,40],
                          frontPanelWrites=0,checks=checks),indent=2,sort_keys=True))


if __name__=="__main__":
    if not __debug__ or not (len(sys.argv)==2 or len(sys.argv)==3 and sys.argv[2]=='--tone'):
        sys.exit("usage: python3 tools/trace_tick.py NI_LINUX_DIRECTORY [--tone]")
    main(Path(sys.argv[1]),51 if len(sys.argv)==3 else 36)
