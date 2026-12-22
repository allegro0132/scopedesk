"""Recompute simulated 4, 8 and 16 step receipts with both real numeric tables."""
from pathlib import Path
import argparse
import json
import struct
import subprocess
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_burst import validate_metadata, decode
from tools.verify_calibration import validate
from tools.verify_analog import SUPPORTED_PRESET_VERSION


def check(executable, source, card, version):
    report=json.loads(source.read_bytes())
    data=validate(report, card, report['registryID'], version)
    result=subprocess.run([executable],input=data,stdout=subprocess.PIPE,check=True)
    cursor=0
    for depth in (4,8,16):
        stride=58+17*depth
        end=cursor+68*stride*8
        rows=result.stdout[cursor:end]
        assert len(rows)==68*stride*8
        cursor=end
        seen={}
        denied=0
        name=dict(card=card,version=SUPPORTED_PRESET_VERSION,registryID='0x1c8')
        for key, words in enumerate(struct.iter_unpack(f'<{stride}Q',rows),1):
            src=dict(table=name,receipt=list(words))
            p, events, starts=validate_metadata(src,dict(physicalReads=691*depth),data,dict(rangeMV=1000,filterMHz=20))
            assert len(starts)==len(events[3])==depth and p['fields']['InputKey']==key
            pair=(words[3]&65535,(words[3]>>16)&65535)
            assert 0<pair[0]<pair[1]<4096
            role=(key-1)%4
            if role in seen:
                assert all(new>old for new,old in zip(pair,seen[role]))
            seen[role]=pair
            for index,mask in [(2,4),(2,1<<32),(3,1),(3,65536),(3,1<<32),(14,1),(15,1)]:
                damaged=list(words[:16])
                damaged[index]^=mask
                try:
                    decode(damaged,data,card,'0x1c8',name['version'],691*depth)
                except ValueError:
                    denied+=1
                else:
                    raise AssertionError((card,key,index,mask))
        print(card,depth,'segments, 68 simulated comparator choices,',68*depth,'references,',denied,'invalid headers rejected')
    assert cursor==len(result.stdout)


if __name__=='__main__':
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument('executable',type=Path)
    ap.add_argument('root',type=Path)
    ap.add_argument('--version',type=int,required=True)
    a=ap.parse_args()
    for card in 'AB':
        check(a.executable.resolve(),a.root/f'v{a.version}-{card}-calibration.json',card,a.version)
