"""Check full-rate routed Tomic geometry in the pinned offline pair of NI emulators.

Run with the package directory as the only argument. Virtual registration,
pre-existing board status and event coordinates are inputs. The original NI
routines perform configuration, allocation, slot seek and DMA sequencing.
This has no PCI or DriverKit access.
"""
from trace_windows import Board,allocation
def build(rate,span,offset20,offset24):
    q=Board()
    q.initialize()
    q.slot_bytes=span
    for off,value in ((0,rate),(4,0),(0x20,offset20),(0x24,offset24),(0x70,8),(0x9c,4)):
        q.p(q.tcfg+off,value,4)
    q.p(q.tcfg+0x18,2)
    q.p(q.tcfg+0x110,4112)
    q.p(q.b+0x3c0,0,4)
    q.p(q.b+0xc0+3*20+8,0,4)
    q.defaults()
    q.call(7650,q.m,q.status)
    setup=q.section()
    assert allocation(q,2048)[1]==('supplied',16640)
    return q,setup
def verify():
    from trace_capture import fetch
    ref=build(1250,1<<24,1024,1024)[1]
    span=1<<28
    q,actual=build(1,span,1359936,1280000)
    assert len(actual)==len(ref)
    assert ('W',0x20290,160000) in actual and ('W',0x20298,170001) in actual
    assert ('W',0x21014,span) in actual and ('W',0x21010,2*span) in actual
    assert [v for op,reg,v in actual if op=='W' and reg==0x20420]==[0x30000001,0x08000001]
    expected={0x21010:2*span,0x21014:span}
    changed=[(x,y) for x,y in zip(ref,actual) if x!=y]
    assert len(changed)==4
    for (op,reg,value),(op2,reg2,new) in changed:
        assert op==op2=='W' and reg==reg2
        assert new==((value&~0xffff)|1 if reg==0x20420 else expected[reg])
    count=0
    for i in (0,1):
        for start in (0,(1<<20)-8,1<<20,11328000,23254016,11198984,11998976,span//8-2080):
            out=fetch(16640,points=2048,records=2,index=i,slot_bytes=span,window=(q,start,start+2048))
            assert ('W',0x21018,i*span+(start&~15)*8) in out['ops']
            assert len(out["ops"])==29
            count+=1
    print(f"NI routed full rate: unchanged time gates, 4 configuration changes, {count} x 29 readout operations")


if __name__=='__main__':
    import sys
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python tools/trace_full_rate.py <package directory> (assertions enabled)")
    verify()

