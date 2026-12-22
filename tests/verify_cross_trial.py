"""Independent decoder accepts the C++/Swift pair and rejects early edges."""
import copy
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_cross import verify_trial,verify_burst


def main():
    p=json.loads(sys.stdin.readline())
    ids=['0x123','0x234']
    r=dict(pair=p,verified=True,errors=[],announcedUS=p['b']['times'][0])
    d=verify_trial(r,ids,full_rate=True)
    assert d['A']['CrossPulses']==2 and not d['B']['CrossPulses']
    n=0

    def reject(event):
        nonlocal n
        try:
            verify_trial(event,ids,full_rate=True)
        except ValueError:
            n+=1
            return
        raise AssertionError('accepted modified evidence')

    for side in ('a','b'):
        for vec in ('path','trace','times','control'):
            for index in range(16):
                alt=copy.deepcopy(r)
                alt['pair'][side][vec][index]=2**64
                reject(alt)
    for k in ('sampleSkewCalibrated','waveformsTransferred'):
        reject(dict(r,pair=dict(p,**{k:True})))
    for idx in (0,5):
        for shift in (-3000,3000):
            moved=copy.deepcopy(r)
            rx=moved['pair']['b']
            for k in [idx+1,idx+2]:
                rx['times'][k]+=shift
            if shift<0:
                verify_burst(rx,'B',ids[1],full_rate=True)
            reject(moved)
    reject(dict(r,announcedUS=1))
    reject(dict(r,pair=dict(p,b=p['a'])))
    print(f'Python pair: {n} invalid reference reports rejected')


if __name__=='__main__':
    main()

