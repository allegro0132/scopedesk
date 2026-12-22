"""NI 26.8 kernel commit of two enabled 5160 inputs plus analog reference.

The actual k7651/k7698 path runs in virtual memory. Settings and calibration
words are synthetic. The expert-to-kernel bridge is constructed explicitly.
Clock alignment and P2P retain trace_capture.Board's mocks. The original
kernel handles calibration source selection, input coordination, ADC commit
and analog comparator. No registers are read from a physical device.
"""
import json
from pathlib import Path
import struct
import sys

from trace_adc_trim import code
from trace_edge_path import Analog
from trace_frontend import mirror


def input_vector(q, channel, row, codes=None):
    z,span,offset,filt,ac,rid,bw,wire,latch,timer=row
    fifty=z==50
    assert z in (50,1000000) and span>0 and (offset>0 or fifty and span==5)
    assert timer in ((2650,) if fifty else (600,650,6650))
    assert bw=={0:19 if fifty else 18,20:6,175:15}[filt]
    assert latch==2*(1-ac)+int(fifty and span>=2)
    assert wire.bit_length()<=37
    bias=0x8107+channel
    vcap=0x7710+channel*8+(2 if fifty else int(span>=2)+int(span>=20))
    if codes is not None:
        # The archived cards change both DACs on this path. Refuse
        # other timings here rather than inventing missing writes.
        bias,vcap=codes
        assert span in ((.05,.1,.2,.5,1,2,5) if fifty else (.05,.1,.2,.5,1,2,5,10,20,50))
        assert 0<=bias<=65535 and bias!=0x8000 and 0<vcap<=65535
    base=q.cfg+channel*0x74
    for j,v in enumerate((rid,0,vcap,0,ac,z,bw,1,bias)):
        q.p(base+4*j,v,4)
    assert q.g(base+0x24,4)==0
    return bias,vcap,wire,latch,42650 if fifty else (40600 if span==50 else 40650),fifty


def adc_vector(q, packed=None):
    desc=q.b+0x4f0
    data=q.alloc(64)
    for i in range(3):
        q.p(desc+8*i,data+(64 if i else 0))
    if packed is not None:
        assert type(packed) is bytes and len(packed)==64
        q.u.mem_write(data,packed)
    else:
        for adc in range(4):
            q.u.mem_write(data+16*adc,struct.pack('<4I',code(92,adc),code(91,adc),code(90,adc),7))
    return data


def serial(ops):
    result=[]
    high=low=None
    for k,x,y in ops:
        if k=='T':
            assert y==2
            result.append(('us',x))
        elif k=='W':
            if x in (0x2024c,0x20e0c):
                result.append((x,y))
            if x==0x20e5c:
                assert low is None
                low=y
            if x==0x20e60:
                assert high is None
                high=y
            if x==0x20e54:
                if y==0x02031710:
                    assert low is None and high is None
                    result.append((y,None))
                else:
                    assert low is not None and bool(high)==(y&0xffff==0x2410)
                    result.append((y,((high or 0)<<32)|low))
                high=low=None
    assert high is None and low is None
    return result


def selection(selector):
    """Virtual constructor variants. Names of the electrical routes are unknown."""
    cmd=0x2520701
    reg=0x2024c
    if selector in (0,1,2,8,10):
        temp=0xe0 if selector==1 else 0x20 if selector==2 else 0xa0
        upper=temp|0x80
        start=[(reg,16)]+[(cmd,temp),('us',10000)]*2
    else:
        upper=0x80
        mode={7:1,20:2,21:0}[selector]
        lead=[] if mode else [(cmd,upper)]
        start=(lead+[(reg,mode),(cmd,upper),('us',10000)])*2
    return start+[(cmd,upper),('us',500)],upper


def verify(directory, rows, source, rising, packed=None, *, route=2, flag=0, thresholds=None,
           trace=None, input_codes=None):
    sim=Analog(directory)
    q=sim.q
    selector=q.m+0x1150
    ctrl=q.g(selector+16)
    # Verify the initial values before varying the synthetic route.
    # No route is assumed to correspond to the external inputs.
    assert q.g(q.cli+4,4)==2 and q.g(q.cli+0x6c,4)==0
    assert q.g(ctrl+0x2a8,1)==0x80 and q.g(selector+0x20,4)==1
    assert q.g(q.g(q.m)+0x190)==q.syms['nihsdrk0007629']
    assert flag in (0,1)
    q.p(q.cli+4,route,4)
    q.p(q.cli+0x6c,flag,4)
    assert input_codes is None or len(input_codes)==len(rows)==2
    inputs=[input_vector(q,ch,row,None if input_codes is None else input_codes[ch])
            for ch,row in enumerate(rows)]
    desc=adc_vector(q,packed)
    low,high=1885+source,2195+int(rising)
    if thresholds is None:
        thresholds=struct.pack('<3I',low,high,2)
    assert type(thresholds) is bytes and len(thresholds)==12
    low,high,mode=struct.unpack('<3I',thresholds)
    assert low<=4095 and high<=4095 and mode==2
    q.u.mem_write(q.b+0x3a8,thresholds)
    for i,v in enumerate([int(rising),2,source,1,1,1]+sim.trigger[9:]):
        q.p(q.b+0x3b4+4*i,v,4)
    q.defaults()
    result=serial(q.section())

    # Only the default 2 among the tested modes clears bit 7 transiently.
    # k3626 updates bits 0/1 and preserves the selected route.
    wanted,upper=selection(route)
    latch=0
    for ch,(bias,cap,word,bits,timer,fifty) in enumerate(inputs):
        latch|=bits<<(2*ch)
        base=0x180000+(ch<<16)
        command=0xf422410+(ch<<18)
        wanted.extend([(0x65a1701,base|bias),(0x60e1701,base|cap),
                       (command,word|(1<<24) if fifty else word),(0x25e0701,latch),('us',timer)])
        if fifty:
            assert not word&(1<<24)
            wanted.extend([(command,word),(0x25e0701,latch),('us',1000)])
    assert q.g(ctrl+0x2c0,1)==latch
    if route==8:
        wanted.extend([(0x2021710,0x850001),(0x2021710,0x811180),
                       (0x2020f10,0),(0x2031710,None),
                       (0x2021710,0x811180),(0x2021710,0x850000)])
    for adc in range(4):
        writes=[0x8f0001+adc,0x930007,0xa20000+code(91,adc),0xa00000+code(90,adc),
                0xa40000+code(92,adc),0x9000a8]
        wanted.extend((0x2021710,x) for x in writes)
        wanted.extend([(0x2020f10,17),(0x2031710,None)]*2)
        wanted.append((0x2021710,0x900000))
    assert q.u.mem_read(q.g(q.m+0x710+0x28),64)==q.u.mem_read(desc,64)
    wanted.extend([('us',500),(0x2520701,upper+1+source)])
    assert q.g(ctrl+0x2a8,1)==upper+1+source
    for slot,wire in enumerate([inputs[0][2],inputs[1][2],0x4111fd6dd]):
        expected=wire|((2 if slot==source else 1)<<32)
        wanted.append((0xf422410+(slot<<18),expected))
        assert mirror(q.g(ctrl+0x218+slot*0x28))==expected
    if rising:
        wanted.append((0x20e0c,0x20002c))
    wanted.extend([(0x6561701,0x180000+(high<<4)),(0x6561701,0x190000+(low<<4)),
                   ('us',500),('us',500)])
    if result!=wanted:
        for j in range(max(len(result),len(wanted))):
            assert result[j:j+1]==wanted[j:j+1],(route,flag,source,rising,rows,j,result[j:j+2],wanted[j:j+2])
    if trace is not None:
        trace.extend(result)
    return len(result)


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tools/trace_frontend_commit.py NI_LINUX_DIRECTORY')
    catalog=Path(__file__).resolve().parents[1]/'tests/tomic-frontend.json'
    rows=json.loads(catalog.read_bytes())['rows']
    high=[r for r in rows if r[0]==1000000]
    low=[r for r in rows if r[0]==50]
    assert (len(high),len(low))==(60,42)
    cases=steps=0
    for row,other in (list(zip(high,reversed(high)))+list(zip(low,reversed(low)))+
                      list(zip(low,high))+list(zip(high,low))):
        pair=[row,other]
        for source in (0,1):
            for rising in (False,True):
                steps+=verify(Path(sys.argv[1]),pair,source,rising)
                cases+=1
    print("NI kernel input and analog trigger commit:",cases,"two-input cases,",steps,"checks")


