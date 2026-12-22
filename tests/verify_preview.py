"""Offline workbench receipts from the virtual extension and the real ring reader."""
from pathlib import Path
import sys
import json

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools.verify_preview import verify, expected, inspect, same, METHODS


def main(root):
    if not __debug__:
        raise SystemExit('assertions required')
    found=set()
    denied=0
    previous=None
    for i in range(1,13):
        path=root/f'changes-{i}'/'A.pxstream'
        last=[]
        r,s,_=inspect(path,fixture=True,final_samples=last.append)
        calibrated=Path(str(path)+'.preview')
        fallback=Path(str(path)+'.raw-preview')
        if r['seconds'] not in METHODS:
            assert not calibrated.exists() and not fallback.exists()
            continue
        assert r['seconds'] not in found and len(last)==1
        found.add(r['seconds'])
        displayed=json.loads(calibrated.read_bytes())
        raw=json.loads(fallback.read_bytes())
        result=verify(path,dict(report=r,preview=displayed),fixture=True)
        assert result['unit']=='mV-est' and result['index']==1
        low=verify(path,dict(report=r,preview=raw),fixture=True,allow_raw=True)
        assert low['unit']=='code' and low['index']==1
        assert raw['codes']==displayed['codes'] and raw['bins']==displayed['bins']
        assert all(k not in raw for k in ('tableSHA256','estimates','binding','clock'))
        assert displayed['clock']['steps']==15 and s['StreamClockSteps']==31
        bad=[raw,dict(raw,estimates=displayed['estimates']),dict(raw,clock=displayed['clock']),
             dict(displayed,unit='code'),dict(displayed,displayedAt=1),dict(displayed,index=0)]
        if previous:
            bad.append(previous)
        for j,x in enumerate(bad):
            try:
                verify(path,dict(report=r,preview=x),fixture=True,allow_raw=j!=0)
            except ValueError:
                denied+=1
            else:
                raise AssertionError((i,j,'incorrect or mixed preview accepted'))
        previous=displayed
        wanted=expected(path.parent,r,s,last[0])
        assert same(displayed,wanted)

        # Every scalar, including all 1,024 bin limits. Use the exact
        # production comparison without decoding the plan a second time.
        def damage(container):
            nonlocal denied
            for k in (container.keys() if isinstance(container,dict) else range(len(container))):
                v=container[k]
                if isinstance(v,(dict,list)):
                    damage(v)
                else:
                    container[k]=v+'x' if isinstance(v,str) else not v if type(v) is bool else v+1
                    assert not same(displayed,wanted), (i,k,v)
                    denied+=1
                    container[k]=v
        damage(displayed)
        assert same(displayed,wanted)
    assert found==set(METHODS)
    print(f'Preview: {len(found)} active and raw pairs, 4 x 128 bins each, {denied} altered or stale previews rejected')


if __name__=='__main__':
    main(Path(sys.argv[1]))
