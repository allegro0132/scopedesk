"""Compare one second of simulated D500 fetches at both physical lengths.

The pinned Linux code computes the allocation, slot addresses and flow
credits. The controller's active status and progress are model inputs.
This cannot measure bus speed or establish that a real DMA succeeded.
"""
from hashlib import sha256
import json
import sys

from trace_windows import live_readout


def run():
    count, groups, divisor, span = 326, 7680, 500, 1 << 28
    step, overlap = groups * 8, 256
    traces = []
    paired = set()
    stride = 24  # keep at least nine status pairs in the final batch
    assert count % stride >= 9
    for start in range(0, count, stride):
        indices = list(range(start, min(start + stride, count)))
        large = live_readout(divisor, count, groups, span, True, indices)
        small = live_readout(divisor, 7813, groups // 2, span, True, [2*i for i in indices])
        assert len(large) == len(small) == len(indices)
        for i, a, b in zip(indices, large, small):
            assert len(a) == len(b) == 29
            for rows, credit in ((a, step + overlap), (b, step // 2 + overlap)):
                assert [(k, v) for op, k, v in rows if op == 'W' and k in (0x2101c, 0x21020, 0x21018, 0x24810)] == [
                    (0x2101c, 0), (0x21020, span), (0x21018, i*step), (0x24810, credit)]
            paired.add(tuple(v for op, reg, v in a if (op, reg) == ('R', 0x21030)))
            assert all(x == y or x[:2] == y[:2] in (('R', 0x21030), ('W', 0x24810)) for x, y in zip(a, b))
            traces.append(a)
    assert len(paired) == 9 and len(traces) == count
    return dict(ni='26.8', virtual=True, physicalDMA=False, divisor=divisor, reads=count,
                operations=sum(map(len, traces)), memoryBytes=65536, creditBytes=step+overlap,
                overlapBytes=overlap, retainedBytes=count*step, lastSeek=(count-1)*step,
                seekStatuses=sorted(paired),
                traceSHA256=sha256(json.dumps(traces,separators=(',',':')).encode()).hexdigest())


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('usage: trace_double_window.py NI_LINUX_DIRECTORY')
    print(json.dumps(run(), indent=2))
