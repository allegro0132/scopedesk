"""Compare both interleave directions on verified full-rate records.

For lanes X and Y, compare corr(X[n+1], Y[n]) with corr(X[n], Y[n+1]).
The sign favors a direction only for a common stationary process with a
decreasing autocorrelation near zero lag. Clock feedthrough, crosstalk or
periodic content can violate that assumption. No order or time is certified.
"""
import argparse
from collections import Counter
from hashlib import sha256
from io import BytesIO
import json
from math import isfinite, isnan
from pathlib import Path
from statistics import fmean
import subprocess
from tempfile import TemporaryDirectory

if __package__:
    from . import verify_full_analog, verify_input, verify_joint_input, verify_manual, verify_paired
else:
    import verify_full_analog, verify_input, verify_joint_input, verify_manual, verify_paired

GROUPS, WIDTH, BLOCKS = 2639936, 16384, 48
PAIRS = ('01', '23', '02', '13')


def build(directory):
    target = Path(directory) / 'lane_order'
    subprocess.run(['c++', '-std=c++17', '-O3', '-Wall', '-Wextra', '-Werror',
                    str(Path(__file__).with_name('lane_order.cpp')), '-o', str(target)], check=True)
    return target


def correlations(executable, samples):
    if len(samples) != 8 * GROUPS:
        raise ValueError('unexpected full-rate record size')
    result = subprocess.run([str(executable)], input=samples, stdout=subprocess.PIPE, check=True)
    rows = result.stdout.decode('ascii').splitlines()
    if len(rows) != 2 * BLOCKS * len(PAIRS):
        raise ValueError('missing correlation blocks')
    pairs = {key: [] for key in PAIRS}
    for j, row in enumerate(rows):
        block, key, *values = row.split()
        if (int(block), key, len(values)) != (j // len(PAIRS), PAIRS[j % len(PAIRS)], 3):
            raise ValueError('unexpected block order')
        triple = tuple(map(float, values))
        if any(not isnan(x) and (not isfinite(x) or abs(x) > 1.00000001) for x in triple):
            raise ValueError('invalid correlation')
        pairs[key].append(None if any(isnan(x) for x in triple) else triple)
    return pairs


def summarize(rows):
    votes = Counter()
    scores = []
    same = []
    for triple in rows:
        if triple is None:
            votes['noVariance'] += 1
            continue
        zero, forward, reverse = triple
        same.append(zero)
        scores.append(forward - reverse)
        votes['forward' if forward > reverse else 'reverse' if forward < reverse else 'tie'] += 1
    return dict(blocks=len(rows), forward=votes['forward'], reverse=votes['reverse'],
                ties=votes['tie'], noVariance=votes['noVariance'],
                meanZeroLag=round(fmean(same), 8) if same else None,
                meanDelta=round(fmean(scores), 8) if scores else None)


def depth(suffix, size, fixture=False):
    # The filename and length are only upper bounds. The reader below must
    # independently validate the source, receipt, page count and payload.
    choices = {'.pxfast': (2,), '.pxjoint': (2, 4, 8, 16)}
    if fixture:
        choices['.pxpassive'] = (2,)
    else:
        choices.update({'.pxinput': (1, 2, 4, 8, 16), '.pxmanual': (2, 4, 8, 16), '.pxreturn': (2,), '.pxburst': (4, 8, 16)})
    if suffix not in choices:
        raise ValueError('unsupported recording type or source')
    if suffix == '.pxmanual':
        for n in choices[suffix]:
            if any(size == verify_full_analog.HEADER + verify_manual.large.body_bytes(verify_manual.large.pages(n, v))
                   for v in (287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309)):
                return n
    members = 2 if suffix == '.pxjoint' else 1
    for n in choices[suffix]:
        if size == members * (verify_full_analog.HEADER + n * 53 * verify_full_analog.PAGE):
            return n
    raise ValueError('unexpected file size')


def records(path, fixture=False):
    suffix = path.suffix.lower()
    size = path.stat().st_size
    per_card = depth(suffix, size, fixture)
    with path.open('rb') as handle:
        data = handle.read(size+1)
    if len(data) != size:
        raise ValueError('recording size changed')
    file, kept = BytesIO(data), []
    if suffix == '.pxfast':
        info = verify_full_analog.verify(file, fixture=fixture, retain=kept)
        version, cards, hashes = info['version'], [info['card']], info['dataSHA256']
    elif suffix == '.pxjoint':
        reader = verify_joint_input if data[:8] in verify_paired.FIXED_FILES else verify_paired
        info = reader.verify(file, fixture=fixture, retain=kept)
        version, cards = info['version'], ['A', 'B']
        hashes = [h for summary in info['summaries'] for h in summary['dataSHA256']]
    else:
        context = {}
        if suffix in ('.pxinput', '.pxpassive'):
            info = verify_input.read_file(file, fixture=fixture, context=context, retain=kept)
        elif suffix == '.pxburst':
            if __package__:
                from . import verify_burst
            else:
                import verify_burst
            info = verify_burst.read_file(file, context=context, retain=kept)
        else:
            info = verify_manual.read_file(file, step=suffix == '.pxreturn', context=context, retain=kept)
        version, cards, hashes = context['version'], [context['name']], info['summary']['dataSHA256']
    if (len(kept) != len(cards)*per_card or any(c not in ('A', 'B') for c in cards)
            or hashes != [sha256(section).hexdigest() for section in kept]):
        raise ValueError('full-rate section identity')
    return version, cards, sha256(data).hexdigest(), kept


def check(executable, paths, *, fixture=False):
    report, seen = [], set()
    for path in paths:
        version, cards, digest, sections = records(path, fixture)
        per_card = len(sections) // len(cards)
        if digest in seen:
            raise ValueError('a repeated file would duplicate evidence')
        seen.add(digest)
        for i, section in enumerate(sections):
            scores = correlations(executable, section)
            report.append(dict(version=version, card=cards[i//per_card], segment=1+i%per_card, fileSHA256=digest,
                               scores={k: [summarize(rows[:BLOCKS]), summarize(rows[BLOCKS:])]
                                       for k, rows in scores.items()}))
        del sections, section
    if not report:
        raise ValueError('no records')
    return dict(groupCount=GROUPS, blockSize=WIDTH, blocksPerEnd=BLOCKS,
                candidatePairs=list(PAIRS[:2]), crossInputControls=list(PAIRS[2:]),
                orderVerified=False, timebaseVerified=False, physicalChannelsVerified=False, records=report)


def totals(result):
    table = {}
    sources = {}
    for row in result['records']:
        entry = sources.setdefault(row['fileSHA256'], dict(version=row['version'], cards=[], segments=0))
        if row['card'] not in entry['cards']:
            entry['cards'].append(row['card'])
        entry['segments'] += 1
    for pair in PAIRS:
        windows = [w for row in result['records'] for w in row['scores'][pair]]
        scores = [w['meanDelta'] for w in windows if w['meanDelta'] is not None]
        counts = {key: sum(w[key] for w in windows) for key in ('blocks', 'forward', 'reverse', 'ties', 'noVariance')}
        table[pair] = dict(counts, minMeanDelta=min(scores, default=None), maxMeanDelta=max(scores, default=None))
    return dict(records=len(result['records']), files=len(sources),
                groupCount=result['groupCount'], blockSize=result['blockSize'], blocksPerEnd=result['blocksPerEnd'],
                pairs=table, orderVerified=False, timebaseVerified=False, physicalChannelsVerified=False,
                filesBySHA256=dict(sorted(sources.items())))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('files', type=Path, nargs='+')
    parser.add_argument('--summary', action='store_true')
    parser.add_argument('--fixture', action='store_true', help='require fixture-tagged captures')
    args = parser.parse_args()
    with TemporaryDirectory(prefix='sd200-lanes-') as folder:
        info = check(build(folder), args.files, fixture=args.fixture)
    if args.summary:
        info = totals(info)
    if args.fixture:
        info['fixture'] = True
    print(json.dumps(info, indent=2, allow_nan=False))
