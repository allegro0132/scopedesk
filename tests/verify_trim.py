"""Cross-check native readbacks without NI, a Mac, or a live device."""
from pathlib import Path
from copy import deepcopy
import json
import sys
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_trim import verify, validate


def run(stem):
    table=json.loads(Path(str(stem)+'.table').read_bytes())
    report=json.loads(Path(str(stem)+'.json').read_bytes())
    ids=('A','0x123',table['version'])
    data=validate(table,*ids)
    assert data==stem.read_bytes()[128:]
    info,props=verify(report,data,*ids)
    assert props['TrimWrites']==254 and info['reads']==466 and info['mailboxReads']==14
    for n,core in enumerate(info['cores']):
        assert core['readback']==[480+n,500+n,520+n] and core['previous']==[512,513,514]
    invalid=0
    def reject(r):
        nonlocal invalid
        try:
            verify(r,data,*ids)
        except ValueError:
            invalid+=1
            return
        raise AssertionError('invalid ADC report accepted')
    for field,v in (('card','B'),('registryID','0x124'),('tableSHA256','0'*64),
                    ('meta',report['meta'][:-1]),('meta',report['meta']+[0]),('meta',None)):
        reject({**report,field:v})
    for i in range(16):
        for value in (-1,False,1<<64):
            modified=deepcopy(report)
            modified['meta'][i]=value
            reject(modified)
        for bit in range(64):
            if (i==4 and bit<32 or i==5 and 32<=bit<35 or 8<=i<=11 and bit<30 or
                    i>=12 and 32<=bit<36):
                continue
            modified=deepcopy(report)
            modified['meta'][i]^=1<<bit
            reject(modified)
    assert invalid==907
    print('Independent ADC readback: all four cores, 907 field, format and association changes rejected')


if __name__=='__main__':
    if not __debug__ or len(sys.argv)!=2:
        sys.exit('usage: python tests/verify_trim.py path/to/actualtrim.fixture')
    run(Path(sys.argv[1]))
