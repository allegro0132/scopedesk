"""Check analogue START hand-off, a ScopeDesk folder or a full driver binding offline."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import struct

if __package__:
    from . import verify_analog as analog, verify_trim as trim
    from .verify_comparator_start import calibration, observations
    from .verify_calibration import NativePair, final_checks, require, validate
    from .verify_launch import parts, same, MAX
else:
    import verify_analog as analog, verify_trim as trim
    from verify_comparator_start import calibration, observations
    from verify_calibration import NativePair, final_checks, require, validate
    from verify_launch import parts, same, MAX


def timing(v, lo, hi, source, us):
    count = 5 if source else 4
    offer, ack = v[48:58:2], v[49:58:2]
    begin, arm, armed, enabled, disabled, end = v[58:]
    require(0 < begin < end < MAX-120000 and end-begin <= hi[37] and
            0 < arm <= armed <= end and not any(v[48+count*2:58]), 'gate clock')
    previous = begin
    for i in range(count):
        require(previous <= offer[i] <= ack[i] <= end and
                ack[i]-offer[i] < (120000 if i else 320000), 'ticket or timeout')
        previous = ack[i]
    require(ack[int(source)] <= arm <= previous < arm+120000, 'arm bound')
    if source:
        require(ack[0] <= enabled <= offer[1] and ack[3] <= disabled <= offer[4] and
                arm+lo[34] >= ack[1] and arm+lo[35] >= ack[2], 'drive and step order')
    else:
        require(not (enabled or disabled or v[34] or v[35]), 'listener drive or step')
    for i in range(3):
        first = (armed, ack[1], ack[2])[i]
        last = offer[(2, 2, 3)[i]] if source else offer[i+1]
        require(first <= arm+us[3*i] < arm+us[3*i+2] <= last, 'sample group outside hand-off')


def endpoint(v, data, name, rid, version):
    lo, hi = parts(v, 64)
    a = name == 'A'
    require(type(version) is int and 212 <= version <= analog.SUPPORTED_PRESET_VERSION and
            name in ('A', 'B') and 0 < v[1] < MAX and rid == hex(v[1]) and
            lo[0] == 0x51600000+version-5 and hi[0] == (0x5160b460 if a else 0x5160b461) and
            1 <= lo[2] <= 68 and hi[2] == 1000 and len(data) == 28672, 'endpoint identity')
    key = lo[2]
    if a:
        channel, rising, mv, commands, wait = calibration(lo, hi, data, key, version)
        choice = dict(input=channel, rising=rising, levelMV=mv, lowDAC=lo[3], highDAC=hi[3])
        serial = 2*commands+12
        require(lo[12] == 0x120 and hi[12] == 0x20 and lo[13] in (0, 0x120), 'line direction')
    else:
        commands = wait = serial = 0
        choice = {}
        require(not any(v[3:8]) and v[12] == lo[13] == 0, 'listener stimulus')
    idle = (lo[8], 0x3c076, 0x3c077)
    active = (0x46, 0x450148) if a else (0x10108,)
    require(lo[8] in (0, 2, 0x4000) and (lo[9] in idle+active or lo[8:10] == [2, 3]) and
            lo[10] in (*idle, 0x4000) and hi[8:11] == [0x10df, 0x11df if a else 0x10df, 0x10df] and
            (lo[11], hi[11]) == ((0x450148, 0x450048) if a else (0x10108, 0x10008)) and
            hi[13] == 127 and lo[14:16] == [9, 4] and hi[14] in (4, 36) and hi[15] == 15,
            'unexpected route or pin status')
    moved = hi[14] == 36
    us, raw = observations(v, lo, hi, moved, a)
    config, stops = divmod(lo[38], 65536)
    polls = hi[38]
    require(lo[36] == serial and hi[36] == commands and lo[37] == wait and hi[37] < 500000 and
            (not a or us[8]+wait-59000 <= hi[37]) and 4 <= config <= 512 and 3 <= stops <= 384 and
            4+2*commands <= polls <= 128*(4+2*commands) and
            lo[39] == (231 if a else 168)+config+stops+polls <= 8192 and
            hi[39] == (85 if a else 78)+serial+2*stops <= 1024, 'serial or PCI budget')
    timing(v, lo, hi, a, us)
    row = dict(GateReady=1, GateStage=10, GateFailure=0, GateAt=0, GateObserved=0,
               GateKey=key, GateSource=int(a), GateMoved=int(moved), GateBefore=lo[8],
               GateSelected=lo[9], GateReleased=lo[10], GatePins=127, GateEcho=lo[13],
               GateDriven=int(a), GateDisabled=int(a), GateClock=0x10df, GateReads=lo[39],
               GateWrites=hi[39], GateCommands=commands, GateSeen=hi[14], GateSamples=9,
               GateChecks=4+int(a), GateFinal=1, GateFlags=0x7c7f, GateRaw=v[46],
               GateElapsed=hi[37], GateReturned=1)
    report = dict(card=name, registryID=rid, tableSHA256=sha256(data).hexdigest(), key=key,
                  started=moved, words=v, observationUS=us, cursorBytes=raw, stoppedBytes=v[46])
    return report, row, choice


def verify(report, data, ids, version):
    require(len(data) == len(ids) == len(report['cards']) == 2 and ids[0] != ids[1], 'gate endpoints')
    (left, source, choice), (right, listener, _) = [
        endpoint(item['words'], buf, name, rid, version)
        for item, buf, name, rid in zip(report['cards'], data, 'AB', ids)]
    a, b = left['words'], right['words']
    require(left['key'] == right['key'] and left['started'] == right['started'] and
            all(b[48+2*j] <= a[49+2*j] and a[50+2*j] <= b[49+2*j] for j in range(4)),
            'asymmetric motion, setup or step order')
    require(same(report, dict(cards=[left, right], key=left['key'], started=left['started'],
                              waveformBytes=0, phaseVerified=False, **choice)), 'gate report changed')
    return source, listener


def summary(report):
    return dict(report, cards=[{k: v for k, v in r.items() if k != 'words'} for r in report['cards']])


def verify_folder(root, version):
    """A single restricted ScopeDesk save. It contains no IORegistry snapshots."""
    def read(name):
        p = root/(name+'.json')
        require(p.is_file() and not p.is_symlink() and 0 < p.stat().st_size <= 1048576, 'session file')
        return json.loads(p.read_bytes())
    ids, tables = [], []
    for name in 'AB':
        t = read(name+'-calibration')
        rid = t['registryID']
        table = validate(t, name, rid, version)
        trim.verify(read(name+'-adc-trim'), table, name, rid, version)
        _, props = analog.validate_report(read(name+'-front'), 'front-'+name.lower(), table, rid, version)
        require(props.get('AnalogRangeMV') == 1000 and props.get('AnalogBandwidthMHz') == 20 and
                'AnalogSweep' not in props, 'gate front')
        ids.append(rid)
        tables.append(table)
    report = read('AB-gate')
    verify(report, tables, ids, version)
    return summary(report)


def verify_binding(root, version, through='live'):
    require(through in ('joint-gate', 'live'), 'audit stage')
    pair = NativePair(version, Path(root))
    result = analog.verify_binding(root, version, 'front-b', pair=pair)
    result['frontResponses'] = analog.verify_desk_front(pair, result)
    tables = []
    for name, rid in zip('AB', pair.ids):
        before = pair.last[name]
        require(before.get('TrimReady') == 1 and before['AnalogRangeMV'] == 1000 and
                before['AnalogBandwidthMHz'] == 20 and 'AnalogSweep' not in before and
                not any(k.startswith(('Comparator', 'Gate', 'Launch')) for k in before), 'gate predecessor')
        tables.append(validate(pair.read(name+'-calibration'), name, rid, version))
    report = pair.read('AB-gate')
    rows = verify(report, tables, pair.ids, version)
    require(same(report, pair.read('AB-gate-cache')), 'stale gate cache')
    expected = {n: dict(pair.last[n], **row) for n, row in zip('AB', rows)}
    pair.last.update(expected)
    pair.snapshot('joint-gate', aligned=True)
    require(same(pair.last, expected), 'joint gate registry')
    result.update(jointGate=summary(report), externalConnection=False, softwarePulses=0,
                  waveformBytes=0, phaseVerified=False, independentSnapshots=result['independentSnapshots']+1)
    if through == 'joint-gate':
        return result
    require(same(pair.read('desk-joint-gate'), dict(pair.read('desk-front'), gateCheck=report)),
            'ScopeDesk joint gate cache')
    return final_checks(pair, result)


if __name__ == '__main__':
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('root', type=Path)
    ap.add_argument('--version', type=int, required=True)
    ap.add_argument('--through', choices=('joint-gate', 'live', 'folder'), default='live')
    args = ap.parse_args()
    try:
        result = verify_folder(args.root, args.version) if args.through == 'folder' else \
            verify_binding(args.root, args.version, args.through)
        print(json.dumps(result, indent=2, allow_nan=False))
    except (KeyError, TypeError, OSError, ValueError, IndexError, RuntimeError, OverflowError, struct.error) as exc:
        ap.error(str(exc))
