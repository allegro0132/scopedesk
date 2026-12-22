"""Compare an archived analog source with an explicitly synthetic PXI receiver."""
from base64 import b64decode
import argparse
import json
from pathlib import Path
import struct
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_full_analog import HEADER, COUNT, PRE, SLOT, load, geometry, verify


def receivers(gap, skew, wait):
    # Different absolute epoch. Deliberately include a 56-bit counter.
    r = 1 << 56
    other = r + gap + skew
    second = gap + skew - 170283
    events = ((2, r-wait), (3, r), (7, r), (4, wait+170003),
              (2, other-second), (3, other), (7, other), (4, second+170003))
    return [(k << 61) + v for k,v in events], [(wait*8-PRE, (wait+170003)*64),
                                                (second*8-PRE, (second+170003)*64)]


def locations(positions):
    fields = []
    for first, written in positions:
        pages = sum(len(geometry(first*8,written,i)[4]) for i in range(COUNT+1))
        fields.extend([first,written,pages])
    return fields


def audit(executable, path, fixture=False):
    with path.open('rb') as file:
        header = file.read(HEADER)
        file.seek(0)
        report = verify(file,fixture)
    _,card,_,_,positions,_ = load(header,fixture)
    data = json.loads(header[48:].rstrip(b'\0'))['source']
    upper,lower = struct.unpack_from('<II',b64decode(data['table']['numeric']),8040)
    events = data['events'][32:42]
    refs = [w%(1<<61) for w in events if w>>61==3]
    gap = refs[1]-refs[0]
    assert gap>=330286 and 0 < gap-170283 <= 16*SLOT//64-2
    original = locations([(first//8,written) for first,written in positions])
    assert original[2]+original[5]==report['physicalReads']
    samples, expected = [], []
    for ticks in (160000, 270001, SLOT//64-1, SLOT//64+1, 6*SLOT//64+71, 16*SLOT//64):
        for skew in (0,-1,1,-2,2):
            digital,pos = receivers(gap,skew,ticks)
            message = [lower,upper,*events,*digital]
            samples.append(' '.join(map(str,message)))
            expected.append('rejected' if abs(skew)>1 else
                            ' '.join(map(str,[gap,gap+skew,*original,*locations(pos)])))
    actual = subprocess.run([executable,'--offline'], input='\n'.join(samples)+'\n', text=True,
                            capture_output=True, check=True, timeout=15).stdout.splitlines()
    assert actual==expected, (path,actual[:1],expected[:1])
    print(path.name,card,'source interval',gap,'synthetic receivers',
          len(samples)-expected.count('rejected'),'mispaired',expected.count('rejected'))


if __name__=='__main__':
    if not __debug__:
        sys.exit('assertions are required')
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable',type=Path)
    parser.add_argument('files',type=Path,nargs='+')
    parser.add_argument('--fixture',action='store_true')
    a=parser.parse_args()
    for path in a.files:
        audit(a.executable,path,a.fixture)
