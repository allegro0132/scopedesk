"""Independently decode the two C++/Swift passes, including the truncated second one."""
from copy import deepcopy
from hashlib import sha256
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from uuid import uuid4

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_duo import encoded, receipt_path, repeat_bit, verify
from tools.verify_ring import HEADER


def test(root):
    first=verify(root/'pass1/AB.pxduo',fixture=True)
    pair=root/'pass2'
    second=verify(pair/'AB.pxduo',fixture=True)
    index=second['index']
    stops=[first['cards'][x]['stable'] for x in 'AB']
    assert 'continuation' not in first['index'] and first['index']['timing']['windowsPerCard']==1042
    assert index['continuation']==dict(round=2,previousStops=stops)
    assert index['stoppedEarly'] and index['timing']['windowsPerCard']==4
    assert [second['cards'][x]['retainedAtArm'] for x in 'AB']==[stops[0],0]
    assert all(second['cards'][x]['round']==2 and second['cards'][x]['stable']<stops[i]
               for i,x in enumerate('AB'))

    bad=0
    def reject(operation):
        nonlocal bad
        try:
            operation()
        except ValueError:
            bad+=1
        else:
            raise AssertionError('corrupted paired capture accepted')

    for card in 'AB':
        full=first['cards'][card]['fields']
        partial=second['cards'][card]['fields']
        for value in (0,1):
            assert repeat_bit(280,full,dict(RingDuoReady=value))==value
        assert repeat_bit(279,full,{}) is None
        assert repeat_bit(280,partial,dict(RingDuoReady=0))==0
        reject(lambda:repeat_bit(280,full,{}))
        reject(lambda:repeat_bit(280,partial,dict(RingDuoReady=1)))
        reject(lambda:repeat_bit(279,full,dict(RingDuoReady=0)))
        for value in (True, False, 1.0, '1', -1, 2):
            reject(lambda:repeat_bit(280,full,dict(RingDuoReady=value)))
        for update in [dict(RingClosed=4),dict(RingStart=1),dict(RingFrontKey=2000),dict(RingDuo=0)]:
            reject(lambda:repeat_bit(280,dict(full,**update),dict(RingDuoReady=1)))
    version=index['probeVersion']
    token=str(uuid4()).upper()
    expected=Path('/offline/Library/Application Support/ScopeDesk/SD200')/token/'AB.pxduo'
    receipt=dict(applicationVersion=version,transport='inProcess',action='duo-next',card='AB',
                 sessionID=token,file=str(expected),sections=['A','B'],pagesPerSection=1,index=index)
    assert receipt_path(receipt,version,False)==expected
    for update in [dict(action='duo-front'),dict(action='duo'),dict(pagesPerSection=2),dict(card='A')]:
        reject(lambda:receipt_path(dict(receipt,**update),version,False))
    old=dict(receipt,applicationVersion=278)
    reject(lambda:receipt_path(old,278,False))

    with TemporaryDirectory(dir=root) as tmp:
        folder=Path(tmp)
        dest=folder/'AB.pxduo'
        for name in ['A.pxstream','B.pxstream']:
            (folder/name).write_bytes((pair/name).read_bytes())
        def invalid(m):
            dest.write_bytes(encoded(m))
            reject(lambda:verify(dest,fixture=True))
        def case(overrides):
            m=deepcopy(index)
            m['continuation'].update(overrides)
            invalid(m)
        for turn in [1,3,5,True,'2',2.0]:
            case(dict(round=turn))
        for values in [[],stops[:1],stops+[0],[0,0],[stops[0]+64,stops[1]]]:
            case(dict(previousStops=values))
        invalid({k:v for k,v in index.items() if k!='continuation'})

        # Rebuild both the header and the outer digest. A bad member
        # must fail the protocol even if all checksums were recomputed.
        for i,name in enumerate('AB'):
            path=folder/(name+'.pxstream')
            buf=path.read_bytes()
            orig=json.loads(buf[48:HEADER].rstrip(b'\0'))
            for field,j,value in [('summary',10,0x401),('summary',10,(64<<32)|0x401),
                                  ('summary',10,(stops[i]<<32)|0x404),
                                  ('summary',10,(stops[i]<<32)|0x301),
                                  ('summary',10,(stops[i]<<32)|0x402),
                                  ('trace',14,stops[i]+64),('trace',15,2),
                                  ('registryID',None,('0x722','0x721')[i]),
                                  ('probeVersion',None,278)]:
                r=deepcopy(orig)
                if j is None:r[field]=value
                else:r[field][j]=value
                raw=encoded(r)
                header=buf[:8]+len(raw).to_bytes(8,'little')+sha256(raw).digest()+raw
                assert len(header)<=HEADER
                path.write_bytes(header.ljust(HEADER,b'\0')+buf[HEADER:])
                edited=deepcopy(index)
                edited['reportSHA256'][i]=sha256(raw).hexdigest()
                invalid(edited)
            path.write_bytes(buf)
        dest.write_bytes(encoded(index))
        assert verify(dest,fixture=True)==second
    print('Independent 20 s and stopped second pair, two cursor variants,',bad,'invalid recordings refused')


if __name__=='__main__':
    test(Path(sys.argv[1]))
