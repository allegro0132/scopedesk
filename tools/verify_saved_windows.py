"""Rebuild record-windows from validated NI packets, including TDC floor boundaries."""
import argparse
from base64 import b64decode
import json
from pathlib import Path
import struct

if __package__:
    from . import verify_paired, verify_trigger_list
    from .verify_reference_time import check, compare, unique
else:
    import verify_paired
    import verify_trigger_list
    from verify_reference_time import check, compare, unique

GROUPS = 2639936
NOMINAL_PS = 800
LIMIT = 32768


def track(events, name, paired, pre, hold, high, low):
    """Use absolute reference counters in arbitrary precision before subtracting the local zero."""
    check(0 <= low < high <= 255 and 0 <= pre < GROUPS, 'table or reference geometry')
    den = 2*(high-low)
    origin = last = None
    records = []
    missed = 0
    for i, (start, ref, fine) in enumerate(events):
        check(0 < start < ref < 1 << 61, 'record counters')
        anchor = 8*ref
        row = dict(section=('AB' if paired else name) + str(i+1))
        if fine is not None:
            phase, code = divmod(fine & 4095, 256)
            extra, residual = divmod(phase*(high-low) - min(high, max(low, code)) + low, den)
            anchor += extra
            row.update(fineNumerator=residual, fineDenominator=den)
        left = anchor-pre
        check(left >= 8*start, 'reference before saved region')
        if origin is None:
            origin = left
        pos = left - origin
        if last is not None:
            check(pos >= last, 'overlapping saved windows')
            row.update(gapBeforeGroups=pos-last)
            missed += pos-last
        last = pos+GROUPS
        row.update(firstGroup=pos, endGroupExclusive=last, referenceGroup=anchor-origin)
        records.append(row)
    check(last == GROUPS*len(events)+missed, 'span')
    return dict(card=name, spanGroups=last, savedGroups=GROUPS*len(events),
                unsavedGroups=missed, holdoffTicks=hold, records=records)


def expected(path, fixture=False):
    context = []
    rows = verify_trigger_list.expected(path, fixture, event_context=context)
    return from_events(path.suffix.lower(), rows, context)


def from_events(suffix, rows, context):
    paired = suffix == '.pxjoint'
    check(len(context)==1+int(paired), 'missing card')
    result = dict(fileSHA256=rows[0][-1], source=rows[0][-3], timebaseVerified=False,
                  relativeDelayVerified=False, nominalGroupPS=NOMINAL_PS, groupsPerRecord=GROUPS)
    cards = []
    for j, (events, table, receipt, header) in enumerate(context):
        high, low = struct.unpack_from('<II', b64decode(table['numeric'], validate=True), 8040)
        pre = 1280000
        if paired and header in verify_paired.FIXED_FILES:
            pre = receipt[7]
            if j==0:
                result.update(waitLimitUS=(40000,100000,200000)[receipt[0]>>57 & 3],
                              observedUS=receipt[38]>>32)
        elif suffix=='.pxinput':
            pre = (1280000,659984,1319968,1979952)[((receipt[0]>>40)&15)-1]
            result.update(waitLimitUS=(40000,100000,200000)[receipt[0]>>57 & 3],
                          observedUS=receipt[6]>>32)
        hold = int(rows[j][10] or 0)
        cards.append(track(events, table['card'], paired, pre, hold, high, low))
    result['cards'] = cards
    return result


def verify(path, report, fixture=False):
    with report.open('rb') as f:
        raw = f.read(LIMIT+1)
    check(len(raw)<=LIMIT, 'oversize time report')
    got = json.loads(raw, object_pairs_hook=unique)
    want = expected(path, fixture)
    compare(got, want, 'saved windows')
    return want


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('recording', type=Path)
    parser.add_argument('report', type=Path, help='record-windows JSON from the native host')
    parser.add_argument('--fixture', action='store_true', help='require an explicit fixture tag')
    args = parser.parse_args()
    data = verify(args.recording, args.report, args.fixture)
    for card in data['cards']:
        print(card['card'], len(card['records']), 'records,', card['savedGroups'],
              'saved and', card['unsavedGroups'], 'unsaved groups,', data['source'])


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, KeyError, IndexError, TypeError, OverflowError, struct.error) as exc:
        raise SystemExit('invalid saved-window report: '+str(exc))
