"""Link the short-record mock bus to the NI preset replay, without PCI access."""
import argparse
import json
import struct
import subprocess
import sys
from hashlib import sha256
from pathlib import Path

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_calibration import validate

MODES={'normal':(1000,2000,5000,10000),'50mv':(50,),'small':(100,200,500),'wide':(20000,50000)}
BANDS=(20,175,300)


def rows(exe,mode,image):
    flag='--image' if mode=='normal' else '--'+mode
    return subprocess.run([exe,flag],input=image,capture_output=True,check=True,timeout=120).stdout.splitlines()


def selectors(opt,name,image,traces):
    expected={}
    numeric={}
    digests={}
    for mode,spans in MODES.items():
        for packet in rows(opt.planner,mode,image):
            mv,band,word,key,i,up,level,*codes=map(int,packet.split()[:16])
            assert mv in spans and band in BANDS and len(codes)==9
            assert 1<=key<=100 and (i,up)==((key-1)%2,int((key-1)%4<2))
            row=(mv,band)
            digest=digests.setdefault(row,sha256())
            digest.update(struct.pack('<QIIIi9I',word,key,i,up,level,*codes))
            triple=tuple(codes[:3])
            assert numeric.setdefault((row,i),triple)==triple
            if key>32:
                tag=(mv,band,key-32)
                assert tag not in expected
                expected[tag]=(i,up,level,*codes[4:])
        if traces:
            ni=traces[mode]['boards'][ord(name)-ord('A')]
            assert ni['card']==name
            assert ni['centered']==len(spans)*3*(16 if mode=='50mv' else 32)
            actual=ni['settings']
            assert [(x['rangeMV'],x['bandMHz']) for x in actual]==[(mv,b) for mv in spans for b in BANDS]
            checks=0
            count=0
            for x in actual:
                mv,band=x['rangeMV'],x['bandMHz']
                assert x['payloadSHA256']==digests[mv,band].hexdigest()
                n=4*(2*min(8,mv//125)+1)
                count+=n
                # 70 bus checks for a falling edge, one more for rising.
                serial=(16 if mv==50 else 32)+n
                assert x['kernelChecks']==(serial//2)*141
                checks+=x['kernelChecks']
            assert ni['kernelChecks']==checks and ni['full']==count

    return expected,numeric,digests


def board(opt,name,image,traces):
    expected,numeric,digests=selectors(opt,name,image,traces)
    def dac(i,code):
        return ((24+i)<<16)|code

    stream=sha256()
    seen=set()
    for packet in rows(opt.grid,'normal',image):
        mv,band,key,input_index,rising,millivolts,hi,lo,*bias=map(int,packet.split())
        tag=(mv,band,key)
        assert tag not in seen
        seen.add(tag)
        i,up,level,low,high,*reverse=expected[tag]
        assert (input_index,rising,millivolts)==(i,up,level)
        assert (hi,lo)==(dac(0,high<<4),dac(1,low<<4))
        zero,plus,minus=zip(*(numeric[((mv,band),j)] for j in range(2)))
        start,finish=(minus,plus) if up else (plus,minus)
        wanted=[dac(j,x) for j,x in enumerate(zero) if x!=32768]
        wanted+=[dac(j,x) for j,x in enumerate(start)]
        wanted+=[dac(j,finish[j]) for j in (1-i,i)]
        wanted+=[dac(i,x) for x in reverse]
        wanted+=[dac(i,x) for x in (start[i],finish[i])]
        wanted+=[dac(j,32768) for j,x in enumerate(finish) if x!=32768]
        assert wanted==bias,(name,tag,wanted,bias)
        stream.update(packet+b'\n')
    assert len(digests)==30 and seen==set(expected) and len(seen)==1392
    return dict(card=name,numericSHA256=sha256(image).hexdigest(),shortRequests=len(seen),
                serialSHA256=stream.hexdigest(),
                comparisons=[dict(rangeMV=mv,bandMHz=band,payloadSHA256=d.hexdigest())
                             for (mv,band),d in sorted(digests.items())])


def check(opt):
    traces={}
    if opt.traces:
        for mode in MODES:
            doc=json.loads((opt.traces/f'trace-{mode}.json').read_bytes())
            assert doc['session']==opt.session and doc['physicalInputsVerified'] is False
            assert doc['selector']==10 and len(doc['boards'])==2
            traces[mode]=doc
    reports=[]
    ids=set()
    for name in 'AB':
        table=json.loads((opt.archive/f'v{opt.session}-{name}-calibration.json').read_bytes())
        ids.add(table['registryID'])
        image=validate(table,name,table['registryID'],opt.session)
        reports.append(board(opt,name,image,traces))
    assert len(ids)==2 and reports[0]['numericSHA256']!=reports[1]['numericSHA256']
    out=dict(session=opt.session,boards=reports,shortRequests=2784,physicalInputsVerified=False,
             source='virtual',niReplay=bool(traces))
    if traces:
        checks=[b for item in traces.values() for b in item['boards']]
        assert sum(b['centered'] for b in checks)==1824 and sum(b['full'] for b in checks)==2784
        out.update(selector=10,kernelChecks=sum(b['kernelChecks'] for b in checks),
                   centeredControls=1824,
                   traceSHA256={m:sha256((opt.traces/f'trace-{m}.json').read_bytes()).hexdigest() for m in MODES})
    return out


if __name__=='__main__':
    if not __debug__:
        sys.exit('assertions required')
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--session',type=int,required=True)
    for name in ['archive','planner','grid','traces']:
        parser.add_argument('--'+name,type=Path,required=name!='traces')
    print(json.dumps(check(parser.parse_args()),sort_keys=True,indent=2))
