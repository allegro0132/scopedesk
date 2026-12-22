"""Cross-check the DriverKit, Swift and Python views of one PXI start."""
from copy import deepcopy
import json
from pathlib import Path
import struct
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_launch import check_pair,decode,order,published,verify

blob=Path(sys.argv[1]).read_bytes()
pairs=json.loads(Path(sys.argv[2]).read_bytes())
assert len(blob)==1536 and len(pairs)==2
ids=['0x1c8','0x1c9']
bad=0


def reject(f,*args,**kw):
    global bad
    try:
        f(*args,**kw)
    except (KeyError,ValueError,TypeError):
        bad+=1
    else:
        raise AssertionError((f.__name__,bad))


for j,pair in enumerate(pairs):
    version=(pair['cards'][0]['words'][0]&0xffffffff)-0x51600000+5
    info=verify(pair,ids=ids,version=version)
    assert not info['phaseVerified'] and info['waveformBytes']==0
    assert [r['pulseCount'] for r in info['cards']]==[1,0]
    old={k:dict(PCICommand=0,ProbeVersion=version,CalReady=1,CalRestored=1,CalMatched=63,Recheck=2)
         for k in 'AB'}
    desk=dict(applicationVersion=version,installedHost=True,ready=True,transport='inProcess',
              tables=2,adjusted=0,reports=0,edgeWindows=0,frontResponses=[],screening=[dict(card=k) for k in 'AB'],
              endpoints=[dict(port=i+2,registryID=k,version=version) for i,k in enumerate(ids)])
    after=dict(desk,startCheck=pair)
    registry,summary=check_pair(desk,old,pair,pair,after,ids,version)
    assert summary==info
    reject(check_pair,desk,old,pair,pairs[1-j],after,ids,version)
    reject(check_pair,desk,old,pair,pair,desk,ids,version)
    reject(check_pair,desk,registry,pair,pair,after,ids,version)
    reject(check_pair,desk,old,pair,pair,after,ids[::-1],version)
    reject(verify,pair,version=version-1)
    reject(verify,pair,ids=ids[::-1])
    for key in pair:
        item=deepcopy(pair)
        del item[key]
        reject(verify,item)
    for key in ('phaseVerified','waveformBytes','pulseWritesUS','waitAfterBArmUS'):
        item=deepcopy(pair)
        item[key]+=1
        reject(verify,item)
    for i,name in enumerate('AB'):
        r=pair['cards'][i]
        words=list(struct.unpack_from('<48Q',blob,(2*j+i)*384))
        assert r==decode(words,name,ids[i],version)
        fields=published(r)
        assert len(fields)==27 and registry[name]==dict(old[name],**fields)
        assert fields['LaunchSource']==fields['LaunchDisabled']==fields['LaunchPulsed']==1-i
        assert fields['LaunchAfterSetup']==(0x4000 if j else 0x3c076)
        assert fields['LaunchConfirm']==fields['LaunchSelected']
        for bit in range(32,64):
            wrong=words.copy()
            wrong[46]^=1<<bit
            reject(decode,wrong,name,ids[i],version)
        prior=words.copy()
        prior[0]=prior[32]=prior[0]&~0xffffffff | 0x516000eb
        prior[46]=0x5160b443<<32 | fields['LaunchAfterSetup']
        if i==j==0:
            assert fields['LaunchConfirm']==0x2003
            reject(decode,prior,name,ids[i],240)
            prior[24]=3<<32 | 2
        assert 'LaunchConfirm' not in published(decode(prior,name,ids[i],240))
        prior[0]=prior[32]=prior[0]&~0xffffffff | 0x516000e3
        reject(decode,prior,name,ids[i],232)
        prior[46]=0
        assert 'LaunchAfterSetup' not in published(decode(prior,name,ids[i],232))
        assert fields['LaunchPins']==127 and fields['LaunchQuiet']==fields['LaunchProgress']==3
        assert fields['LaunchGates']==(5 if i==0 else 3) and fields['LaunchRaw']==32768
        for key in r:
            item=deepcopy(pair)
            del item['cards'][i][key]
            reject(verify,item)
        for k in range(48):
            for value in (-1,None,True,1.0,1<<64,(1<<64)-1):
                v=words.copy()
                v[k]=value
                reject(decode,v,name,ids[i],version)
        for k in (0,1,21,22,23,28,29,32,33,34,36,37,38,39,40,41,42,43,44,45,46,47):
            for bit in (0,11,23,31,32,46,52,57,63):
                item=deepcopy(pair)
                item['cards'][i]['words'][k]^=1<<bit
                # The high half of word 34 measures elapsed time and has
                # no duplicate within the receipt. Compare the separate cache.
                if k==34 and bit>=32:
                    reject(check_pair,desk,old,item,pair,after,ids,version)
                else:
                    reject(verify,item,version=version)
        for stale in ('Launch','Tick','Input','Analog','Burst','Trim','Manual','Ring','Joint'):
            item=deepcopy(old)
            item[name][stale+'Ready']=0
            reject(check_pair,desk,item,pair,pair,after,ids,version)
        for code in ('PCICommand','CalReady','CalRestored','CalMatched','Recheck'):
            item=deepcopy(old)
            item[name][code]+=1
            reject(check_pair,desk,item,pair,pair,after,ids,version)
    a,b=[r['words'] for r in pair['cards']]
    for left,right in ((3,2),(4,3),(5,4),(6,5),(9,6),(10,7)):
        moved=a.copy()
        moved[left]=b[right]+(-1 if left%2 else 1)
        reject(order,moved,b)
    for distance in (-20000,20000):
        moved=b.copy()
        for index in (2,3,4,5,6,7,12,13,30,31):
            moved[index]+=distance
        assert decode(moved,'B',ids[1],version)
        reject(order,a,moved)
    reject(verify,dict(pair,cards=pair['cards'][::-1]))
print('Paired start replay:',len(pairs),'joint checks,',bad,'rejections')
