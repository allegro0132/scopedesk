"""Verify independent cursor fits and reject spurious timing claims."""
import json
import subprocess
from copy import deepcopy
from pathlib import Path
import sys

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_duo_clock import compare,evaluate


def mutations(row):
    for key,value in row.items():
        altered=deepcopy(row)
        if type(value) is dict:
            for changed in mutations(value):
                altered[key]=changed
                yield altered
            continue
        if type(value) is bool:
            altered[key]=not value
        elif type(value) in (float,int):
            altered[key]+=1
        elif type(value) is list:
            altered[key]=list(reversed(value))
        else:
            altered[key]+='!'
        yield altered
    yield dict(row,phaseEstablished=True)


def main():
    program,root=map(Path,sys.argv[1:])
    manifests=[root/name/'AB.pxduo' for name in ('complete','short','brief','front','loads')]
    # Assert the exact selection. A duplicate or missing duration must
    # not be hidden by an unchanged total number of manifests.
    lengths=(4,10,16,20,30,40,45,60,120,150,180,300,900)
    timed=[root/f'time{n}'/'AB.pxduo' for n in lengths]
    assert set(root.glob('time*/AB.pxduo'))==set(timed)
    manifests+=timed
    out=subprocess.run([program,*manifests],stdout=subprocess.PIPE,check=True).stdout.splitlines()
    assert len(out)==len(manifests)
    n=0
    counts=set()
    for f,raw in zip(manifests,out):
        expected=evaluate(f,fixture=True)
        counts.add('comparison' in expected)
        value=json.loads(raw)
        compare(value,expected)
        for changed in mutations(value):
            try:
                compare(changed,expected)
            except ValueError:
                n+=1
            else:
                raise AssertionError((f,changed))
    assert counts=={False,True}
    print(f'Concurrent clocks: {len(manifests)} pairs, short reads omitted, {n} changes rejected')


if __name__=='__main__':
    main()
