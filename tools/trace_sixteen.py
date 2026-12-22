"""Compare the single-arm 16-record layout with the offline NI 26.8 kernel.

The events are synthetic. This program neither opens a driver connection
nor samples a real comparator. --all runs k717 on every physical read.
"""
from hashlib import sha256
import gc
import json
import sys

from trace_segmented import MEMORY, controller, source, layout, positions, walk


def verify(executable, full=False):
    runs = []
    for index in range(4):
        mode = layout(index)
        _, pair = controller(2, True, index)
        q, ops = controller(16, True, index)
        assert len(ops) == len(pair) == 319
        changed = [(x, y) for x, y in zip(pair, ops) if x != y]
        assert changed == [(('W', 0x21014, MEMORY//2), ('W', 0x21014, MEMORY//16)),
                           (('W', 0x202a0, 2), ('W', 0x202a0, 16))]
        words, rows = source(16, True, index)
        ticks = rows[-1][1] - rows[0][3] + mode.post//8 + 9
        assert len(words) == 80 and 16*330001 <= ticks < 6250000
        starts = positions(q, 16, True, words, rows, index)
        checks = walk(q, 16, True, words, rows, starts, executable, full, index)
        assert checks['dmaCalls'] - checks['splitFrames'] == 11024
        assert 0 < checks['splitFrames'] <= 48
        if full:
            assert checks['fetches'] == checks['dmaCalls']
        runs.append(dict(pre=mode.pre, post=mode.post, records=16, eventWords=80,
                         elapsedTicks=ticks, firstGroups=starts,
                         configuration=len(ops), slotBytes=MEMORY//16, memoryBytes=MEMORY,
                         configurationSHA256=sha256(json.dumps(ops, separators=(',', ':')).encode()).hexdigest(),
                         **checks))
        gc.collect()
    return dict(ni='26.8', source='virtual', allFrames=full, layouts=runs)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) not in (3, 4) or sys.argv[3:] not in ([], ['--all']):
        sys.exit('usage: python tools/trace_sixteen.py NI_DIRECTORY SEGMENTED_BINARY [--all]')
    print(json.dumps(verify(sys.argv[2], '--all' in sys.argv[3:]), indent=2))
