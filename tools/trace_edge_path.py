"""NI-SCOPE 26.8 virtual Tomic analog front end and reference trigger.

The NI device is simulated by trace_capture.Board. No card is opened.
Use the actual kernel's serial handlers and its own mux table/field methods.
This traces the selected subset, not a replay of unrelated clock or ADC setup.
"""
from pathlib import Path
import sys
from trace_capture import Board
from trace_routes import tables


class Analog:
    def __init__(self,directory,*,band=300):
        assert band in (20,300)
        self.band = band
        names,edges,self.rows=tables(directory)
        assert names["AnalogFEMTrigger"]==41 and names["TDCInput"]==43
        assert names["TDCOutputEnabled"]==37 and names["ReferenceTrigger"]==40
        assert names["TopazDSFInput/ReferenceTriggerSelect"]==69
        assert {(s,d,k) for s,d,_,k in edges}.issuperset({(41,43,0),(37,69,20),(69,40,25)})
        q=self.q=Board()
        q.initialize()
        self.syms={a:k for k,a in q.syms.items()}
        self.root=q.g(q.m+0x530)
        self.global_settings=q.alloc(0x200)
        self.trigger=[q.g(q.m+0x448+12+i*4,4) for i in range(21)]
        assert self.trigger==[0,0,2,1,5,0,1,0,4,0,4,1,1,0,0,8,32,3,0,0,0]
        self.base=[0,0,0,0,1,1000000,21,0,32768]
        self.clock=q.dsf+0x14a0
        q.ops.clear()
        self.route(4,54)
        assert q.section()==[('W',0x20e00,0x10df)]
        self.latch=0
        self.source=None
        self.bias=[32768,32768]
        self.profile=[False,False]
        self.count=0

    def route(self,mux,source):
        q=self.q
        seen={}
        for field,v in self.rows[mux][2][source,0]:
            i=field&0x7ffffff
            if i==0xcd:
                q.call(5029,self.clock,field>>27,v,q.status)
                seen[i]=self.clock
            else:
                assert i in (2,31)
                h=q.cross+8+40*i
                q.call(self.syms[q.g(q.g(h)+0x30)],h,field>>27,v,q.status)
                seen[i]=h
        for i,h in seen.items():
            q.call(5031 if i==0xcd else self.syms[q.g(q.g(h)+0x18)],h,q.status,0)

    def flush(self):
        q=self.q
        q.call(3755,q.m+0x800,q.status)
        q.call(3759,q.m+0x800,q.status)
        steps=[]
        for op,address,v in q.section():
            if op=='R':
                assert address==0x20e58 and v==1
            elif op=='W':
                assert address in (0x20e60,0x20e5c,0x20e54,0x20e0c)
                steps.append((address,v))
            else:
                assert op=='T' and v==2
                steps.append(('us',address))
        self.count+=1
        return steps

    def word(self,i):
        hi=4 if self.source is None else (6 if self.source==i else 5)
        lo=(0x431f56dc if self.band==20 else 0x031f56dc) if i<2 and self.profile[i] else 0x111fd6dd
        return [(0x20e60,hi),(0x20e5c,lo),(0x20e54,0xf422410+(i<<18))]

    def input(self,i,active,code):
        q=self.q
        addr=self.root+0x158*i
        cfg=q.alloc(0x74)
        q.u.mem_write(cfg,bytes(q.u.mem_read(addr+0x20,0x74)))
        if not self.profile[i]:
            assert [q.g(cfg+4*k,4) for k in range(9)]==self.base
        settings=[17,0,0,0,0,1000000,6 if self.band==20 else 18,1,code] if active else self.base
        for k,v in enumerate(settings):
            q.p(cfg+4*k,v,4)
        q.ops.clear()
        q.call(3579,addr,cfg,self.global_settings,q.status)
        observed=self.flush()
        change=self.profile[i]!=active
        dac=self.bias[i]!=code
        self.profile[i]=active
        self.bias[i]=code
        self.latch=(self.latch&~(2<<(2*i))) | (int(active)*2<<(2*i))
        wanted=[]
        if dac:
            wanted.extend([(0x20e5c,0x180000+(i<<16)+code),(0x20e54,0x65a1701)])
        if change or dac:
            wanted+=self.word(i)+[(0x20e5c,self.latch),(0x20e54,0x25e0701)]
            wanted.append(('us',(30000 if dac else 0)+(6650 if change and not dac else 650 if change else 0)))
        assert observed==wanted,(observed,wanted)

    def levels(self,i,rising,low,high):
        q=self.q
        cfg=q.b+0x3a8
        # 0x3450eb/0x3450f2 -> 0x359fe0 -> 0x294b80: r8 is +0x3a8
        # and becomes builder +0x1c0 (10469). r9 becomes +0x1c8 (10470).
        values=[low,high,2,int(rising),2,i,1,1,1]+self.trigger[9:]
        for k,v in enumerate(values):
            q.p(cfg+4*k,v,4)
        q.ops.clear()
        q.call(3626,q.m+0x448,cfg,q.status)
        observed=self.flush()
        self.source=i
        words=[x for slot in range(3) for x in self.word(slot)]
        wanted=[(0x20e5c,0x81+i),(0x20e54,0x2520701)]+words
        if rising:
            wanted.append((0x20e0c,0x20002c))
        wanted+=[(0x20e5c,0x180000+(high<<4)),(0x20e54,0x6561701),
                 (0x20e5c,0x190000+(low<<4)),(0x20e54,0x6561701),('us',500),('us',500)]
        assert observed==wanted,(observed,wanted)

    def restore(self):
        q=self.q
        cfg=q.b+0x3a8
        for k,v in enumerate(self.trigger):
            q.p(cfg+4*k,v,4)
        q.ops.clear()
        q.call(3626,q.m+0x448,cfg,q.status)
        observed=self.flush()
        wanted=[(0x20e5c,0x80),(0x20e54,0x2520701)]
        if self.rising:
            wanted.append((0x20e0c,0x20002e))
        wanted+=[(0x20e5c,0x180000),(0x20e54,0x6561701),
                 (0x20e5c,0x190000),(0x20e54,0x6561701),('us',500),('us',500)]
        assert observed==wanted,(observed,wanted)

    def reference(self):
        q=self.q
        for i,v in enumerate((0,0,1,3,0)):
            q.p(q.b+0xc0+3*20+i*4,v,4)
        q.ops.clear()
        q.call(2286,q.m+0xef8,q.b+0xc0,1,q.status)
        q.call(3755,q.m+0x800,q.status)
        q.call(3759,q.m+0x800,q.status)
        ops=q.section()
        assert ('W',0x20a58,0) in ops and ('W',0x20b1c,15) in ops,ops
        self.route(20,37)
        self.route(25,69)
        self.route(0,41)
        assert q.section()==[('W',0x20a58,0x200148),('W',0x20b1c,0x6000f),('W',0x20e00,0x11df)]

    def verify(self,i,rising):
        self.rising=rising
        self.input(0,True,32770)
        self.input(1,True,32771)
        self.input(i,True,26057 if rising else 38999)
        self.levels(i,rising,1905,2117)
        self.reference()
        self.input(i,True,38999 if rising else 26057)
        self.restore()
        self.input(0,False,32768)
        self.input(1,False,32768)
        return self.count


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit("usage: python3 tools/trace_edge_path.py NI_LINUX_DIRECTORY")
    root=Path(sys.argv[1])
    count=sum(Analog(root).verify(i,rising) for i in (0,1) for rising in (True,False))
    print("NI virtual analog reference: two inputs, both polarities, 1 MΩ DC 1 V, 3 muxes,",count,"serial steps")
