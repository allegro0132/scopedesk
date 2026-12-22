"""Independent circular paired recording checks on synthetic ADC data."""
from functools import lru_cache
from io import BytesIO
from pathlib import Path
from struct import pack
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_duo import logical_windows, receipt_path, verify
from tools.package_duo import TITLE, check_part, payload


def rejects(function, *args):
    try:
        function(*args)
    except ValueError:
        return
    raise AssertionError("unsafe paired receipt accepted")


@lru_cache(maxsize=146)
def block(card, residue):
    # The fixture writes one repeating sequence across the entire recording.
    # This oracle never sees the split points or offsets used by the driver.
    pattern = pack("<73h", *((((i + residue) % 73) - card*64) * 64 for i in range(73)))
    return (pattern * 211)[:30720]


def export_samples(stream, info, card, laps):
    # Independently calculate the expected rows near each split. The split
    # may be in the middle of a block or exactly on the edge of a CSV part.
    offsets = {0, info['logicalWindows']-1}
    for i in range(laps):
        boundary = (i+1)*(1 << 28)//30720
        offsets.update(k for k in (boundary-1, boundary, boundary+1) if k<info['logicalWindows'])
    with stream.open('rb') as f:
        records = payload(f, info)
        for i in range(info['logicalWindows']):
            if i not in offsets:
                assert next(records) == block(card, i*15360 % 73)
                continue
            start = i*3840
            rows = bytearray(TITLE)
            for j in range(start,start+3840):
                values = [str(j)] + [str((4*j+k)%73-card*64) for k in range(4)]
                rows.extend((','.join(values)+'\n').encode())
            assert check_part(records, BytesIO(rows), start, 1)[0] == start+3840
            wrong = iter([block(card, (i*15360+4) % 73)])
            rejects(check_part, wrong, BytesIO(rows), start, 1)
        assert next(records, None) is None


def exercise(root, mode):
    seconds, directory, expected = {
        "stop-turn": (45, "joinedStop", 8739),
        "full-turn": (45, "time45", 11719),
        "turn-180": (180, "time180", 46875),
        "turn-900": (900, "time900", 46875),
    }[mode]
    laps = 1 if seconds == 45 else 5
    calls = [0, 0]

    def take(card, data):
        assert data == block(card, (calls[card]*15360) % 73), (card, calls[card])
        calls[card] += 1

    path = root / directory / 'AB.pxduo'
    result = verify(path, fixture=True, retained_block=take)
    assert calls == [expected, expected]
    index = result['index']
    n = expected + 3*laps
    assert result['codeCount'] == 8*expected*3840 and result['retainedBytes'] == 2*result['codeCount']
    assert index['requestedSeconds'] == seconds and index['groupsPerCard'] == expected*3840
    assert index['stoppedEarly'] == (mode == 'stop-turn')
    assert index['origin'] == 'fixture' and index['probeVersion'] >= 199
    timing = index['timing']
    assert timing['windowsPerCard'] == n and timing['minIdleUS'] > 0
    assert not timing['phaseVerified'] and not timing['triggerShared']
    for card in ('A', 'B'):
        data = result['cards'][card]
        assert data['fields']['RingTickets'] == n+1
        assert data['matches'] == n-1-laps and data['logicalWindows'] == expected
        assert data['slotRollovers'] == laps and data['duplicateReads'] == 2*laps
        assert data['lastProgress'] > (1 << 28)*laps
        export_samples(path.with_name(card+'.pxstream'), data, int(card=='B'), laps)
    # Counting physical reads for the page count would export a spurious
    # last page after the fifth turn. Check this for a native desk receipt.
    token = '0E95EF52-E246-4C08-B447-1443989F537F'
    url = Path('/fixture/Library/Application Support/ScopeDesk/SD200') / token / 'AB.pxduo'
    v = index['probeVersion']
    pages = (expected+31)//32
    desk = dict(applicationVersion=v, transport='inProcess', action='duo-front', card='AB',
                sessionID=token, file=str(url), sections=['A','B'], pagesPerSection=pages, index=index)
    assert receipt_path(desk, v, False) == url
    rejects(receipt_path, dict(desk, pagesPerSection=pages+1), v, False)
    rejects(receipt_path, dict(desk, applicationVersion=198), 198, False)
    rejects(receipt_path, dict(desk, index=dict(index, groupsPerCard=n*3840)), v, False)
    for i in range(laps):
        boundary = (i+1)*(1 << 28)//30720 + 3*i
        assert logical_windows(seconds, boundary) == boundary-3*i
        for step in (1, 2, 3):
            rejects(logical_windows, seconds, boundary+step)
        assert logical_windows(seconds, boundary+4) == boundary-3*i+1
    print(mode, result['codeCount'], 'codes,', n, 'physical windows per card,', pages,
          'pages, all turns and logical samples checked')


if __name__ == '__main__':
    if not __debug__:
        sys.exit('requires Python assertions')
    exercise(Path(sys.argv[1]), sys.argv[2])
