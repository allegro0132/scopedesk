"""Link NI 26.8 comparator outputs to its kernel serial sequence offline.

Only the threshold pair and mode follow the native descriptor binding here.
The graph callbacks, coefficients, source, direction, clocks and other
front-end controls use synthetic inputs. No access to hardware or services.
"""
from pathlib import Path
import json
import struct
import sys

from trace_edge_levels import Levels
from trace_calibration import rip
from trace_frontend_commit import verify

class Attached(Levels):
    offsets={0x1c0:0x3a8,0x1c8:0x3ac,0x108:0x3b0}

    def bind(self):
        self.settings=self.allocate(0x700)
        self.graph=self.allocate(0x20000)
        self.root=self.allocate(0x9000)
        self.obj=self.root+0x6730
        self.put(self.obj+0xd8,self.params)
        # Keep the trigger dispatcher, tail call and pointer stores.
        # Other builders and dependency registration have no side effects here.
        for addr in (0x260a80,0x260b40,0x260e30,0x35a220,0x295150,0x29a080,0x367020,0x35a060,0x2461d0):
            self.hook(addr,lambda *_:self.ret())
        self.hook(0x345110,lambda u,*_:u.reg_write(rip,0x34505d))
        for addr in (0x2c60,0x3c60,0x41d8,0x40d8,0x16d60,0x17940,0x17c70,0x17a10,0x17d40,
                     0x16c98,0x19440,0x19120,0x19510,0x191e8,0x3b50,0x3fd8,0x3ec8,0x43d8,0x42d8,0x3598):
            self.put(self.graph+addr,self.access)
        self.call(0x344fa0,self.root,self.params,self.graph,self.params,self.settings,0,0,self.status)
        for key in self.offsets:
            self.storage(key)

    def proxy(self,u,addr,*args):
        if self.graph<=self.arg(0)<self.graph+0x20000:
            assert addr-0x600000 in (0x10,0x20)
            return self.ret(0)
        return super().proxy(u,addr,*args)

    def storage(self,pos):
        real=self.get(self.obj+pos)
        assert real==self.settings+self.offsets[pos],(hex(pos),hex(real))
        return real

def check(directory):
    q=Attached((directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes())
    q.bind()
    rows=json.loads((Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json').read_bytes())['rows']
    blank=b'\xcd'*0x700
    total=checks=0
    for ch in range(2):
        for rising in (False,True):
            for row in rows:
                z,span,limit,band,ac=row[:5]
                center=min(limit,span*.075)*(-1 if ch else 1)
                scale=span*(1.02+ch*.03+ac*.02+band*.0001)
                levels={10469:(1995+ch,2178.+ch),10470:(2017+ch,2305.+ch)}
                for fraction in (-.5,-.1,.0,.335,.5):
                    q.u.mem_write(q.settings,blank)
                    level=center+fraction*span
                    lo,hi=q.evaluate(ch,rising,scale,center,level,True,span,center,levels)
                    # Check all bytes, including the other trigger controls.
                    expected=struct.pack('<3I',lo,hi,2)
                    whole=bytes(q.u.mem_read(q.settings,len(blank)))
                    assert whole==blank[:0x3a8]+expected+blank[0x3b4:]
                    total+=1
                    if span==1. and not ac and not band:
                        checks+=verify(directory,[row]*2,ch,rising,thresholds=whole[0x3a8:0x3b4])
    assert total==2040
    print('Tomic comparator binding:',total,'triples,',checks,'serial checks on both inputs')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_edge_binding.py NI_LINUX_DIRECTORY')
    check(Path(sys.argv[1]))
