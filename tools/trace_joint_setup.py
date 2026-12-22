"""Compare the Mac virtual joint setup against NI-SCOPE 26.8 binaries.

Use a synthetic mode-4 image for both implementations. The NI expert creates
the range, compensation, offset, ADC, comparator and mode fields. Both
inputs' on/off, coupling, filter and impedance values and the trigger source,
direction and TDC use their native settings bindings. The NI kernel runs
entirely in virtual memory.
No EEPROM, device services, filesystem inputs from a digitizer or driver calls.
"""
from pathlib import Path
import json
import struct
import subprocess
import sys

from calibration_map import Key, HIGH_Z, DC, AC
from trace_adc_binding import Linked
from trace_input_binding import Inputs
from trace_selector_binding import Selector
from trace_adc_trim import cell, code
from trace_control_plan import mapping, synthetic, fp
from trace_trigger_binding import BoundTiming, Routing
from trace_edge_path import Analog
from trace_frontend import TOPAZ, attributes
from trace_frontend_binding import Bias, Cap
from trace_frontend_commit import adc_vector, serial


def image():
    data=synthetic()
    entries,_,edge=mapping()
    for key,pos in entries.items():
        if key.field==12:
            struct.pack_into('<f',data,pos,key.range_mv*(0.001035+pos%37/1e6))
    for (_,_,_,k),pos in edge.items():
        if k:
            struct.pack_into('<f',data,pos,2170+pos%127)
    for j in range(6):
        struct.pack_into('<I',data,692+4*j,0x7101+19*j)
    for f in (90,91,92):
        for i in range(4):
            struct.pack_into('<I',data,cell(f,i),code(f,i))
    struct.pack_into('<II',data,8040,184,77)
    return data


def cases():
    rows=json.loads((Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json').read_bytes())['rows']
    assert len(rows)==102
    # Pair each row with a dissimilar row. 37 and 102 are coprime.
    for i,row in enumerate(rows):
        pair=[row,rows[(i*37+53)%len(rows)]]
        request=[]
        for ch,r in enumerate(pair):
            ohm,span,limit,filt,ac=r[:5]
            off=(-1 if ch else 1)*min(span*.035,limit,.125)
            request.append((ohm,ac,filt,round(1000*span),off))
        for source in (0,1):
            for rising in (0,1):
                fraction=(-.5,-.2,.0,.135,.5)[(i+source*2+rising)%5]
                level=request[source][4]+fraction*pair[source][1]
                yield pair,request,source,rising,level


class Expert:
    def __init__(self,directory,data):
        self.entries,self.slope,self.edge=mapping()
        self.data=data
        blob=(directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
        self.tables=attributes(blob,TOPAZ)
        self.inputs=Inputs(blob)
        self.selector=Selector(blob)
        self.channels=[]
        for ch in range(2):
            b,c=Bias(blob),Cap(blob)
            b.connect()
            c.connect()
            b.select(ch)
            c.select(ch)
            ids=c.allocate(40)
            c.put(c.params+0x138,ids)
            for j,rid in enumerate(self.tables['rangeIDs']):
                c.put(ids+4*j,rid,4)
            self.channels.append((b,c))
        self.threshold=Routing(blob)
        self.threshold.routed()
        self.tdc=BoundTiming(blob)
        self.tdc.connect()
        self.adc=Linked(blob)
        self.adc.prepare()
        self.accessors=[]
        for i in range(4):
            self.adc.attach(i)
            self.accessors.append({k:self.adc.get(self.adc.obj+k) for k in (0x130,0x140,0x150,0x160)})

    def number(self,pos,fmt='<f'):
        return struct.unpack_from(fmt,self.data,pos)[0]

    def configure(self,ch,row,requested,source):
        b,c=self.channels[ch]
        z,ac,filt,mv,off=requested
        span=row[1]
        band=filt or (500 if z==50 else 300)
        coupling=AC if ac else DC
        m,r,zero=[self.entries[Key(k,ch,4,z,DC if z==HIGH_Z else coupling,band,mv)] for k in (11,12,13)]
        numbers={114:self.number(self.slope[2*ch,z,span]),11:self.number(m,'<I'),13:self.number(zero)}
        b.u.mem_write(b.inputs,b'\xcd'*0xe8)
        c.u.mem_write(c.inputs,b'\xcd'*0xe8)
        b.evaluate(ch,span,off,float(z),band*1e6,coupling,numbers)
        c.store_range(self.tables['rangesVpp'].index(span))
        bucket=2 if z==50 or span>=20 else int(span>=2)
        word=self.number(692+4*(3*ch+bucket),'<I')
        c.evaluate(ch,mv,z,False,False,False,word=word)
        out=bytearray(36)
        out[16:32]=self.inputs.evaluate(ch,z,ac,filt,1,source)
        assert struct.unpack_from('<4I',out,16)==(ac,z,row[6],1)
        for rec,offset in ((c,0),(c,8),(b,32)):
            out[offset:offset+4]=rec.u.mem_read(rec.inputs+0x74*ch+offset,4)
        return bytes(out),self.number(r),fp(b.writes[0x198])

    def controls(self,pair,request,source,rising,level):
        channels=[self.configure(i,pair[i],request[i],source) for i in range(2)]
        regs=self.adc
        regs.u.mem_write(regs.out,b'\xcd'*64)
        for i in range(4):
            for key,ptr in self.accessors[i].items():
                regs.put(regs.obj+key,ptr)
            regs.evaluate(i,(pair[0][1],pair[1][1]),0)
        t=self.threshold
        t.u.mem_write(t.settings,b'\xcd'*0x700)
        low,high=10469,10470
        def key(which,field):
            return self.edge[source,10280 if rising else 10171,which,field]
        levels={k:(self.number(key(k,0),'<I'),self.number(key(k,1))) for k in (low,high)}
        _,scale,actual=channels[source]
        t.evaluate(source,bool(rising),scale,actual,level,True,pair[source][1],request[source][4],levels)
        _,termination=t.route(str(source),rising)
        tdc=self.tdc.field(0x2773,self.number(8044,'<I'),self.number(8040,'<I'))
        assert t.u.mem_read(t.settings+0x3c0,4)==b'\xcd'*4
        t.u.mem_write(t.settings+0x3c0,tdc)
        trigger=bytes(t.u.mem_read(t.settings+0x3a8,36))
        selection=self.selector.select(None,[10045 if path[4] else 10050 for path in pair])
        assert selection==10
        return [c[0] for c in channels],bytes(regs.u.mem_read(regs.out,64)),trigger,termination,selection


def run_kernel(directory,controls,constructor):
    paths,adc,trigger,termination,selection=controls
    sim=Analog(directory)
    q=sim.q
    assert q.g(q.cli+4,4)==2 and q.g(q.cli+0x6c,4)==0
    if not constructor:
        q.p(q.cli+4,selection,4)
    for ch,data in enumerate(paths):
        q.u.mem_write(q.cfg+ch*0x74,data)
    adc_vector(q,adc)
    assert len(trigger)==36 and len(termination)==4
    q.u.mem_write(q.b+0x3a8,struct.pack('<21I',*sim.trigger))
    q.u.mem_write(q.b+0x3a8,trigger)
    q.u.mem_write(q.b+0x3ec,termination)
    q.defaults()
    return serial(q.section())


def decode(line,*,warm=False):
    n,us,*items=map(int,line.split())
    assert (0<=n<=25 if warm else 66<=n<=77) and len(items)==n*3
    out=[]
    for j in range(0,len(items),3):
        kind,cmd,val=items[j:j+3]
        if kind in (0,2,4):
            assert cmd==0
            out.append(({0:0x2024c,2:'us',4:0x20e0c}[kind],val))
        elif kind==1:
            out.append((cmd,val))
        elif kind==3:
            assert cmd==0x2031710 and val==0
            out.append((cmd,None))
        else:
            raise ValueError(kind)
    assert sum(y for x,y in out if x=='us')==us
    return out


def check(directory):
    data=image()
    exe=Path(__file__).resolve().parents[1]/'build/tests/tomic_setup'
    jobs=list(cases())
    request=''.join(' '.join(map(str,(*a,*b,i,r,v)))+'\n' for _,(a,b),i,r,v in jobs)
    plans={}
    for constructor,option in enumerate(('--compare','--constructor')):
        raw=subprocess.run([exe,option],input=bytes(data)+request.encode(),stdout=subprocess.PIPE,
                           check=True,timeout=30)
        lines=raw.stdout.splitlines()
        assert len(lines)==len(jobs)==408
        plans[constructor]=list(map(decode,lines))
    expert=Expert(directory,data)
    checks=0
    for j,(pair,request,source,rising,level) in enumerate(jobs):
        controls=expert.controls(pair,request,source,rising,level)
        for constructor in plans:
            result=run_kernel(directory,controls,constructor)
            wanted=plans[constructor][j]
            if result!=wanted:
                for pos in range(max(len(result),len(wanted))):
                    assert result[pos:pos+1]==wanted[pos:pos+1],(j,constructor,pos,result[pos:pos+1],wanted[pos:pos+1])
            checks+=len(result)
    print('Tomic joint commit:',len(jobs)*len(plans),'native plans match',checks,'virtual kernel steps')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_joint_setup.py NI_LINUX_DIRECTORY')
    check(Path(sys.argv[1]))
