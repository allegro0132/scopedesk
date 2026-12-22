"""Audit per-card stream pacing using the original archive and driver receipts."""
import argparse
import json
from pathlib import Path
from struct import Struct
import sys

if __package__:
    from . import verify_duo as duo, verify_ring as ring
else:
    import verify_duo as duo, verify_ring as ring

# Frame index, slot offset, transfer start/end, cursor latch times and
# position, bus-master duration. Only verified frames reach this decoder.
TIMING = Struct('<7I64xI')


def distribution(values, first=1):
    ordered = sorted(values)
    n = len(values)
    top = ordered[-1]
    return dict(count=n, totalUS=sum(values), medianUS=ordered[(n+1)//2-1],
                p95US=ordered[(95*n+99)//100-1], peakUS=top, peakWindow=first+values.index(top))


def project(seconds, first, interval, count):
    result = []
    for other, blocks in sorted(ring.LIMITS.items()):
        if (other <= seconds or other in ring.FLOW_PROFILES or other in ring.CLOCK_LIMITS.values()
                or ring.PERIOD_NS[other] != ring.PERIOD_NS[seconds] or blocks <= count+1):
            continue
        elapsed = -(-interval*(blocks-1)//count)
        estimate = first + elapsed
        result.append(dict(seconds=other, blocks=blocks, estimatedEndUS=estimate,
                           remainingUS=ring.flow_limits(other)[2]-estimate))
    return result


def summarize(rows, stats, *, origin, card, registry, version, paired=False, gated=False):
    seconds = stats['requestedSeconds']
    wraps, _, deadline = ring.flow_limits(seconds)
    ns = ring.PERIOD_NS[seconds]
    width = stats.get('windowBytes')
    if width in (ring.BULK_SIZE, ring.LARGE_SIZE, ring.EIGHT_SIZE):
        ns = stats['divisor']*4//5
        profiles = [limit for limit, period in ring.BULK_PERIOD.items()
                    if ns == period and seconds == ring.bulk_seconds(limit)
                    and width == ring.bulk_size(limit)]
        ring.require(len(profiles) == 1 and not paired and ns*5 == stats['divisor']*4
                     and version >= ring.bulk_version(profiles[0]), 'bulk format')
        if profiles[0] in ring.TURN_PERIOD:
            wraps, deadline = ring.bulk_version(profiles[0]), ring.turn_deadline(profiles[0])
        else:
            deadline = ring.DEADLINE*ns//1000
        units = (width-ring.OVERLAP)//ring.STEP
    else:
        units = 2 if stats.get('windowBytes') == ring.DOUBLE_SIZE else 1
    stride = units*ring.STEP
    _, parts = ring.boundaries(stride)
    before, latch, after, fetch, master, lead, ends = [], [], [], [], [], [], []
    previous = 0
    for i, offset, begin, end, start, stop, position, bus in rows:
        before.append(start-previous)
        latch.append(stop-start)
        after.append(begin-stop)
        fetch.append(end-begin)
        master.append(bus)
        previous = end
        part, boundary = parts.get(i, (4, 0)) if wraps else (4, 0)
        # At a rollover the four reads all wait for the same slot boundary.
        pace = boundary if part < 4 else len(ends)*stride
        lead.append(position-pace-stride-ring.OVERLAP-ring.GUARD-64)
        if part >= 3:
            ends.append(end)
    ring.require(len(rows) == stats['frames'] and len(ends)*stride == stats['retainedBytes']
                 and ends[0] == stats['firstEndUS'] and ends[-1] == stats['lastEndUS']
                 and sum(master) == stats['totalMasterUS'] and max(master) == stats['maxMasterUS']
                 and min(lead) >= 0 and sum(map(sum, (before, latch, after, fetch))) == ends[-1],
                 'timing totals')
    block = ns*(stride//8)
    early = stats['stoppedEarly']
    data = dict(origin=origin, card=card, registryID=registry, frameSHA256=stats['frameSHA256'],
                version=version, divisor=ns*5//4, seconds=seconds, frames=len(rows), logicalWindows=len(ends)*units,
                retainedBytes=stats['retainedBytes'], rollovers=stats.get('slotRollovers', 0),
                paired=paired, circular=bool(wraps), stoppedEarly=early, deadlineUS=deadline,
                firstEndUS=ends[0], lastEndUS=ends[-1], remainingUS=deadline-ends[-1],
                peakOutstanding=stats['peakOutstanding'], nominalBlockNS=block,
                nominalBytesPerSecond=8*10**9//ns, firstLeadBytes=lead[0], lastLeadBytes=lead[-1],
                minLeadBytes=min(lead), maxLeadBytes=max(lead), beforeCursor=distribution(before),
                cursorRead=distribution(latch), afterCursor=distribution(after), fetch=distribution(fetch),
                master=distribution(master), projections=[], timebaseVerified=False)
    if len(ends) > 1:
        intervals = [b-a for a,b in zip(ends, ends[1:])]
        span = sum(intervals)
        count = len(intervals)
        data.update(payloadBytesPerSecond=count*stride*10**6//span,
                    excessElapsedNS=1000*span-count*block, blockInterval=distribution(intervals, 2))
        if origin == 'directDMA' and not (early or paired or gated or wraps or units!=1):
            data['projections'] = project(seconds, ends[0], span, count)
    return data


def measure(path, fixture=False):
    path = Path(path)
    if path.suffix.lower() == '.pxduo':
        windows = ([], [])
        def append(i, raw):
            windows[i].append(TIMING.unpack_from(raw))
        pair = duo.verify(path, fixture=fixture, observe_frame=append)
        index = pair['index']
        return [summarize(windows[i], pair['cards'][card], origin=index['origin'], card=card,
                          registry=index['registryIDs'][i], version=index['probeVersion'], paired=True)
                for i, card in enumerate('AB')]
    ring.require(path.suffix.lower() == '.pxstream', 'stream or duo manifest required')
    windows = []
    report, _, stats = ring.inspect(path, fixture, observe_frame=lambda raw: windows.append(TIMING.unpack_from(raw)))
    return [summarize(windows, stats, origin=report['origin'], card=report['card'],
                      registry=report['registryID'], version=report['probeVersion'],
                      gated='sharedStart' in report or ring.step_start(report) is not None)]


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('path', type=Path)
    parser.add_argument('--fixture', action='store_true')
    args = parser.parse_args()
    try:
        print(json.dumps(measure(args.path, args.fixture), sort_keys=True, indent=2))
    except (OSError, ValueError, KeyError, TypeError, IndexError) as exc:
        sys.exit(f'Invalid stream: {exc}')
