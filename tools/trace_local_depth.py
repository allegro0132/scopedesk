"""Project verified v182 local timing into sixteen 32 MiB slots.

Only the source records and first n timestamp tuples were measured. Extending
each measured interval to a sixteen-record train, reducing the slot span,
and invoking NI on a virtual bus are offline operations. This tool never
constructs a new recording, ADC samples, or driver command.
"""
from hashlib import sha256
import gc
import json
from pathlib import Path
import sys
from verify_manual import read_file
from verify_input import centered_header

N = 16
MEMORY = 1 << 29
SPAN = MEMORY // N
MASK = (1 << 61) - 1


def load_source(root, card, reference):
    path = root / ('v182-' + card + '.pxmanual')
    with path.open('rb') as handle:
        context = {}
        proof = read_file(handle, context=context)
        assert context['version'] == 182 and context['name'] == card and context['origin'] == 'directDMA'
        assert proof['receipt'] == reference['report']
        handle.seek(0)
        _, summary, _, _, _, _, _, _, _, receipt = centered_header(handle, b'SD200M01')
        assert summary == reference['recording']
    n = proof['receipt']['fields']['InputRecords']
    assert n == (4 if card == 'A' else 8)
    raw = receipt[44+2*n:44+6*n]
    assert [w >> 61 for w in raw] == [2, 3, 7, 4]*n
    assert [w & MASK for w in raw[1::4]] == proof['referenceTicks']
    pairs = [(w & 0xffffffff, w >> 32) for w in receipt[12:12+2*n]]
    assert all(64 <= x < SPAN-4096 and not x % 8 for t, x in pairs)
    return dict(records=n, doneUS=proof['receipt']['elapsedUS'], samples=pairs, tags=raw,
                digest=summary['bodySHA256'])


def project(source):
    count = source['records']
    assert count in (4, 8) and len(source['tags']) == 4*count
    period = (source['doneUS']*625+3)//4
    packet, rows, wraps = [], [], []
    for i in range(N):
        repeat, slot = divmod(i, count)
        a, b, c, stop = [w & MASK for w in source['tags'][4*slot:4*slot+4]]
        assert 0 < a < b == c and 170001 <= stop-(b-a) <= 170009
        assert b-a >= source['samples'][2*slot+1][1]//64
        start, ref = a+repeat*period, b+repeat*period
        assert ref <= MASK and (not rows or start-rows[-1][1] >= 170001)
        packet.extend([(2 << 61) | start, (3 << 61) | ref, (7 << 61) | ref, (4 << 61) | stop])
        rows.append([0, ref, 0, start, ref, stop*8])
        wraps.append(max(0, stop*64-SPAN))
    elapsed = rows[-1][1]-rows[0][3]+170001
    total = source['doneUS']*(N//count)
    assert 40000 < total < 80000 and 16*330001 <= elapsed <= total*157+512
    assert all(v > 0 for v in wraps)
    meta = dict(measuredRecords=count, measuredUS=source['doneUS'], measuredBodySHA256=source['digest'],
                largestCursor=max(x for t, x in source['samples']), projectedUS=total,
                projectedTicks=elapsed, projectedWrapBytes=wraps)
    return packet, rows, meta


def verify(root, executable=None, full=False):
    report = json.loads((Path(__file__).resolve().parents[1] / 'docs/v182-session.json').read_text())
    results = {}
    for card in ('A', 'B'):
        source = load_source(root, card, report['manuals'][card])
        packet, rows, meta = project(source)
        if executable:
            from trace_segmented import controller, positions, walk
            _, original = controller(source['records'], False)
            q, ops = controller(N, False)
            assert len(original) == len(ops) == 319
            assert [a for a, b in zip(ops, original) if a != b] == [
                ('W', 0x21014, SPAN), ('W', 0x202a0, N)]
            starts = positions(q, N, False, packet, rows)
            checks = walk(q, N, False, packet, rows, starts, executable, full)
            assert checks['dmaCalls'] - checks['splitFrames'] == 11024
            assert 16 <= checks['splitFrames'] <= 48
            if full:
                assert checks['fetches'] == checks['dmaCalls']
            meta.update(configuration=len(ops), configurationSHA256=sha256(json.dumps(
                ops, separators=(',', ':')).encode()).hexdigest(), firstGroups=starts, **checks)
        results[card] = meta
        gc.collect()
    return dict(source='v182-timing-projection', records=N, slotBytes=SPAN, allFrames=full, cards=results)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) not in (4, 5) or sys.argv[4:] not in ([], ['--all']):
        sys.exit('usage: python tools/trace_local_depth.py NI_DIRECTORY V182_DIRECTORY SEGMENTED_BINARY [--all]')
    print(json.dumps(verify(Path(sys.argv[2]), sys.argv[3], '--all' in sys.argv[4:]), indent=2))
