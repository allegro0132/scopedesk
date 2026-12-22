"""Exercise the independent SD200J01 verifier without a driver or NI runtime."""
from copy import deepcopy
from hashlib import sha256
from io import BytesIO
from pathlib import Path
import struct
import sys
from uuid import uuid4

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_paired import (verify, header, canonical, validate_header, receipt_path,
                                 registry, SIZE, HEADER, PAGE)
from tools.verify_full_analog import FRAME


def run(path):
    raw=path.read_bytes()
    assert len(raw)==SIZE
    records=[]
    ok=verify(BytesIO(raw),True,retain=records)
    assert ok['fixture'] and ok['sharedTrigger'] and not ok['relativeDelayVerified']
    assert len(records)==4 and all(len(x)==8*2639936 for x in records)
    assert ok['spacingTicks'][0]==ok['spacingTicks'][1]>0
    assert ok['eventMasterUS'][0]>0 and ok['eventMasterUS'][1]>0
    for i,report in enumerate(ok['summaries']):
        assert [sha256(v).hexdigest() for v in records[2*i:2*i+2]]==report['dataSHA256']
        preset=(500+32768,100+16384)[i]
        assert ok['frontPresets'][i]==preset
        fields=registry(i,report['physicalReads'],ok['triggerChoice'],preset,ok['version'])
        assert fields['JointPreset']==preset
        assert fields['JointChoice']==(0 if i else 52)
        assert report.get('triggerChoice')==(None if i else 52)
        assert fields['JointReady']==1 and fields['JointSource']==int(i==0)
    assert ok['triggerInput']=='A1' and ok['rising'] is False and ok['levelMV']==20
    del records
    doc=header(raw[:HEADER])
    rejected=0

    def reject(fn,*args):
        nonlocal rejected
        try:
            fn(*args)
        except (ValueError,TypeError,KeyError,IndexError,OverflowError,struct.error,AssertionError):
            rejected+=1
        else:
            raise AssertionError('paired record accepted after corruption '+str(rejected))

    for i in (0,1):
        for slot in (0,1,2):
            preset=50+(slot<<14)
            assert registry(i,1378,33,preset,130)['JointPreset']==preset
            for version in (None,126,127,128,129):
                reject(registry,i,1378,33,preset,version)
            reject(registry,i,1378,33,preset+(1<<16),130)
            reject(registry,i,1378,33,1000,126)
    reject(verify,BytesIO(raw))
    reject(header,b'SD200F01'+raw[8:HEADER])
    reject(header,raw[:HEADER-1]+b'\x01')
    reject(header,raw[:16]+bytes(32)+raw[48:HEADER])
    reject(header,raw[:8]+struct.pack('<Q',HEADER)+raw[16:HEADER])
    for name in 'ab':
        for index in [*range(16),*range(16,32),32,33,36,37,38,42,43,44,45,46,47,
                      48,49,51,52,53,54,55,56,57,58,62,63,64,65,66,70,71,
                      74,75,76,77,78,79,80,81,85,90,92,93,94,95,96,97,100,101,102,
                      107,108,109,110,111,112,116,118,119,120,124,125,126,127,
                      *range(128,144)]:
            other=deepcopy(doc)
            other['source'][name]['words'][index]=2**64-1
            try:
                reject(validate_header,other,True)
            except AssertionError:
                raise AssertionError('unexpected acceptance of '+name+'['+str(index)+']')
        for field in ['front','table']:
            other=deepcopy(doc)
            other['source'][name][field]['registryID']='0xdeadbeef'
            reject(validate_header,other,True)
    # Coherent but wrong profile, stale calibration and handoff times.
    y=doc['source']['b']['words']
    x=doc['source']['a']['words']
    for index,value in [(80,(y[80]&~65535)+500+32768),(81,y[81]+1),(81,y[81]+(1<<32)),
                        (82,y[82]^1),(83,y[83]+2),(84,y[84]&0xffffffff),(85,y[85]&~0xffffffff),
                        (86,y[86]-1),(87,y[87]^2),(88,y[89]),(89,x[17]+1),(90,x[17]-1),
                        (91,y[28]-1),(92,x[25]-1),(93,y[92]),(94,y[94]>>32),(95,y[95]^0x40000000)]:
        other=deepcopy(doc)
        other['source']['b']['words'][index]=value
        reject(validate_header,other,True)
    other=deepcopy(doc)
    other['source']['b']['words'][80:96]=[0]*16
    reject(validate_header,other,True)
    for field in ('table','front'):
        other=deepcopy(doc)
        other['source']['b'][field]=deepcopy(doc['source']['a'][field])
        other['source']['b'][field]['registryID']=doc['source']['b'][field]['registryID']
        reject(validate_header,other,True)
    bad=deepcopy(doc)
    bad['source']['b']['words'][133]+=8
    bad['source']['b']['words'][134]+=8
    reject(validate_header,bad,True)
    for field in ['front','table','words']:
        other=deepcopy(doc)
        other['source']['a'][field]=other['source']['b'][field]
        reject(validate_header,other,True)
    for card in range(2):
        for relative in (0,16,80,88,96,128,128+FRAME+320,PAGE*53,PAGE*105+PAGE-1):
            offset=HEADER+106*card*PAGE+relative
            item=BytesIO(raw)
            item.seek(offset)
            item.write(bytes([raw[offset]^1]))
            item.seek(0)
            reject(verify,item,True)
    bad=deepcopy(doc)
    bad['summaries'][1]['dataSHA256'][1]='0'*64
    blob=canonical(bad)
    rebuilt=(raw[:8]+struct.pack('<Q',len(blob))+sha256(blob).digest()+blob).ljust(HEADER,b'\0')
    item=BytesIO(raw)
    item.write(rebuilt)
    item.seek(0)
    reject(verify,item,True)
    reject(verify,BytesIO(raw[:-1]),True)
    reject(verify,BytesIO(raw+b'\0'),True)

    version=ok['version']
    token=str(uuid4()).upper()
    file='/Users/user/Library/Application Support/ScopeDesk/SD200/'+token+'/AB.pxjoint'
    hashes=ok['tableSHA256']
    receipt=dict(applicationVersion=version,transport='inProcess',action='joint',card='AB',
                 sessionID=token,file=file,sections=['AB1','AB2'],pagesPerSection=22,
                 referencePage=11,groupsPerSection=2639936,tableSHA256=hashes[0],
                 receiverTableSHA256=hashes[1],triggerChoice=52,intervalDeltaTicks=0)
    assert receipt_path(receipt,version,hashes)==Path(file)
    reject(receipt_path,dict(receipt,applicationVersion=119),119,hashes)
    assert receipt_path(dict(receipt,applicationVersion=119,triggerChoice=33),119,hashes)==Path(file)
    for k in receipt:
        reject(receipt_path,{key:value for key,value in receipt.items() if key!=k},version,hashes)
    for key,value in [('card','B'),('action','full-a'),('sessionID',token.lower()),
                      ('file',file.replace('AB.pxjoint','A.pxfast')),('transport','cli'),
                      ('intervalDeltaTicks',True),('intervalDeltaTicks',-2),('triggerChoice',False),('triggerChoice',0),('triggerChoice',69),('triggerChoice',52.)]:
        reject(receipt_path,dict(receipt,**{key:value}),version,hashes)
    print('Joint verifier: four bit-exact records,',rejected,'negative checks passed')


if __name__=='__main__':
    if not __debug__:
        sys.exit('enable assertions')
    run(Path(sys.argv[1]))
