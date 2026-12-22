"""Independently validate and summarize an offsetResponse JSON. No hardware I/O."""
import argparse
import csv
import json
from math import isclose
from pathlib import Path
from statistics import fmean
import sys


STEPS = ((None, 0x8000), (0, 0x8200), (0, 0x7e00), (None, 0x8000),
         (1, 0x8200), (1, 0x7e00), (None, 0x8000))


def require(ok, label):
    if not ok:
        raise ValueError(label)


def fields(report, **wanted):
    for key, value in wanted.items():
        require(key in report and type(report[key]) is type(value) and report[key] == value, key)


def verify_response(report, name, rid, export=None):
    fields(report, card=name, registryID=rid, frame=7, validFrames=7, serialWrites=56,
           serialFrames=24, midpointCommandComplete=True, pciRestored=True, present=True,
           lastOffset=0x2016c, lastValue=0, fifoError=0, fifoWords=672, verified=True,
           acquisitionSupported=False)
    require(name in ('A', 'B') and int(rid, 16) > 0 and 'failure' not in report, 'target or status')
    require(48 <= report['serialPolls'] <= 50000 and 240000 <= report['elapsedUS'] < 2000000
            and 0 <= report['serialStatus'] < 0xffffffff and report['serialStatus'] & 1, 'serial')
    require(len(report['records']) == 7 and len(report['lanes']) == 4, 'dimensions')
    mean, rows = [], []
    total_writes = 0
    for seq, (frame, (channel, dac)) in enumerate(zip(report['records'], STEPS), 1):
        fields(frame, card=name, registryID=rid, source='offsetResponse', sequence=seq, verified=True,
               released=True, pciRestored=True, comparatorRestored=True, wordsRead=96,
               acquisitionSupported=False)
        require('error' not in frame and 'patternMatched' not in frame and
                2 <= frame['polls'] <= 8192 and 0 < frame['elapsedUS'] < 250000, f'frame {seq} timing')
        pulsed = frame['completionPulse']
        require(type(pulsed) is bool and frame['writes'] == (5 if pulsed else 4), f'frame {seq} writes')
        total_writes += frame['writes']
        regs = {k: int(v, 16) for k, v in frame['registers'].items()}
        require(regs['previous'] == regs['lastValue'] == regs['0x20e14'] == 0 and
                regs['0x20100'] == 0x8e0 and regs['before'] == regs['final'] == 0x60202004 and
                regs['observed'] == regs['config'] == 0x02000301 and regs['lastOffset'] == 0x2016c and
                regs['armed'] & 3 and regs['done'] & 2 and (not pulsed or regs['armed'] & 3 == 1),
                f'frame {seq} FIFO state')
        raw = frame['rawWords']
        require(len(raw) == 96 and all(type(w) is int and 0 <= w < 0xffffffff for w in raw), 'raw data')
        codes = [(word & 1023) ^ 512 for word in raw]
        require(codes == frame['codes'] and min(codes) > 0 and max(codes) < 1023, 'code or clipping')
        mean.append([fmean(codes[i::4]) for i in range(4)])
        rows.extend([name, seq, channel, dac, i, i % 4, word, codes[i]] for i, word in enumerate(raw))
    fields(report, fifoWrites=total_writes)
    lanes = []
    for i, lane in enumerate(report['lanes']):
        baseline, pos0, neg0, center, pos1, neg1, end = (values[i] for values in mean)
        require(max(abs(center - baseline), abs(end - baseline)) <= 4, f'lane {i} baseline changed')
        drift = max(baseline, center, end) - min(baseline, center, end)
        zero = fmean([baseline, center, end])
        a, b = pos0 - neg0, pos1 - neg1
        candidate = None
        for k, (pos, neg, mid, other) in enumerate(((pos0, neg0, (baseline+center)/2, b),
                                                   (pos1, neg1, (center+end)/2, a))):
            if (drift <= 4 and min(pos, neg) <= mid - 3 and max(pos, neg) >= mid + 3
                    and abs(pos - neg) >= max(8, 4*abs(other))
                    and abs(pos + neg - 2*mid) <= max(4, 0.15*abs(pos - neg))):
                candidate = k
        fields(lane, lane=i)
        require(lane.get('candidate') == candidate, f'lane {i} association')
        for key, v in dict(baseline=zero, baselineSpread=drift, delta0=a, delta1=b).items():
            require(isclose(lane[key], v, rel_tol=0, abs_tol=1e-8), f'lane {i} {key}')
        lanes.append(dict(lane=i, baseline=round(zero, 3), spread=round(drift, 3),
                          delta0=round(a, 3), delta1=round(b, 3), candidate=candidate))
    both = {d['candidate'] for d in lanes if d['candidate'] is not None} == {0, 1}
    fields(report, bothOffsetsDetected=both)
    if export:
        with export.open('x', encoding='utf-8', newline='') as f:
            out = csv.writer(f, lineterminator='\n')
            out.writerow(['card','sequence','offsetChannel','offsetCode','index','lane','word','code10'])
            out.writerows(rows)
    return dict(card=name, frames=7, words=672, serialWrites=56, fifoWrites=total_writes,
                elapsedUS=report['elapsedUS'], bothOffsetsDetected=both, lanes=lanes)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('json', type=Path)
    parser.add_argument('--csv', type=Path)
    args = parser.parse_args()
    try:
        data = json.loads(args.json.read_text())
        print(json.dumps(verify_response(data, data['card'], data['registryID'], args.csv), indent=2))
    except (OSError, KeyError, TypeError, ValueError) as e:
        sys.exit(f'Offset response mismatch: {e}')
