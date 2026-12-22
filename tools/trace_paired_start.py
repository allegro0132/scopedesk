"""NI-SCOPE 26.8 digital start selection on isolated virtual boards.

Runs the original DSF field writers, trigger command and status latch.
Apply/release order and controller states are test inputs. No PCI access.
"""
import json
from pathlib import Path
import sys

from trace_capture import Board
from trace_routes import tables
from trace_trigger import mapping


class Endpoint:
    def __init__(self, rows, divisor, sender, *, slope=1):
        assert slope in (1, 2, 3) and (not sender or slope==1)
        listen = {1: 0x10000, 2: 0x20000, 3: 0}[slope]
        self.rows = rows
        self.sender = sender
        q = self.q = Board()
        q.initialize()
        self.symbol = {addr: key for key, addr in q.syms.items()}
        q.slot_bytes = 1 << 28
        for off, value in ((0,divisor),(4,0),(0x20,1024),(0x24,1024),(0x70,8),(0x9c,4)):
            q.p(q.tcfg+off,value,4)
        q.p(q.tcfg+0x18,2)
        q.p(q.tcfg+0x110,4112)
        q.p(q.b+0x3c0,0,4)
        q.p(q.b+0xc0+3*20+8,0,4)  # pending reference, no pulse
        q.p(q.b+0xc0+2*20+8,0 if sender else 1,4)
        q.p(q.b+0xc0+2*20+12,3 if sender else slope,4)
        q.defaults()
        self.setup = q.section()
        assert not any(0x20a10 <= a <= 0x20a34 for _,a,_ in self.setup)
        for key,val in ((0x20e0c,0x200020),(0x20a50,0x18000 if sender else listen),
                        (0x20a58,0x18000),(0x20290,128*divisor),(0x20298,136*divisor+1),
                        (0x20420,0x30000000|divisor)):
            assert ('W',key,val) in self.setup
        self.history = []

    def apply(self, row, source=None, *, output_last=False):
        q = self.q
        _,release,options = self.rows[row]
        operations = release if source is None else options[source,0]
        changed = {}
        for field,value in operations:
            index = field & 0x7ffffff
            assert index in (0,6) and (not index or self.sender)
            h = changed[index] = q.cross+8+40*index
            assert q.g(h+8)>>32 == index
            q.call(self.symbol[q.g(q.g(h)+0x30)],h,field>>27,value,q.status)
        assert not q.section()
        # The harness chooses the commit order. Check that finalizing the
        # source before driving the line does not change either command.
        for i in sorted(changed) if output_last else changed:
            h = changed[i]
            q.call(self.symbol[q.g(q.g(h)+0x18)],h,q.status,0)
        writes = q.section()
        self.history.extend(writes)
        return writes

    def select(self):
        expected = 0x18100 if self.sender else 0x10108
        src = 57 if self.sender else 2
        assert self.apply(17,src) == [('W',0x20a50,expected)]
        assert self.apply(22,68) == self.apply(17,src) == []

    def arm(self, divisor):
        q = self.q
        q.call(7650,q.m,q.status)
        ops = q.section()
        assert not any(0x20a00 <= a < 0x20c00 for _,a,_ in ops)
        assert ('W',0x20420,0x08000000|divisor) in self.setup+ops
        assert ops[-2:] == [('W',0x20184,1),('W',0x20184,8)]
        assert ('W',0x21098,16) in ops

    def poll(self, state):
        q = self.q
        q.bus[0x201a0] = state
        q.call(9947,q.ts,q.status)
        assert q.section() == [('W',0x20184,0x28),('R',0x201a0,state),('W',0x20184,8)]

    def pulse(self, private):
        assert self.sender and private == 2
        self.q.call(7674,self.q.m,private,self.q.status)
        burst = self.q.section()
        assert burst == [('W',0x20a50,0x454100),('W',0x20a50,0x458100)]
        self.history.extend(burst)

    def close(self):
        q = self.q
        q.bus.update({0x201a0:1,0x201f8:0xc03,0x2109c:99968,0x210a0:0,0x210a4:0,0x210a8:0})
        q.hook(8844,lambda:0)  # no timestamp reader
        q.call(1225,q.t,q.status)
        stop = q.section()
        assert stop[:6] == [('R',0x201f8,0xc03),('W',0x21098,1),('R',0x2109c,99968),
                            ('R',0x210a0,0),('R',0x210a4,0),('R',0x210a8,0)]
        assert self.apply(22) == []
        remain = 0x458000 if self.sender else 0x10008
        assert self.apply(17) == [('W',0x20a50,remain)]
        assert self.apply(17) == []
        assert all(k=='W' and a in (0x20a10,0x20a50) for k,a,v in self.history)
        return [[hex(a),hex(v)] for _,a,v in self.history]


def verify(directory):
    names,edges,rows=tables(directory)
    public=mapping(directory)[0]
    assert public['name']=='start' and public['private']==2
    assert [names[name] for name in ('SoftwareStart','StartTrigger','PXI_Trig0')]==[57,39,2]
    routes={(a,b,row) for a,b,_,row in edges}
    assert {(57,68,17),(2,68,17),(68,39,22),(39,2,9)} <= routes
    results=[]
    for divisor in (1250,2500,5000,6250,12500):
        for last in (False,True):
            a,b=[Endpoint(rows,divisor,sender) for sender in (True, False)]
            for card in (a,b):
                card.select()
            commands=[('W',0x20a10,0x120),('W',0x20a50,0x458100)]
            assert a.apply(9,39,output_last=last)==(commands[::-1] if last else commands)
            assert a.apply(9,39)==[]
            for card in (a,b):
                card.arm(divisor)
                for _ in range(3):
                    card.poll(2)
            a.poll(2)
            a.pulse(public['private'])
            for card in (a,b):
                for state in (3,5,5,5):
                    card.poll(state)
            assert a.apply(9)==[('W',0x20a10,0x20)] and a.apply(9)==[]
            at,bt=[c.close() for c in (a,b)]
            results.append(dict(divisor=divisor,outputLast=last,source=at,listener=bt))
    return dict(virtual=True,trigger=public,statesInjected=True,hardwareTimingMeasured=False,
                phaseVerified=False,frontPanelWrites=0,experiments=results)


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python3 -B tools/trace_paired_start.py NI_LINUX_DIRECTORY')
    print(json.dumps(verify(Path(sys.argv[1])),indent=2,sort_keys=True))
