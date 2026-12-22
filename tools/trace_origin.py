"""Check the three horizontal positions on the NI 26.8 virtual board.

By default test the comparator. --joint adds the digital reference and
checks both two-slot layouts separately. Compare the original kernel
setup sequence and the seek operation for every physical envelope against
the isolated C++ request planner. No access to the chassis.
"""
import hashlib
import json
import sys
import gc

from trace_segmented import controller, source, layout, positions, walk


def run(executable, full, joint=False):
    result=[]
    variants=((2,True),(2,False)) if joint else [(n,True) for n in (1,2,4,8)]
    for n, analog in variants:
        _, base=controller(n,analog)
        for index in (1,2,3):
            mode=layout(index)
            q, ops=controller(n,analog,index)
            assert len(base)==len(ops)==319
            # Compare addresses as well as values for both changed writes.
            diff=[(x,y) for x,y in zip(base,ops) if x!=y]
            assert diff==[(('W',0x20290,160000),('W',0x20290,mode.pre//8)),
                          (('W',0x20298,170001),('W',0x20298,mode.post//8+9))],diff
            words,rows=source(n,analog,index)
            starts=positions(q,n,analog,words,rows,index)
            checks=walk(q,n,analog,words,rows,starts,executable,full,index)
            result.append(dict(records=n,percent=index*25,pre=mode.pre,post=mode.post,
                               firstGroups=starts,configuration=len(ops),preTicks=mode.pre//8,
                               postTicks=mode.post//8+9,
                               configurationSHA256=hashlib.sha256(json.dumps(ops,separators=(',',':')).encode()).hexdigest(),
                               **checks))
            if joint:
                result[-1].update(events='analog+TDC' if analog else 'digital',eventWords=len(words))
            gc.collect()
    print(json.dumps(dict(ni='26.8',source='virtual',allFrames=full,layouts=result),indent=2))


if __name__=='__main__':
    if not __debug__ or len(sys.argv)<3 or sys.argv[3:] not in ([],['--all'],['--joint'],['--joint','--all']):
        sys.exit('usage: python tools/trace_origin.py NI_DIRECTORY SEGMENTED_BINARY [--joint] [--all]')
    run(sys.argv[2],'--all' in sys.argv[3:],'--joint' in sys.argv[3:])
