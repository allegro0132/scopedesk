"""Compare a ScopeDesk post-ACK preview with the same native recording."""
from collections import Counter
from hashlib import sha256
from pathlib import Path
from struct import iter_unpack
import argparse
import json

if __package__:
    from .verify_stream_codes import add_block, levels, ordinary_clock
    from .verify_stream_levels import verified_front, same
    from .verify_ring import inspect, require, LIMITS, SIZE, STEP, same as exact, BULK_SIZE, LARGE_SIZE, EIGHT_SIZE, DOUBLE_SIZE, bulk_clock
else:
    from verify_stream_codes import add_block, levels, ordinary_clock
    from verify_stream_levels import verified_front, same
    from verify_ring import inspect, require, LIMITS, SIZE, STEP, same as exact, BULK_SIZE, LARGE_SIZE, EIGHT_SIZE, DOUBLE_SIZE, bulk_clock

# Ordinary selectors. The isolated 1 s wide request has its own frame count.
METHODS = {1:(11,500), 2:(12,500), 12:(13,500), 8:(4,2500), 60:(5,2500),
           16:(6,5000), 120:(7,5000), 40:(8,12500), 300:(9,12500)}


def expected(folder, report, state, window, *, raw=False):
    """Inputs already verified by verify_ring.inspect in the same pass."""
    v, seconds = report['probeVersion'], report['seconds']
    require(v >= 237 and ordinary_clock(report,state) and len(window) == SIZE,
            'preview requires an ordinary two-input front-end stream')
    width = state.get('RingWindowBytes')
    if width in (BULK_SIZE,LARGE_SIZE, EIGHT_SIZE):
        selector, div, count, target = bulk_clock(report,state)
        count_limit = state['RingLimit']
    else:
        require(seconds in METHODS and width in (None,DOUBLE_SIZE), 'unsupported preview shape')
        selector, div = METHODS[seconds]
        if width == DOUBLE_SIZE:
            require(seconds == 1 and v >= 268 and state['RingFrontKey'] == 1000 and
                    state['RingRound'] == 1, 'wide window clock')
            selector = 48
        target = LIMITS[seconds]
        count_limit = 326 if width else target
        count = report['stats']['frames']*(2 if width else 1)
    ratio = (1 << 25) | div
    require(state.get('StreamClockSteps') == 31 and state.get('StreamClockRatio') == ratio and
            state.get('StreamDivisor') == div and state.get('RingLimit') == count_limit,
            'incomplete final clock receipt')
    front = report['front']
    fields = front['fields']
    ordinal = state['RingRound']
    code_bytes = window[:STEP]
    hist = [Counter() for _ in range(4)]
    add_block(hist,code_bytes)
    n = STEP // 8
    codes = levels(hist,report['card'],report['registryID'],report['origin'],report['sha256'],
                   v,ordinal,div,n,count < target)
    mv = verified_front(folder,codes,front,False,clock_pair=True,report=report)
    require(mv.get('unit') == 'mV-est' and len(mv['scales']) == 2, 'unverified preview plan')
    values = [q >> 6 for q, in iter_unpack('<h', code_bytes)]
    columns = [values[i::4] for i in range(4)]
    width = n // 128

    def envelope(col):
        return [dict(low=min(col[i:i+width]),high=max(col[i:i+width])) for i in range(0,n,width)]

    def reading(row, converted=False):
        i = row['column']
        gain,zero = 1,0
        if converted:
            scale = mv['scales'][i % 2]
            gain,zero = scale['mvPerCode'],scale['zeroMV']
        low,high = row['minCode'],row['maxCode']
        mean = mv['lanes'][i]['meanMV'] if converted else row['mean']
        ac = mv['lanes'][i]['acRMSMV'] if converted else row['acRMS']
        rms = mv['lanes'][i]['rmsMV'] if converted else row['rms']
        return dict(column=i,low=low*gain+zero,high=high*gain+zero,mean=mean,
                    acRMS=ac,rms=rms,peakToPeak=(high-low)*gain,
                    atMinRail=row['atMinRail'],atMaxRail=row['atMaxRail'])

    item = dict(card=report['card'],unit='code' if raw else 'mV-est',index=count-1,
                target=target,divisor=div,groups=n,nominalMS=n*div*8e-7,
                windowSHA256=sha256(window).hexdigest(),bins=list(map(envelope,columns)),
                codes=list(map(reading,codes['lanes'])),timebaseVerified=False,
                voltageVerified=False,physicalChannelsVerified=False)
    if not raw:
        offsets = fields['RingFrontOffset0'] | fields['RingFrontOffset1'] << 16
        clock = dict(api=0x51600000+v-5,registry=int(report['registryID'],16),
                     method=0x3f000+selector,limit=count_limit,divisor=div,
                     round=ordinal,frontKey=fields['RingFrontKey'],centers=offsets,
                     source=4,steps=15,ratio=ratio,normalADC=1)
        item.update(clock=clock,binding=front['binding'],tableSHA256=front['tableSHA256'],
                    estimates=[reading(row,True) for row in codes['lanes']])
    return item


def check(preview,folder,report,state,window,*,allow_raw=False):
    require(type(preview) is dict and (allow_raw or preview.get('unit')=='mV-est'),
            'missing active clock evidence')
    wanted = expected(folder,report,state,window,raw=preview.get('unit')=='code')
    require(same(preview,wanted),'wrong live clock, preview, envelope or level')
    return {key:wanted[key] for key in ('unit','index','windowSHA256','groups')}


def verify(path,entry,*,fixture=False,allow_raw=False):
    last = []
    report, state, _ = inspect(path, fixture=fixture, final_samples=last.append)
    require(type(entry) is dict and exact(report,entry.get('report')) and len(last)==1,
            'preview belongs to another report')
    return check(entry.get('preview'),path.parent,report,state,last[0],allow_raw=allow_raw)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('stream',type=Path)
    parser.add_argument('receipt',type=Path)
    parser.add_argument('--allow-raw',action='store_true',help='also accept an explicit code-only fallback')
    args = parser.parse_args()
    require(not args.receipt.is_symlink() and args.receipt.is_file() and
            0 < args.receipt.stat().st_size <= 1 << 20, 'preview receipt file')
    print(json.dumps(verify(args.stream,json.loads(args.receipt.read_bytes()),
                            allow_raw=args.allow_raw),sort_keys=True))
