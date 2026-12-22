"""Reproduce NI-SCOPE 26.8 input checks against synthetic 5160 status.

Only address 0x201f8 is varied. No device I/O. The NI code selects a bit
and handles the separate completion error. Which complete words are
accepted is a stricter policy in this project's capture implementation.
"""
from trace_capture import Board
from trace_frontend import Inputs
from trace_dma import k

STATUS = 0x201f8
WORDS = (0xc03, 0xc02, 0xc01, 0xc00, 0xd03, 0xd02, 0xd01, 0xd00)


def input_checks():
    q = Inputs()
    assert q.g(q.syms[k(16727)] + 0x30) == q.syms[k(3570)]
    old = [{d: q.g(q.cfg + i*0x74 + d, 4) for d in (0, 16, 20, 24, 28, 32)}
           for i in range(2)]
    calls = reads = 0
    for mask in (0, 1, 2, 3, 0):
        for i in range(2):
            row = old[i].copy()
            row.update({20: 50 if mask & (1<<i) else 1000000, 28: 1})
            q.apply(i, row)
        for i in range(2):
            channel = q.ch + i*0x158
            assert q.g(channel + 0x144, 4) == i and q.g(channel + 0x3c, 4) == 1
            assert q.g(channel + 0x44, 4) == 0
            enabled = bool(mask & (1<<i))
            assert q.g(channel + 0x34, 4) == (50 if enabled else 1000000)
            for word in WORDS:
                q.bus[STATUS] = word
                q.section()
                value = q.call(3570, channel, q.status)
                operations = q.section()
                assert value == (((word >> i) & 1) if enabled else 0)
                assert operations == ([('R', STATUS, word)] if enabled else [])
                calls += 1
                reads += len(operations)
    assert (calls, reads) == (80, 32)
    return calls, reads


def complete(word):
    # The record and counter setup follows trace_capture.completion.
    q = Board()
    q.initialize()
    q.p(q.tcfg + 0x18, 1)
    q.defaults()
    q.call(7650, q.m, q.status)
    t = q.g(q.ts + 0x18)
    q.bus.update({STATUS: word, 0x2109c: 0, 0x210a0: 0, 0x210a4: 1, 0x210a8: 0})
    replies = iter([10, 1])
    q.bus[0x201a0] = lambda: next(replies, 1)
    q.hook(8844, lambda: 0)
    q.p(t + 0x80, q.alloc(96))
    q.p(t + 0x88, q.g(t + 0x80) + 96)
    q.p(t + 0x108, 1, 4)
    q.p(t + 0xc0, 1)
    q.p(t + 0xc8, 1)
    errors = []

    def log_error():
        assert q.arg(0) == q.status
        errors.append(q.arg(1) & 0xffffffff)

    error, = [a for a,name in q.ext.items() if name == '_8eb693750b4ae8a525c5dbf479bebbc5']
    q.handlers[error] = log_error
    q.section()
    q.call(9953, q.ts, q.status)
    ops = q.section()
    assert ops[0] == ('R', STATUS, word)
    assert errors == ([0xfffc702e] if word & 0x100 else [])
    if errors:
        assert len(ops) == 1
    else:
        result = q.alloc()
        q.call(1210, q.t, result, q.status)
        assert (q.g(result, 4), q.g(q.ts + 32), q.g(q.ts + 40)) == (10, 1, 0)


if __name__ == '__main__':
    count, reads = input_checks()
    for status in WORDS:
        complete(status)
    print(f'NI 26.8 simulated input calls {count}, status reads {reads}, '
          '4 accepted completions and 4 independent bit-8 errors')
