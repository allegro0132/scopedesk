"""Replay paired four-, eight- and sixteen-record journals through NI 26.8 in user-space emulation.

The register file, board, trigger arrivals and DMA are virtual. A fixture
cannot establish an external edge or card-to-card phase. The input is
independently verified before any NI method sees a timestamp.
"""
import argparse
from base64 import b64decode
from hashlib import sha256
import json
from pathlib import Path
import struct

import trace_analog_sync
from trace_segmented import controller, positions, walk
from verify_paired import HEADER, header, verify


def clocks(directory, bounds, analog, proof):
    # Route reference-to-reference holdoff only to A. Run both original
    # timing builders with the journal's own fine-code calibration limits.
    import trace_holdoff
    from trace_rate_binding import Clock
    trace_holdoff.attributes(directory)
    blob=(directory/'files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0').read_bytes()
    clock=Clock(directory,2)
    clock.bind_flags()
    divider,_,w=clock.issue(1,3,0)
    rate=trace_holdoff.fp(w[0xe8])
    assert divider==1 and rate==2.5e9
    hi,lo=bounds
    unit=trace_holdoff.Timebase(blob).quantum(hi,lo,rate/2,2)
    us=proof.get('holdoffUS',0) if analog else 0
    ticks=proof.get('holdoffTicks',0) if analog else 0
    first,second=trace_holdoff.Holdoff(blob).evaluate(us/1e6,0.,unit)
    assert first==ticks*16*(hi-lo) and not second and ticks*4==us*625
    return first,second,257*16*(hi-lo)


def exercise(recording, executable, fixture, complete, directory=None):
    with recording.open('rb') as handle:
        fixed = handle.read(8) in (b'SD200J04', b'SD200J07', b'SD200J08')
        handle.seek(0)
        if fixed:
            import verify_joint_input
            proof = verify_joint_input.verify(handle, fixture=fixture)
            assert proof['fixedOffsets'] and proof['count']==proof['recordsPerCard'] and not proof['expired']
        else:
            proof = verify(handle, fixture)
            assert proof['armsPerCard']==1
        handle.seek(0)
        doc = header(handle.read(HEADER), fixed=fixed, burst=not fixed, input_slots=proof['recordsPerCard'] if fixed else None)['source']
    n = proof['recordsPerCard']
    assert n in (4,8,16) and len(proof['intervals']) == n*(n-1)//2
    origin=proof.get('pretriggerPercent',0)//25
    results = []
    for card in 'AB':
        index = int(card == 'B')
        analog = not index
        source = doc[card.lower()]
        high, low = struct.unpack_from('<II', b64decode(source['table']['numeric'],validate=True), 8040)
        assert 60 <= low < high <= 200
        raw = source['words']
        offset = 128 if fixed else 84+12*n if analog else 120+2*n
        packet = raw[offset:offset+n*(5 if analog else 4)]
        slots = {k: [] for k in ((2,3,4,5,7) if analog else (2,3,4,7))}
        for word in packet:
            tag, value = divmod(word, 1 << 61)
            slots[tag].append(value)
        assert all(len(values)==n for values in slots.values()) and slots[3]==proof['referenceTicks'][index]
        rows = [[0, slots[3][j], slots[5][j] if analog else 0, slots[2][j],
                 slots[7][j], slots[4][j]*8] for j in range(n)]
        bounds = (high, low)
        intervals=clocks(directory,bounds,analog,proof) if fixed else None
        _, paired = controller(2, analog, origin, tdc=bounds, intervals=intervals)
        board, ops = controller(n, analog, origin, tdc=bounds, intervals=intervals)
        timing={}
        if fixed:
            hold=proof.get('holdoffTicks',0) if analog else 0
            registers=[(a,x) for op,a,x in ops if op=='W' and a in (0x201c8,0x201cc,0x201d0)]
            assert registers==[(0x201cc,hold),(0x201c8,0),(0x201d0,257)]
            assert raw[7]==proof.get('pretriggerGroups',1280000)
            timing=dict(pretriggerGroups=raw[7],posttriggerGroups=raw[8],holdoffTicks=hold,
                        originCode=origin,advanceTicks=257,fixedOffsets=True)
        assert len(ops)==len(paired)==319
        assert [x for x,y in zip(ops,paired) if x!=y] == [('W',0x21014,(1<<29)//n),('W',0x202a0,n)]
        starts = positions(board,n,analog,packet,rows,origin,tdc=bounds)
        assert starts == proof['firstGroups'][index]
        stats = walk(board,n,analog,packet,rows,starts,executable,complete,origin,tdc=bounds,intervals=intervals,
                     listener=(fixed or n>4) and not analog, fixed_listener=fixed and not analog,
                     steps=not fixed and analog and source['table']['version']>=243)
        summary = proof['summaries'][index]
        assert stats['dmaCalls']==summary['physicalReads'] and stats['splitFrames']==summary['splitWindows']
        assert not complete or stats['fetches']==stats['dmaCalls']
        results.append(dict(card=card, eventWords=len(packet), fineTime=analog, firstGroups=starts,
                            referenceTicks=slots[3], slots=n, slotBytes=(1<<29)//n, memoryBytes=1<<29,
                            configuration=len(ops), journalSHA256=sha256(struct.pack('<%dQ'%len(packet), *packet)).hexdigest(),
                            tableSHA256=proof['tableSHA256'][index], **timing, **stats))
    return results


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('directory',type=Path)
    parser.add_argument('executable',type=Path)
    parser.add_argument('recording',type=Path)
    parser.add_argument('--fixture',action='store_true')
    parser.add_argument('--all',action='store_true')
    args=parser.parse_args()
    if not __debug__:
        parser.error('requires Python assertions')
    route=trace_analog_sync.verify(args.directory)
    cards=exercise(args.recording, args.executable.resolve(strict=True), args.fixture, args.all, args.directory)
    print(json.dumps(dict(ni='26.8',virtual=True,fixture=args.fixture,allFrames=args.all,
                          sharedClockVerified=False,externalEdges=0,backplane=route,cards=cards),
                     sort_keys=True,indent=2))


if __name__=='__main__':
    main()
