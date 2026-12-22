"""Exercise eight and sixteen shared reference timestamps on a virtual NI board.

The backplane delay, both time epochs and event order are explicit inputs.
No trigger is generated and no device is opened. Run with the fixed NI Linux
directory and tests/segmented binary. --all also calls k717 for every read.
"""
import gc
import json
import sys
from trace_segmented import MEMORY, TICKS, controller, positions, walk


def trace(n, analog):
    # Coarse clocks can be far apart. Each B time is either 0 or 1 coarse
    # tick later relative to its own epoch. The analog side owns the TDC.
    words = []
    rows = []
    start = 7100099 + (0 if analog else 500000000000000000)
    for i in range(n):
        duration = (26214400 if i else 5242880) - 8 + 16*(i%3)
        skew = int(not analog and i%2)
        ref = start + duration + skew
        phase = (11*i+1) % 16
        fine = ((ref+3)<<12) | (phase<<8) | ((42+29*i)&255) if analog else 0
        stop = duration + skew + TICKS + 1
        fields = {2:start, 3:ref, 7:ref, 5:fine, 4:stop}
        rows.append([0, ref, fine, start, ref, stop*8])
        order = ((2,3,7,5,4), (2,5,7,3,4), (2,7,3,5,4))[i%3] if analog else (2,3,7,4)
        words.extend((k<<61)|fields[k] for k in order)
        if analog and i%2:
            j = 5*i
            words[j-1],words[j] = words[j],words[j-1]
        start += duration + 200000
    return words, rows


def check(n, executable, complete):
    gaps = []
    cards = []
    for analog in (True,False):
        words, rows = trace(n,analog)
        board, ops = controller(n,analog)
        starts = positions(board,n,analog,words,rows)
        refs = [row[1] for row in rows]
        gaps.append([refs[j]-refs[i] for i in range(n) for j in range(i+1,n)])
        stats = walk(board,n,analog,words,rows,starts,executable,complete,
                     listener=not analog,steps=analog)
        assert len(ops)==319 and stats['splitFrames']>=n
        assert not complete or stats['fetches']==stats['dmaCalls']
        cards.append(dict(analog=analog, firstGroups=starts, slotBytes=MEMORY//n,
                          setupOperations=len(ops), eventBytes=len(words)*8, **stats))
        del board
        gc.collect()
    differences = [y-x for x,y in zip(*gaps)]
    assert len(differences)==n*(n-1)//2 and set(differences)=={-1,0,1}
    return dict(records=n,spacings=len(differences),largestDifference=1,cards=cards)


if __name__=='__main__':
    if not __debug__ or len(sys.argv) not in (3,4) or (len(sys.argv)==4 and sys.argv[3]!='--all'):
        sys.exit('usage: python tools/trace_joint_train.py NI_LINUX_DIRECTORY SEGMENT_TEST [--all]')
    all_reads = len(sys.argv)==4
    print(json.dumps(dict(ni='26.8',virtual=True,allReads=all_reads,
                          hardwareVerified=False,phaseVerified=False,
                          results=[check(n,sys.argv[2],all_reads) for n in (8,16)]),indent=2))
