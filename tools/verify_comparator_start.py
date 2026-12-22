"""Audit a disconnected analog start trial using archived evidence only."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct

if __package__:
    from . import verify_analog as analog
    from .verify_calibration import NativePair, final_checks, require, validate
    from .verify_launch import parts, same
else:
    import verify_analog as analog
    from verify_calibration import NativePair, final_checks, require, validate
    from verify_launch import parts, same


def calibration(lo, hi, data, key, version):
    channel = (key-1) & 1
    rising = (key-1) & 2 == 0
    mv = 5*((key-1)//4-8)
    commands, wait = 33, 152500
    for i in range(2):
        bias, levels = analog.coefficients(data, i, rising, level_mv=mv if i == channel else 0,
                                          version=version, band=20)
        center, up, down = bias
        cap, = struct.unpack_from('<I', data, 692 + 12*i)
        require((lo[4+i], hi[4+i], lo[6+i], hi[6+i]) == (center, cap, down, up)
                and cap < 65536 and down < center < up, 'input compensation and offset')
        if i == channel:
            require(list(levels) == [lo[3], hi[3]], 'threshold DAC codes')
        for dac in (center, up if rising else down):
            commands += (dac != 32768) + bool(cap)
            wait += analog.transition_us(1000, 30000*(dac != 32768)+10000*bool(cap))
    return channel, rising, mv, commands, wait


def observations(v, lo, hi, moved, source=True):
    us, raw = lo[16:25], hi[16:25]
    require(us[-1] < 120000 and all(b >= a+2000 for a, b in zip(us, us[1:])), 'observation times')
    for i in range(2 if source else 0):
        require(us[2+3*i] <= lo[34+i] <= hi[34+i]-30000 <= us[3+3*i]-30000,
                'step order or DAC settling')
    require(lo[25:34] == [2]*6 + ([5] if moved else [2])*3 and hi[25:34] == [0xc03]*9 and
            not any(raw[:6]) and v[46] == v[47] and v[46] < 1 << 28, 'cursor before selected step')
    if moved:
        require(64 <= raw[6] < raw[7] < raw[8] <= v[46] and
                all(x % 8 == 0 for x in raw[6:]+[v[46]]), 'start progress')
    else:
        require(not any(raw) and not v[46], 'false start')
    require(lo[40] == hi[40] == 65535 and lo[41] == hi[41] in (0, 2) and
            lo[42] == hi[42] in (0, 4) and lo[43:46] == [1, 0x7c7f, 1250] and
            hi[43:46] == [1, 0xd3, 10], 'start controller restore')
    return us, raw


def decode(v, data, name, rid, version):
    lo, hi = parts(v, 48)
    require(name in ('A', 'B') and 0 < v[1] < (1 << 64)-1 and rid == hex(v[1]) and
            type(version) is int and 205 <= version <= analog.SUPPORTED_PRESET_VERSION and
            lo[0] == 0x51600000+version-5 and hi[0] in (0x5160b450, 0x5160b451) and
            1 <= lo[2] <= 68 and hi[2] == 1000, 'analog start identity')
    moved = hi[0] == 0x5160b450
    key = lo[2]
    channel, rising, mv, commands, wait = calibration(lo, hi, data, key, version)
    idle = (lo[8], 0x3c076, 0x3c077)
    base = 0x20000 if version >= 245 else 0 if version >= 234 else 0x10000
    port = ((lo[9] in (*idle, 0x46, base | 0x148) or lo[8:10] == [2, 3]) and lo[10] in (*idle, 0x4000))
    if version >= 227 and lo[8:10] == [2, 0x47]:
        port = lo[10] in (0x3c076, 0x3c077)
    require(lo[8] in (0, 2, 0x4000) and port and hi[8:11] == [0x10df, 0x11df, 0x10df] and
            lo[11:16] == [base, base | 0x48, 4, 9, 127] and
            hi[11:16] == [base | 0x148, 0x4000, 15, 36 if moved else 4, 9], 'clock and start mux')
    samples = []
    states = list(lo)
    if version >= 245:
        for i, word in enumerate(lo[25:34]):
            require(word >> 24 == 0xa0+i, 'selector sample index')
            status = (word >> 4) & 0xfffff
            require(status == lo[9] or ((status ^ lo[9]) == 1 and lo[9] in
                    (2, 3, 0x46, 0x47, 0x3c076, 0x3c077)), 'selector status changed')
            states[25+i] = word & 15
            samples.append(status)
    us, raw = observations(v, states, hi, moved)
    config, stops = divmod(lo[38], 65536)
    polls = hi[38]
    require(lo[36] == 2*commands+12 and hi[36] == commands and lo[37] == wait and
            us[8] + wait - 59000 <= hi[37] < 500000 and
            4 <= config <= 512 and 3 <= stops <= 384 and
            4+2*commands <= polls <= 128*(4+2*commands) and
            lo[39] == 230+len(samples)+config+stops+polls <= 8192 and
            hi[39] == 81+lo[36]+2*stops <= 1024, 'serial, latch or BAR budget')
    return dict(card=name, registryID=rid, tableSHA256=sha256(data).hexdigest(), key=key,
                input=channel, rising=rising, levelMV=mv, lowDAC=lo[3], highDAC=hi[3],
                started=moved, words=v, observationUS=us, cursorBytes=raw, stoppedBytes=v[46],
                **({'selectorStatus': samples} if samples else {}))


def verify(report, data, name, rid, version):
    result = decode(report['words'], data, name, rid, version)
    require(same(report, result), 'host analog start values')
    lo, hi = parts(report['words'], 48)
    return dict(ComparatorReady=1, ComparatorStage=10, ComparatorFailure=0, ComparatorAt=0,
                ComparatorObserved=0, ComparatorKey=lo[2], ComparatorMoved=int(result['started']),
                ComparatorBefore=lo[8], ComparatorSelected=lo[9], ComparatorReleased=lo[10],
                ComparatorPins=127, ComparatorSamples=9, ComparatorClock=0x10df, ComparatorWrites=hi[39],
                ComparatorReads=lo[39], ComparatorCommands=hi[36], ComparatorSeen=hi[14],
                ComparatorFinal=1, ComparatorFlags=0x7c7f, ComparatorRaw=result['stoppedBytes'],
                ComparatorElapsed=hi[37], ComparatorReturned=1)


def stopped_223(pair, result):
    """Reconcile the one recorded v223 refusal. Never treat it as a completed trial."""
    phase = 'comparator-start-a'
    marker = pair.path('A-comparator-start')
    require(pair.version == 223 and marker.is_file() and not marker.is_symlink()
            and marker.stat().st_size == 0, 'missing empty driver output at refusal')
    for suffix in ('A-comparator-start-cache', 'B-comparator-start', 'B-comparator-start-cache',
                   'comparator-start-b', 'host-comparator-start-b', 'desk-comparator-start',
                   'A-recheck-both', 'B-recheck-both', 'both', 'host-both', 'preflight', 'live', 'host-live'):
        path = pair.path(suffix)
        require(not path.exists() and not path.is_symlink(), 'unexpected work after refusal')
    prior = pair.last['A'].copy()
    require(all(p.get('TrimReady') == p.get('AnalogReady') == 1
                and p.get('AnalogRangeMV') == 1000 and p.get('AnalogBandwidthMHz') == 20
                and p.get('PCICommand') == 0 and p.get('Recheck') == 2
                and 'AnalogSweep' not in p and not any(k.startswith('Comparator') for k in p)
                for p in pair.last.values()), 'v223 analog predecessor')
    fields = dict(ComparatorReady=0, ComparatorStage=3, ComparatorFailure=10, ComparatorAt=0x20a50,
                  ComparatorObserved=0x47, ComparatorKey=33, ComparatorMoved=0,
                  ComparatorBefore=2, ComparatorSelected=0x47, ComparatorReleased=0x3c076,
                  ComparatorPins=1, ComparatorSamples=0, ComparatorClock=0x10df,
                  ComparatorWrites=132, ComparatorReads=764, ComparatorCommands=35, ComparatorSeen=0,
                  ComparatorFinal=1, ComparatorFlags=0x7c1f, ComparatorRaw=0xffffffff,
                  ComparatorElapsed=284929, ComparatorReturned=1)
    observed = pair.snapshot(phase, changed='A', aligned=True)
    require(same(observed, dict(prior, **fields)), 'unexpected v223 failure or restoration state')
    result['independentSnapshots'] += 1
    result.update(completed=False, stoppedAt=phase, comparatorStop=fields, armed=False,
                  cursorMeasured=False, peerAttempted=False, comparatorVerified=False)
    return result


def verify_binding(root, version, through='live'):
    pair = NativePair(version, Path(root))
    result = analog.verify_binding(root, version, 'front-b', pair=pair)
    result['frontResponses'] = analog.verify_desk_front(pair, result)
    result.update(comparatorStart={}, startPulses=0, waveformBytes=0, externalConnection=False)
    if version == 223 and through == 'live':
        return stopped_223(pair, result)
    items = []
    for name, rid in zip('AB', pair.ids):
        phase = 'comparator-start-'+name.lower()
        old = pair.last[name].copy()
        require(old.get('TrimReady') == 1 and old['AnalogRangeMV'] == 1000 and
                old['AnalogBandwidthMHz'] == 20 and 'AnalogSweep' not in old and
                not any(k.startswith('Comparator') for k in old), 'front-end predecessor')
        data = validate(pair.read(name+'-calibration'), name, rid, version)
        report = pair.read(name+'-comparator-start')
        require(same(report, pair.read(name+'-comparator-start-cache')), 'changed analog start cache')
        fields = verify(report, data, name, rid, version)
        pair.snapshot(phase, changed=name, aligned=True)
        require(same(pair.last[name], dict(old, **fields)), 'analog start registry transition')
        items.append(report)
        result['comparatorStart'][name] = {k:v for k, v in report.items() if k != 'words'}
        result['independentSnapshots'] += 1
        if through == phase:
            return result
    require(through == 'live' and same(pair.read('desk-comparator-start'),
            dict(pair.read('desk-front'), comparatorChecks=items)), 'ScopeDesk start report')
    return final_checks(pair, result)


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('root', type=Path)
    ap.add_argument('--version', type=int, required=True)
    ap.add_argument('--through', choices=('comparator-start-a', 'comparator-start-b', 'live'), default='live')
    args = ap.parse_args()
    try:
        print(json.dumps(verify_binding(args.root, args.version, args.through), indent=2, allow_nan=False))
    except (KeyError, TypeError, OSError, ValueError, IndexError, RuntimeError, OverflowError, struct.error) as exc:
        ap.error(str(exc))
