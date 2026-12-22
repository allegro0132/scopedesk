"""Forensic comparison of two equal-length prefixes on v198 card A.

The aborted recording remains an unsealed diagnostic. Do not reconstruct
a header, infer a second input or feed these results to the replay reader.
"""
from collections import Counter
from hashlib import sha256
import json
from pathlib import Path
import sys

from verify_ring import FIXED, FRAME, HEADER, STEP, link, wave_at
from verify_stream_codes import add_block, channel, content, predicted, validate, verify_binding
from trace_stream_fetch import Recovered


def prefix(path, digest, label, n, ni):
    replay = Recovered(ni)
    hist = [Counter() for _ in range(4)]
    groups = n * STEP // 8
    codes_hash = sha256()
    waits = Counter()
    with path.open('rb') as file:
        assert sha256(file.read()).hexdigest() == digest
        file.seek(0)
        head = file.read(HEADER)
        if label == 'unpublished':
            assert head == bytes(HEADER)
        else:
            assert head[:8] == b'SD200R01'
        prev = b''
        for i in range(n):
            raw = file.read(FRAME)
            assert len(raw) == FRAME
            words = FIXED.unpack_from(raw)
            tag = f'{label}/{i}'
            assert words[:2] == (i, i*STEP)
            link(words[16:48], tag)
            wave_at(words[16:48], words[48:], 1 | (i*STEP//128 << 9), tag)
            waits[words[60] & 0xffff] += 1
            codes = raw[320:-16]
            assert not i or codes.startswith(prev)
            prev = codes[STEP:]
            assert len(prev) == 256
            retained = codes[:STEP]
            codes_hash.update(retained)
            add_block(hist, retained)
            replay.take(retained)
        if label == 'unpublished':
            assert file.read(1) == b''
    channels = [channel(i, counts, groups) for i, counts in enumerate(hist)]
    assert all(r['atMinRail'] == r['atMaxRail'] == 0 for r in channels)
    hashes, sums = replay.close({'groups': groups, 'lanes': channels})
    assert sums == [r['sum'] for r in channels]
    return dict(label=label, codeSHA256=codes_hash.hexdigest(), arraySHA256=hashes,
                meanCodes=[c['mean'] for c in channels], seekPolls=sorted(waits.items()))


def verify(packages, root):
    from trace_fetch import Normal, Settings

    result = verify_binding(root, 198)
    ref = json.loads((Path(__file__).resolve().parents[1] / 'docs/v198-session.json').read_bytes())
    assert result == ref and not result['clockSweepComplete'] and result['completedRounds'] == 1
    snapshot = json.loads(content(root/'v198-closed-a', 'A-failed.json').read_bytes())
    assert snapshot['cards'][0]['port'] == 2
    stop = snapshot['cards'][0]['probe']
    assert all(stop[k] == v for k, v in result['streamStop'].items())
    n = stop['StreamCompleted']
    assert n == 278 and stop['StreamController'] == 0x53 and stop['StreamBytes'] == 0
    first = next(iter(result['recordings'].values()))['A']
    center = first['front']
    front = dict(center, offsets=[stop[f'RingFrontOffset{i}'] for i in range(2)])
    assert center['offsets'][1] == front['offsets'][1] and center['rangeMV'] == 10000
    raw = json.loads(content(root, 'v198-A-calibration.json').read_bytes())
    table = validate(raw, 'A', raw['registryID'], 198)
    assert sha256(table).hexdigest() == center['tableSHA256']
    expected = predicted(table, front, 0, center)
    assert Settings(packages).compute(3, 1, True) == ((1, 1, 10, 2, 2, 2), (4, 2, 2))
    reader = Normal(packages)
    base = prefix(content(root/'v198-stream-front', 'A.pxstream'), first['fileSHA256'], 'baseline', n, reader)
    partial = root/'v198-closed-a/A.incomplete'
    trial = prefix(partial, 'a39e7f25321d42331e6f05292fa2120ac55687a317874a41dd5ab43d83b62545',
                   'unpublished', n, reader)
    change = [b-a for a,b in zip(base['meanCodes'], trial['meanCodes'])]
    return dict(version=198, card='A', comparison='forensic-prefix', completeSweep=False,
                allInputsVerified=False, voltageVerified=False, physicalChannelsVerified=False,
                tableSHA256=center['tableSHA256'], firstInputDAC=[center['offsets'][0], front['offsets'][0]],
                expectedChangeCodes=expected, observedChangeCodes=change, divisor=2500,
                windowsPerPrefix=n, comparedCodes=n*STEP, prefixes=[base, trial])


if __name__ == '__main__':
    if len(sys.argv) != 3 or not __debug__:
        sys.exit('usage: python tools/trace_198_prefix.py NI_DIRECTORY VERIFIED_V198')
    print(json.dumps(verify(Path(sys.argv[1]), Path(sys.argv[2])), indent=2, allow_nan=False))
