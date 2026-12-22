"""NI 26.8 full-rate analog reference, deep readout and slot boundaries.

Unicorn only. Supply synthetic events and private data. The original kernel
computes reference locations, start/end positions and physical seek addresses.
No assumption about hardware wrap flags, event semantics after overflow or
transport across a slot end is made from these address checks.
"""
import sys
from pathlib import Path
import subprocess
from trace_analog_windows import FULL, SPAN, SIZE, fixture, replay
from trace_windows import allocation
from trace_capture import fetch

WINDOW = 30976
STEP = 30720
COUNT = 688
KEEP = (FULL.pre + FULL.post)*8


def pieces(logical, size):
    """Split a full transfer into at most two in-slot transfers, in bytes."""
    assert logical >= 0 and logical % 128 == size % 128 == 0
    base, offset = divmod(logical, SPAN)
    if offset + size <= SPAN:
        return [(logical, offset, 0, size)]
    left = SPAN-offset
    shift = size-left
    edge = (base+1)*SPAN
    return [(edge-size, SPAN-size, shift, left), (edge, 0, 0, shift)]


def receive(q, slot, absolute, n):
    b = absolute//8
    points = {SIZE:2048, WINDOW:3840}[n]
    readout=fetch(n,points=points,records=2,index=slot,slot_bytes=SPAN,window=(q,b,b+points))
    ops=readout['ops']
    seeks=[(x,y) for op,x,y in ops if op=='W' and x in (0x2101c,0x21020,0x21018)]
    assert len(ops)==29
    assert seeks==[(0x2101c,slot*SPAN),(0x21020,(slot+1)*SPAN),(0x21018,slot*SPAN+absolute%SPAN)]
    return seeks[-1][1]-slot*SPAN


class Check:
    def __init__(self):
        self.waves = self.wraps = self.tests = self.split = self.strict = 0
        self.positions = []
        self.inputs, self.expected = [], []

    def run(self, q, slot, first, end, stop):
        assert end-first == FULL.pre+FULL.post
        if slot == 0:
            # fetch subsequently bridges k730 to the synthetic DMA channel.
            assert allocation(q,3840)[1]==('supplied',WINDOW)
        target=first*8
        base=target-target%128
        anchor=((first+FULL.pre-1024)//16)*128
        offsets=[base+min(i*STEP,KEEP+128-WINDOW) for i in range(COUNT)]
        live=max(0,stop*8-SPAN)
        assert live<=base<=target<base+128 and target+KEEP<=base+KEEP+128<=stop*8
        assert all(256<=a+WINDOW-b<WINDOW for a,b in zip(offsets,offsets[1:]))
        assert any(x<=anchor and x+WINDOW>=anchor+SIZE for x in offsets)
        interesting={0, 1, COUNT-2, COUNT-1, 332, 333, 334}
        wrapped=(base//SPAN)!=(offsets[-1]+WINDOW-1)//SPAN
        if wrapped:
            self.wraps+=1
        work=[(anchor,SIZE,-1)]
        if len(pieces(anchor,SIZE))>1:
            self.split+=1
        for i,x in enumerate(offsets):
            if len(pieces(x,WINDOW))>1:
                interesting.update((i-1,i,i+1))
        work.extend((offsets[i],WINDOW,i) for i in sorted(interesting) if 0<=i<COUNT)
        fits=True
        for logical, n, i in work:
            # Observe the original seek, even in cases where the local
            # transport must refuse a single transfer across that boundary.
            assert receive(q,slot,logical,n)==logical%SPAN
            self.tests+=1
            assembled=0
            for start,seek,skip,keep in pieces(logical,n):
                assert seek+n<=SPAN and 0<=skip<n and 0<keep<=n-skip
                assert logical+assembled==start+skip
                if start<live or start+n>stop*8:
                    fits=False
                elif logical!=start:
                    assert receive(q,slot,start,n)==seek
                    self.tests+=1
                assembled+=keep
            assert assembled==n
        self.strict+=not fits
        self.positions.append((slot,first,end,stop,anchor%SPAN,wrapped,fits))
        self.waves+=1

    def compare(self):
        exe=Path(__file__).resolve().parents[1]/'build/tests/full_analog'
        result=subprocess.run([exe,'--compare'],input=''.join(self.inputs),capture_output=True,
                              check=True,timeout=45,text=True)
        lines=result.stdout.splitlines()
        assert len(lines)==len(self.expected)
        for i,(got,wanted) in enumerate(zip(lines,self.expected)):
            assert got==wanted, (i,got[:144],wanted[:144])
        print('Full analog C++: matched',len(lines),'decisions,',
              sum(x!='reject' for x in lines)*689,'requests')

    def cases(self):
        ticks=SPAN//64
        pairs=[(160001, 160002), (ticks-128,ticks+127), (ticks+128,ticks+129),
               (ticks+160000,ticks+159999), (5120198,9732240),
               (ticks*3-169992,ticks*4-169994), (ticks*2+1,ticks*3+1),
               (ticks*7+1234,ticks*11+175922), (ticks*16+13001,ticks*64+128)]
        for index,(a,b) in enumerate(pairs):
            lo,hi = [(80,180),(60,200),(80,81)][index%3]
            for phase in (0,7,15):
                words=fixture(a,b,phase,FULL)
                before=self.waves
                out=replay(words,lo,hi,phase==0,FULL,self.run)
                assert self.waves==before+2
                for slot,row in enumerate(self.positions[-2:]):
                    _,first,_,stop,_,_,fits=row
                    start,ref,fine=[([x&((1<<61)-1) for x in words if x>>61==tag][slot]) for tag in (2,3,5)]
                    self.inputs.append(f'{lo} {hi} {start} {ref} {stop//8} {fine}\n')
                    if ref-start>16*SPAN//64 or not fits:
                        self.expected.append('reject')
                        continue
                    base=first//16*128
                    answer=[first]
                    requests=[(base+(FULL.pre-1024)*8,SIZE)]
                    requests.extend((base+min(i*STEP,KEEP+128-WINDOW),WINDOW) for i in range(COUNT))
                    for logical,size in requests:
                        parts=pieces(logical,size)
                        answer.extend([logical,len(parts)])
                        for _,seek,skip,keep in parts:
                            answer.extend([seek,skip,keep])
                    self.expected.append(' '.join(map(str,answer)))
                assert all(first==row[1]+FULL.pre-1024 and seek==row[4]
                           for (first,seek),row in zip(out,self.positions[-2:]))
        assert self.strict>0 and self.wraps>self.strict and self.split>0
        print('NI full-rate analog:',self.waves,'windows,',self.tests,'virtual seeks,',
              self.wraps,'wrapped records,',self.split,'split anchors,',
              self.strict,'rejected for incomplete guard,',len(pairs)*192,'fine timing cases')


if __name__=='__main__':
    if not __debug__ or not (len(sys.argv)==2 or (len(sys.argv)==3 and sys.argv[2]=='--check-cpp')):
        sys.exit('usage: python tools/trace_full_analog.py NI_LINUX_DIRECTORY [--check-cpp]')
    test=Check()
    test.cases()
    if len(sys.argv)==3:
        test.compare()


