"""Replay late comparator references in a synthetic SD200 driver session.

Use build/scope-venv/bin/python -B tools/trace_edge_wait.py build/ni-linux
TEST_SEGMENTED EXTENDED_LOG [--all]. The two C++ test inputs are local.
No PCI access, board commands, external signals or wall-clock assumptions.
"""
import argparse
import gc
from hashlib import sha256
import json
from pathlib import Path
import struct
import sys

from trace_segmented import MEMORY, controller, positions, walk


def evidence(path):
    found = set()
    for line in path.read_text().splitlines():
        if not line.startswith('DELAY '):
            continue
        w, n, pre, done, lo, hi, *values = map(int, line.split()[1:])
        assert w in (1, 2) and (w, n) not in found
        assert n in (1, 2, 4, 8, 16) and len(values)==6*n
        assert pre=={1:0,2:0,4:1,8:2,16:3}[n] and 60<=lo<hi<=200
        ms = 100*w
        assert ms*900 <= done < ms*1000
        words, expected = values[:5*n], values[5*n:]
        tags = {k:[] for k in (2,3,4,5,7)}
        for word in words:
            tag, number = divmod(word,1<<61)
            assert tag in tags and number>0
            tags[tag].append(number)
        assert all(len(v)==n for v in tags.values()) and tags[3]==tags[7]
        assert tags[3][0]-tags[2][0] == (7031250 if w==1 else 18906250)
        rows = [[0, ref, fine, start, sync, 8*stop]
                for start, ref, stop, fine, sync in zip(*(tags[k] for k in (2,3,4,5,7)),strict=True)]
        found.add((w,n))
        yield ms,n,pre,(hi,lo),words,rows,expected
    assert len(found)==10


def audit(executable, path, exhaustive):
    results = []
    for ms,n,pre,tdc,words,rows,expected in evidence(path):
        q, setup = controller(n, True, pre, tdc=tdc)
        assert len(setup)==319
        first = positions(q,n,True,words,rows,pre,tdc=tdc)
        assert first==expected, (ms,n,pre,first[0],expected[0])
        stats = walk(q,n,True,words,rows,first,executable,exhaustive,pre,tdc=tdc,wait_ms=ms)
        assert stats['dmaCalls']==689*n+stats['splitFrames']
        assert not exhaustive or stats['fetches']==stats['dmaCalls']
        span=MEMORY//n
        results.append(dict(waitMS=ms, records=n, slotBytes=span, origin=pre,
                            firstRecordGroup=first[0], wrapsBeforeFirstGroup=first[0]*8//span,
                            firstReferenceTicks=rows[0][1]-rows[0][3],
                            eventSHA256=sha256(struct.pack('<%dQ'%len(words),*words)).hexdigest(),
                            **stats))
        del q
        gc.collect()
    assert max(r['wrapsBeforeFirstGroup'] for r in results)>16
    return dict(ni='26.8', source='simulation', physicalDMA=False,
                triggerTimingVerified=False, allFrames=exhaustive, tests=results,
                totals={k:sum(r[k] for r in results) for k in
                        ('records','dmaCalls','splitFrames','fetches','readoutOperations')})


if __name__=='__main__':
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('packages',type=Path)
    p.add_argument('executable',type=Path)
    p.add_argument('extended_log',type=Path)
    p.add_argument('--all',action='store_true')
    args=p.parse_args()
    if not __debug__:
        p.error('assertions must be enabled')
    result=audit(args.executable.resolve(),args.extended_log,args.all)
    print(json.dumps(result,indent=2))
    print(result['totals'],file=sys.stderr)
