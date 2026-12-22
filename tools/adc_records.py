"""Inspect saved FIFO exports without opening an IOKit service or inferring units."""
import argparse
import csv
import json
from pathlib import Path
from statistics import fmean, pstdev
import sys


def read_record(path):
    if path.stat().st_size > 32768:
        raise ValueError(f'{path} exceeds the size of a single FIFO record')
    with path.open('r', newline='', encoding='utf-8-sig') as stream:
        rows = list(csv.reader(stream, strict=True))
    if len(rows) != 97 or rows[0] != ['card', 'source', 'sequence', 'index', 'word', 'code10']:
        raise ValueError(f'{path} expected one v13 or later 96-word CSV')
    if len(rows[1]) != 6:
        raise ValueError(f'{path} malformed row')
    name, source, number = rows[1][:3]
    seq = int(number)
    if name not in ('A', 'B') or source not in ('internalFlash11', 'normal'):
        raise ValueError(f'{path} invalid source')
    if not (seq == 0 if source == 'internalFlash11' else 1 <= seq <= 64):
        raise ValueError(f'{path} invalid sequence')
    samples = []
    for i, row in enumerate(rows[1:]):
        if len(row) != 6 or row[:4] != [name, source, str(seq), str(i)]:
            raise ValueError(f'{path} inconsistent frame or sample at {i}')
        raw, code = map(int, row[4:])
        if not 0 <= raw < 0xffffffff or ((raw & 1023) ^ 512) != code:
            raise ValueError(f'{path} invalid code at {i}')
        samples.append(code)
    lanes = [samples[k::4] for k in range(4)]
    flash = set(samples) == {341, 1023} and all(
        lane[11:] == lane[:-11] and lane[:11].count(341) == 1 for lane in lanes)
    if flash != (source == 'internalFlash11'):
        raise ValueError(f'{path} pattern does not match source')
    return name, source, seq, lanes


def stats(values):
    return dict(count=len(values), minimum=min(values), maximum=max(values),
                mean=round(fmean(values), 4), sd=round(pstdev(values), 4),
                rails=values.count(0) + values.count(1023))


def inspect(paths):
    frames = {}
    for path in paths:
        name, source, seq, lanes = read_record(path)
        group = frames.setdefault((name, source), {})
        if seq in group:
            raise ValueError(f'{path} duplicate frame')
        group[seq] = lanes
    report = []
    for (name, source), group in sorted(frames.items()):
        seqs = sorted(group)
        packed = [tuple(v for lane in record for v in lane) for record in group.values()]
        report.append(dict(card=name, source=source, sequences=seqs, distinct=len(set(packed)),
                           lanes=[stats([x for n in seqs for x in group[n][k]]) for k in range(4)]))
    return dict(unit='code10', order='index modulo 4', records=report)


if __name__ == '__main__':
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('files', type=Path, nargs='+')
    try:
        print(json.dumps(inspect(cli.parse_args().files), indent=2))
    except (OSError, ValueError, OverflowError, csv.Error) as exc:
        sys.exit(f'FIFO export check failed: {exc}')
