"""Verify the six clock/TDC selectors in the 5160 route table.

Run the pinned NI-MRU allocator and NI-SCOPE's original DSF field writers in
isolated guests. Try the selectors in different orders. No physical register
access, signal generation, clock lock simulation or hardware setup.
"""

from collections import Counter
from functools import cache
import hashlib
from itertools import permutations, product
import json
from pathlib import Path
import sys

from trace_capture import Board
from trace_mru import HEAP, MODULE, fixture
from trace_route_fields import update
from trace_route_requests import Oracle, Reservation

# DSF property identifiers and masks decoded independently of the setters.
KEYS = {
    2: 0x20020E00, 3: 0x10020E00, 6: 0x28020E00, 7: 0x18020E00,
    8: 0x38020E00, 9: 0x04020E00, 10: 0x24020E00, 12: 0x0C020E00,
}
ADDRESS = 0x20E00
RESET = 0xFF
PXI = (4, 0)
OUT = (5, 0)
ANALOG = (0, 0)


def step(old, key, value):
    op = key >> 27
    assert key == (op << 27) | 0xCD and op in KEYS
    shift, mask = (12, 3) if op == 12 else (op - 1, 1)
    assert 0 <= value <= mask
    return old & ~(mask << shift) | value << shift


class DSF:
    def __init__(self):
        self.q = q = Board()
        q.initialize()
        q.ops.clear()
        self.r = q.dsf + 0x14A0
        self.flag = q.dsf + 0x1F75
        assert self.word() == RESET and q.g(self.r + 0x20, 4) == 0x10211
        assert q.g(self.flag, 1) == 0
        for op, ident in KEYS.items():
            assert q.call(3919, ident, q.status) == (op << 27) | 0xCD
        assert not q.section()

    def word(self):
        return self.q.g(self.r + 8, 4)

    @cache
    def commit(self, initial, commands):
        # Each cache entry is a complete observed setter/flush transition
        # with no dirty bits on entry or exit. Only seed the guest's shadow.
        q = self.q
        q.p(self.r + 8, initial, 4)
        assert q.g(self.flag, 1) == 0
        changed, expected, shadows = False, initial, []
        for k, v in commands:
            new = step(expected, k, v)
            changed |= expected != new
            q.call(5029, self.r, k >> 27, v, q.status)
            assert self.word() == new and q.g(self.flag, 1) == int(changed)
            assert not q.section()
            expected = new
            shadows.append(new)
        q.call(5031, self.r, q.status, 0)
        got = q.section()
        assert got == ([("W", ADDRESS, expected)] if changed else [])
        assert self.word() == expected and q.g(self.flag, 1) == 0
        q.call(5031, self.r, q.status, 0)
        assert not q.section() and q.g(q.status, 4) == 0
        return self.word(), int(changed), tuple(shadows)


def groups(rows):
    options, fields, sources = [], {}, {}
    for i, (dst, reset, configs) in enumerate(rows[:6]):
        fields[i, -1] = tuple(reset)
        group = []
        for j, ((src, inv), commands) in enumerate(configs.items()):
            assert not inv
            group.append((i, j))
            sources[i, j] = src, dst
            fields[i, j] = tuple(commands)
        options.append(group)
    assert [len(g) for g in options] == [3, 1, 2, 3, 3, 1]
    assert {k >> 27 for cmd in fields.values() for k, _ in cmd} == KEYS.keys()
    assert sources[PXI] == (54, 46) and sources[OUT] == (46, 11)
    assert sources[ANALOG] == (41, 43)
    return options, fields, sources


def reserve(guest, oracle, sources, plan):
    guest.clear()
    used = {}
    for action in plan:
        a, b = sources[action]
        got = oracle.verify(guest, a, b, 0, 1, used)
        assert got and got["nodes"] == [a, b] and got["selectors"] == [list(action)]
    assert len(used) == len(plan)


def singles(dsf, fields, sources):
    out = []
    for key, (a, b) in sources.items():
        cmd, default = fields[key], fields[key[0], -1]
        for seed in [0, RESET, 0xFFFFFFFF, 0xAAAAAAAA, 0x55555555]:
            word, _, _ = dsf.commit(seed, cmd)
            assert dsf.commit(word, cmd)[:2] == (word, 0)
            released, _, _ = dsf.commit(word, default)
            assert dsf.commit(released, default)[:2] == (released, 0)
        word, writes, changes = dsf.commit(RESET, cmd)
        released, count, _ = dsf.commit(word, default)
        out.append(dict(selector=list(key), source=a, destination=b, changes=list(map(hex, changes)),
                        selected=hex(word), defaultAfter=hex(released), writes=[writes, count]))
    return out


def walk(dsf, guest, oracle, options, fields, sources):
    # Confirm all combinations in row order, then each two-group request
    # in both orders with NI-MRU. Permute the DSF operations separately.
    choices = [[None, *group] for group in options]
    counts, digest = Counter(), hashlib.sha256()
    for selected in product(*choices):
        plan = tuple(item for item in selected if item is not None)
        reserve(guest, oracle, sources, plan)
        counts["plans"] += 1
        if len(plan) == 2:
            reserve(guest, oracle, sources, plan[::-1])
            counts["pairs"] += 1
        finals, writes, defaults = set(), set(), set()
        for order in permutations(plan):
            word, n = RESET, 0
            for item in order:
                word, count, _ = dsf.commit(word, fields[item])
                n += count
            finals.add(word)
            writes.add(n)
            reset = word
            for i, _ in reversed(order):
                reset, _, _ = dsf.commit(reset, fields[i, -1])
            defaults.add(reset)
            update(digest, order, word, n, reset)
            counts["orders"] += 1
            counts["fullOrders"] += int(len(plan) == 6)
        conflict = PXI in plan and OUT in plan
        assert len(finals) == (2 if conflict else 1)
        assert len(writes) == 1
        assert len(defaults) == 1
        if conflict:
            a, b = sorted(finals)
            assert a ^ b == 4
            counts["orderSensitive"] += 1
        counts["nonBootDefaults"] += int(defaults != {RESET})
    assert counts["plans"] == 768 and counts["orderSensitive"] == 96
    assert counts["fullOrders"] == 38880 and counts["orders"] == 69066
    assert counts["nonBootDefaults"] == 720 and counts["pairs"] == 68
    return dict(**counts, sha256=digest.hexdigest())


def overlap(dsf, guest, oracle, fields):
    # Two individually accepted requests do not constitute a path through
    # an intermediate node or prove the corresponding clock is available.
    for a, b in ((10, 11), (54, 11), (54, 45), (10, 61), (61, 13)):
        guest.clear()
        assert oracle.verify(guest, a, b, 0, 1, {}) is None
    histories = []
    for order, expected in (
        ((PXI, OUT), [0x10DF, 0x10DB, 0x10DF, 0x30DF]),
        ((OUT, PXI), [0xFB, 0x10DF, 0x30DF, 0x30DF]),
    ):
        word, result = RESET, []
        for item in (*order, (order[1][0], -1), (order[0][0], -1)):
            word, _, _ = dsf.commit(word, fields[item])
            result.append(word)
        assert result == expected
        batch = fields[order[0]] + fields[order[1]]
        assert dsf.commit(RESET, batch)[:2] == (expected[1], 1)
        histories.append(dict(order=order, selectedThenDefaults=list(map(hex, result))))
    return histories


def compare(dsf, fields):
    reference, writes, steps = dsf.commit(RESET, fields[PXI])
    assert steps == (0x10FF, 0x10FF, 0x10DF) and writes == 1
    path = Path(__file__).resolve().parents[1] / "docs/v68-session.json"
    log = json.loads(path.read_text())
    assert log["probeVersion"] == 68 and set(log["cards"]) == {"A", "B"}
    for label, port in (("A", 2), ("B", 3)):
        data = log["cards"][label]
        seen = data["startup"]
        assert data["port"] == port and seen["referenceSource"] == "PXI_Clk10"
        assert seen["control"] == reference
    gate = fields[ANALOG]
    neutral = tuple((k, int(k >> 27 == 7)) for k, _ in gate)
    enabled, n, _ = dsf.commit(reference, gate)
    disabled, m, _ = dsf.commit(enabled, neutral)
    assert enabled == 0x11DF and disabled == reference and (n, m) == (1, 1)
    assert dsf.commit(enabled, fields[0, -1])[:2] == (enabled, 0)
    assert dsf.commit(reference, gate + neutral)[:2] == (reference, 1)
    return dict(archivedV68AB=hex(reference), analogGate=hex(enabled), explicitNeutral=hex(disabled))


def trace(directory):
    x, _, edges, rows, through, _ = fixture(directory)
    guest, oracle = Reservation(x), Oracle(edges, rows, through)
    dsf = DSF()
    options, fields, sources = groups(rows)
    results = dict(hardwareAccess=False, arbitrationTested=False, mruSHA256=MODULE,
                   register=hex(ADDRESS), start=hex(RESET), selectors=singles(dsf, fields, sources),
                   subsets=walk(dsf, guest, oracle, options, fields, sources),
                   sharedBit=overlap(dsf, guest, oracle, fields), reference=compare(dsf, fields))
    guest.clear()
    assert guest.image == bytes(x.u.mem_read(HEAP, guest.floor - HEAP))
    return results


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: trace_route_clocks.py <NI package directory>")
    print(json.dumps(trace(Path(sys.argv[1])), indent=2))
