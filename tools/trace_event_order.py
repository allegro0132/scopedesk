"""Exercise NI-SCOPE's k8844 and k15231 with synthetic comparator event order.

Only the pinned x86 code in the offline Unicorn harness runs. These are parser
observations, not a measurement of the FPGA producer or an inferred v232 tag.
"""
import gc
from itertools import permutations
import json
import sys
from trace_segmented import decode_record, source


def fixture(n):
    data, rows = source(n, True)
    for i in range(5, len(data), 5):
        data[i-1], data[i] = data[i], data[i-1]
    assert [v >> 61 for v in data] == [2, 3, 7, 5, 4] * n
    return data, rows


def decode(data, rows, index):
    d = decode_record(data, stride=4, tdc=True, index=index, capacity=len(rows))
    return d['ready'] and d['slots'] == rows[index]


def first_problem(data):
    counts = [0] * 8
    for i, w in enumerate(data):
        tag = w >> 61
        j = counts[tag]
        if (tag == 2 and j > counts[7] or tag == 3 and j >= counts[2] or
                tag in (7, 5, 4) and j >= counts[3]):
            return i
        counts[tag] += 1
    return None


def audit():
    data, rows = fixture(4)
    valid = []
    at_seven = []
    for case, order in enumerate(permutations(data[5:10])):
        candidate = data[:5] + list(order) + data[10:]
        if decode(candidate, rows, 1) and decode(candidate, rows, 3):
            tags = ''.join(str(x >> 61) for x in order)
            valid.append(tags)
            if first_problem(candidate) == 6:
                at_seven.append(tags)
        if case % 8 == 0:
            gc.collect()
    summary = []
    for n in (2, 4, 8, 16):
        words, rows = fixture(n)
        tests = {}
        for name, left, right in [('canonical', 0, 0), ('startBeforeStop',4,5),
                                  ('syncBeforeReference',6,7), ('fineBeforeReference',6,8),
                                  ('stopBeforeReference',6,9), ('earlySecondStart',2,5)]:
            copy = words.copy()
            copy[left], copy[right] = copy[right], copy[left]
            tests[name] = [i for i in range(n) if decode(copy, rows, i)]
            gc.collect()
        # Cross the phase, reference or mirror at every record while also
        # interleaving start with stop. Test the first and last boundaries.
        cases = 0
        for order in permutations((1,2,3)):
            mixed = []
            for j in range(n):
                block = words[5*j:5*j+5]
                mixed.extend(block[k] for k in (0,*order,4))
            for j in range(5, len(mixed), 5):
                mixed[j-1],mixed[j] = mixed[j],mixed[j-1]
            for i in range(n):
                assert decode(mixed,rows,i), (n,order,i)
                cases += 1
            gc.collect()
        missing = [j for j in range(5,10) if decode(words[:j]+words[j+1:],rows,n-1)]
        assert not missing and all(v==list(range(n)) for v in tests.values())
        summary.append(dict(records=n,correctSlots=tests,interleavedReads=cases,completeAfterDropping=missing))
    assert len(valid)==120 and len(at_seven)==18
    return dict(source='virtual', ni='26.8', functions=[8844,15231], secondRecordOrders=valid,
                firstRejectedByV232AtWordSeven=at_seven, examples=summary)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        sys.exit('usage: python tools/trace_event_order.py NI_LINUX_DIRECTORY')
    print(json.dumps(audit(), indent=2))
