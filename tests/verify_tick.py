"""Read the C++ fixture and Swift receipt separately, then mutate each section."""
from copy import deepcopy
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_tick import decode, verify

binary=Path(sys.argv[1]).read_bytes()
reports=json.loads(Path(sys.argv[2]).read_bytes())
assert len(binary)==3072 and len(reports)==6
bad=0


def reject(op,*args,**kwargs):
    global bad
    try:
        op(*args,**kwargs)
    except (ValueError,TypeError,KeyError):
        bad+=1
    else:
        raise AssertionError((bad,args))


for index,r in enumerate(reports):
    n=index%3
    node=36 if index<3 else 51
    assert r['receiver']==('TestTone' if node==51 else 'FrequencyOut')
    item=verify(r,name='A',rid='0x1c8')
    words=list(struct.unpack_from('<64Q',binary,index*512))
    if n<2:
        assert not any(words[16:])
        words=words[:16]
    assert r['words']==words and item['records']==n
    version=(words[0]&0xffffffff)-0x51600000+5
    assert item.get('spacingTicks')==(468750 if n==2 else None)
    assert words[2]==3<<32|2 and words[3]&0xffffffff==0 and words[15]==1<<32|0x20004|node<<24
    for cmd in (0,1,2,0x10130,0x10133,0x3c076,0x3c077):
        alt=words[:]
        alt[2]=cmd<<32|2
        reject(decode,alt,'A','0x1c8',version)
    archived=words[:]
    archived[0]=archived[0]&~0xffffffff|0x5160006e
    archived[15]=1<<32|4
    reject(decode,archived,'A','0x1c8',115)
    archived[2]=0x3c077<<32|2
    if node==36:
        assert decode(archived,'A','0x1c8',115)['records']==n
    else:
        reject(decode,archived,'A','0x1c8',115)
    mixed=words[:]
    mixed[15]=reports[(index+3)%6]['words'][15]
    reject(decode,mixed,'A','0x1c8',version)
    other=deepcopy(r)
    other['receiver']=reports[(index+3)%6]['receiver']
    reject(verify,other)
    for kw in (dict(name='B'),dict(rid='0x1c9'),dict(version=version-1)):
        reject(verify,r,**kw)
    for field in list(r):
        alt=deepcopy(r)
        del alt[field]
        reject(verify,alt)
    for j in range(len(words)):
        w=words[:]
        w[j]=(1<<64)-1
        reject(decode,w,'A','0x1c8',version)
        for bit in (0,7,15,31,32,47,60,61,62,63):
            d=deepcopy(r)
            d['words'][j]^=1<<bit
            # Identity and plausible timings are independent observations.
            if j in (0,1,15) or j==11 and n==2 or j in (4,5,6) and bit>=32 or j in (49,50,53,54,63):
                reject(verify,d,version=version)
    if n==2:
        for j in range(2):
            for field in list(r['segments'][j]):
                d=deepcopy(r)
                d['segments'][j][field]=0
                reject(verify,d)
        for j,value in ((61,words[62]),(62,words[61]+1),(52,610001),(48,580000),(51,512),(55,1)):
            w=words[:]
            if j<56:
                value|=w[j]&0xe000000000000000
            w[j]=value
            reject(decode,w,'A','0x1c8',version)
    else:
        reject(decode,words+[0]*48,'A','0x1c8',version)
print('Tick replay: six independent decodes and',bad,'rejections')

# Exercise the binding transitions using an in-memory two-endpoint harness.
# This never creates or modifies evidence under a hardware session prefix.
from unittest.mock import patch
from tools import verify_tick as audit

class Session:
    def __init__(self,aindex=0,bindex=2):
        self.ids=['0x1c8','0x1c9']
        self.last={k:dict(CalReady=1,Recheck=2) for k in 'AB'}
        start=dict(applicationVersion=version,transport='inProcess',installedHost=True,ready=True,
                   tables=2,adjusted=0,reports=0,edgeWindows=0,frontResponses=[],
                   screening=[dict(card=k) for k in 'AB'],
                   endpoints=[dict(port=i+2,registryID=k,version=version) for i,k in enumerate(self.ids)])
        a=deepcopy(reports[aindex])
        w=reports[bindex]['words'][:]
        w[1]+=1
        b=decode(w,'B',self.ids[1],version)
        self.data={'A-tick':a,'B-tick':b,'desk-tick-before':start,'desk-tick':dict(start,tickChecks=[a,b])}
        self.status={}
        for k,r in zip('AB',(a,b)):
            self.data[k+'-tick-cache']=deepcopy(r)
            fields=audit.published(r)
            assert len(fields)==35 and fields['TickRouteChecks']==2 and fields['TickActive']==3
            self.status[k]=dict(self.last[k],**fields)

    def run(self):
        return dict(independentSnapshots=0)

    def read(self,key):
        return self.data[key]

    def snapshot(self,phase,changed,aligned):
        assert phase=='tick-'+changed.lower() and aligned
        self.last[changed]=self.status[changed]


def simulated(session,phase='live'):
    with patch.object(audit,'NativePair',return_value=session),patch.object(audit,'inspect_pair'), \
         patch.object(audit,'final_checks',side_effect=lambda _,r:r):
        return audit.verify_binding(Path('.'),version,phase)


assert simulated(Session(3,5))['internalReference']['B']['receiver']=='TestTone'
reject(simulated,Session(0,5))
reject(simulated,Session(3,2))
assert simulated(Session(),'tick-a')['independentSnapshots']==1
assert simulated(Session(),'tick-b')['independentSnapshots']==2
assert simulated(Session())['internalReference']['B']['spacingTicks']==468750
for k in 'AB':
    for field in Session().status[k]:
        s=Session()
        del s.status[k][field]
        reject(simulated,s)
    s=Session()
    s.data[k+'-tick-cache']['activeUS']+=1
    reject(simulated,s)
    s=Session()
    s.last[k]['TrimReady']=1
    reject(simulated,s)
for key in ('desk-tick','desk-tick-before'):
    s=Session()
    s.data[key]['adjusted']=1
    reject(simulated,s)
print('Tick binding: two immutable caches, independent state and',bad,'total rejection checks')
