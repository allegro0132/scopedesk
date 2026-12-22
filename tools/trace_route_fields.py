"""Cross-check NI-MRU Tomic choices against NI-SCOPE DSF field operations.

Two isolated guests run the original allocation, field setters and commits.
The test chooses transaction boundaries. It neither emulates the higher NI
resource manager nor issues PCI transactions. See docs/routing-mru.md.
"""

from collections import Counter
import hashlib
from itertools import combinations
import json
from pathlib import Path
import sys

from trace_mru import HEAP, MODULE, NODES, fixture
from trace_probe_route import Routes
from trace_route_requests import Oracle, Reservation

# Independent decoding of field operations used by this one revision. Each
# pair is a bit shift and the unshifted mask. No command is sent to hardware.
TRIGGER = {
    1: (0, 127), 3: (8, 1), 4: (9, 1), 6: (12, 1), 7: (13, 1),
    8: (14, 1), 9: (15, 1), 10: (16, 3), 11: (18, 1),
    13: (21, 1), 14: (22, 1),
}
OUTPUT = {1: (0, 127), 3: (8, 1), 4: (9, 1), 6: (11, 7)}
FIELDS = {
    **dict.fromkeys(range(5), TRIGGER),
    **dict.fromkeys(range(5, 16), OUTPUT),
    31: {7: (16, 4095)},
    37: {0: (0, 0xFFFFFFFF)},
}
ADDRESS = {
    **{i: 0x20A50 + 4 * i for i in range(5)},
    **{i: 0x20A0C + 4 * (i - 5) for i in range(5, 16)},
    31: 0x20B1C, 37: 0x20A08,
}


def field(k, v):
    i, op = k & 0x7FFFFFF, k >> 27
    shift, mask = FIELDS[i][op]
    assert 0 <= v <= mask
    return i, op, mask << shift, v << shift


def flatten(commands):
    return [action for selector in commands for action in selector]


def update(digest, *record):
    digest.update(json.dumps(record, separators=(",", ":")).encode("ascii") + b"\n")


class Fabric(Routes):
    """Check the guest's descriptor array, its 32-bit shadows and dirty bits."""

    def __init__(self, rows):
        super().__init__(rows)
        q = self.q
        # Constructors 9909/9885. Descriptors 35, 36 and 38 are shorter,
        # so assuming a fixed stride for the TDC arm object would be wrong.
        base = q.cross + 0x818
        self.table = q.g(base + 0x30)
        assert self.table == q.cross + 0x690 and q.g(base + 0x38, 4) == 43
        assert q.g(base + 0x20) == 0
        for i, address in ADDRESS.items():
            h = self.point(i)
            assert h == q.cross + (0x5B0 if i == 37 else 8 + 40 * i)
            assert (q.g(h + 8, 4), q.g(h + 12, 4), q.g(h + 24)) == (address, i, base)
            self.invoke(h, 0x18, q.status, 0)
        # Normalize constructor dirtiness on these 18 objects only. The bus
        # starts with no outstanding changes on the handles used in this test.
        assert q.section() == [("W", ADDRESS[i], 0) for i in [*range(4, 16), 37]]
        self.initial = {i: 0x4000 if i < 4 else 15 if i == 31 else 0 for i in FIELDS}
        assert self.state() == self.initial and not self.dirty()
        self.bus = q.bus.copy()
        self.image = bytes(q.u.mem_read(q.cross, 0x860))

    def point(self, i):
        assert i in ADDRESS
        return self.q.g(self.table + 0x30 + i * 8)

    def state(self):
        return {i: self.q.g(self.point(i) + 16, 4) for i in FIELDS}

    def dirty(self):
        flags = bytes(self.q.u.mem_read(self.table, 43))
        assert set(flags) <= {0, 1}
        return {i for i in FIELDS if flags[i]}

    def fresh(self):
        assert not self.q.section() and not self.dirty()
        self.q.u.mem_write(self.q.cross, self.image)
        self.q.bus = self.bus.copy()

    def commit(self, commands):
        # Order by first appearance in this list. Repeated changes before a
        # commit can still make the handle dirty when the last value matches.
        q = self.q
        expected = self.state()
        changed, touched = set(), {}
        for k, v in commands:
            i, op, mask, bits = field(k, v)
            h = touched[i] = self.point(i)
            value = expected[i] & ~mask | bits
            if value != expected[i]:
                changed.add(i)
            self.invoke(h, 0x30, op, v, q.status)
            assert q.g(h + 16, 4) == value and not q.section()
            expected[i] = value
        assert self.dirty() == changed
        for h in touched.values():
            self.invoke(h, 0x18, q.status, 0)
        got = q.section()
        assert got == [("W", ADDRESS[i], expected[i]) for i in touched if i in changed]
        assert self.state() == expected and not self.dirty()
        return [(hex(a), hex(v)) for _, a, v in got]

    def masks(self):
        # Exercise every field/value from the actions against complementary
        # shadow seeds, independently of the values left by initialization.
        cases = set()
        for _, undo, choices in self.rows[6:]:
            for ops in [undo, *choices.values()]:
                cases.update(ops)
        for k, v in sorted(cases):
            i, op, mask, bits = field(k, v)
            for seed in (0, 0xFFFFFFFF):
                self.fresh()
                h = self.point(i)
                self.q.p(h + 16, seed, 4)
                self.invoke(h, 0x30, op, v, self.q.status)
                assert self.q.g(h + 16, 4) == (seed & ~mask | bits)
                assert not self.q.section()
                # Test seeds only live in this guest shadow. Do not commit.
                self.q.u.mem_write(self.q.cross, self.image)
        return len(cases)


def options(fabric):
    digest = hashlib.sha256()
    counts = Counter()
    repeated = []
    sources = []
    for row, (dst, undo, choices) in enumerate(fabric.rows[6:], 6):
        for j, ((src, inv), ops) in enumerate(choices.items()):
            sources.append((row, j, src, inv, dst, ops))
            fabric.fresh()
            initial = fabric.commit(ops)
            again = fabric.commit(ops)
            release = fabric.commit(undo)
            assert not fabric.commit(undo)
            if again:
                assert 9 <= row <= 15 and src in (23, 24)
                assert ops == [((1 << 27) + row - 3, v) for v in (src + 67, 1)]
                assert again == initial == [(hex(ADDRESS[row - 3]), "0x1")]
                repeated.append((row, src))
            counts["setWrites"] += len(initial)
            counts["repeatWrites"] += len(again)
            counts["releaseWrites"] += len(release)
            counts["retainedShadows"] += fabric.state() != fabric.initial
            update(digest, row, j, src, inv, dst, initial, again, release)
    assert len(sources) == 424 and len(repeated) == 14
    assert (counts["setWrites"], counts["repeatWrites"], counts["releaseWrites"]) == (488, 14, 401)
    return sources, dict(entries=len(sources), **counts, repeated=repeated, sha256=digest.hexdigest())


def walk(fabric, guest, oracle):
    """Compare per-selector and per-path commits, undo in reverse hop order."""
    digest = hashlib.sha256()
    counts = Counter()
    choices = [list(inputs.values()) for _, _, inputs in fabric.rows]
    for a in NODES:
        for b in NODES:
            if a == b:
                continue
            for inv in (0, 1):
                if oracle.minimum(a, b, inv, {}) is None:
                    continue  # All rejected requests are checked in trace_route_requests.
                guest.clear()
                route = oracle.verify(guest, a, b, inv, 1, {})
                path = route["selectors"]
                if any(row < 6 for row, _ in path):
                    assert all(row < 6 for row, _ in path)
                    counts["clockExcluded"] += 1
                    continue
                select = [choices[r][i] for r, i in path]
                undo = [fabric.rows[r][1] for r, _ in reversed(path)]
                fabric.fresh()
                active = [fabric.commit(ops) for ops in select]
                before = fabric.state()
                released = [fabric.commit(ops) for ops in undo]
                after = fabric.state()
                fabric.fresh()
                first = fabric.commit(flatten(select))
                assert before == fabric.state()
                last = fabric.commit(flatten(undo))
                assert after == fabric.state()
                counts["paths"] += 1
                counts["inverted"] += inv
                counts["differentApplyWriteCounts"] += len(first) != sum(map(len, active))
                counts["differentReleaseWriteCounts"] += len(last) != sum(map(len, released))
                counts["retainedShadows"] += after != fabric.initial
                update(digest, a, b, inv, path, active, released, first, last)
    assert counts["paths"] == 1004 and counts["clockExcluded"] == 13
    assert counts["differentApplyWriteCounts"] == 168 and counts["differentReleaseWriteCounts"] == 0
    return dict(**counts, sha256=digest.hexdigest())


def overlap(fabric, guest, oracle, sources):
    """Look for shared fields in distinct selectors even for valid graph edges."""
    counts = Counter()
    conflicts = Counter()
    for first, other in combinations(sources, 2):
        if first[0] == other[0]:
            continue
        counts["pairs"] += 1
        left, right = dict(first[-1]), dict(other[-1])
        shared = left.keys() & right.keys()
        if not shared:
            continue
        if all(left[k] == right[k] for k in shared):
            counts["sameValue"] += 1
            continue
        r, u = first[0], other[0]
        assert 19 in (r, u) and all((k & 0x7FFFFFF) == 3 for k in shared)
        assert first[2] == 64 or other[2] == 64
        conflicts[r, u] += 1
        orders = []
        for pair in ((first, other), (other, first)):
            guest.clear()
            used = {}
            fabric.fresh()
            for selector, j, src, inv, dst, ops in pair:
                route = oracle.verify(guest, src, dst, inv, 1, used)
                assert route["selectors"] == [[selector, j]]
                fabric.commit(ops)
            orders.append(fabric.state())
        assert {k for k in FIELDS if orders[0][k] != orders[1][k]} == {3}
        counts["orderDependent"] += 1
    assert conflicts == {(18, 19): 27, (19, 20): 27, (19, 21): 27}
    assert counts["sameValue"] == 186
    return dict(**counts, selectorPairs=[[*p, n] for p, n in sorted(conflicts.items())],
                address=hex(ADDRESS[3]))


def both_orders(fabric, guest, oracle):
    """Free the graph separately from the DSF shadows between experiments."""
    results = []
    for order, expected in (
        ((39, 40), [0x120, 0x20, 0x2322, 0x2022]),
        ((40, 39), [0x2322, 0x2022, 0x2120, 0x2020]),
    ):
        fabric.fresh()
        history = []
        for src in order:
            guest.clear()
            path = oracle.verify(guest, src, 2, 0, 1, {})
            assert path["selectors"] == [[9, src - 21]]
            _, release, choices = fabric.rows[9]
            for ops in (choices[src, 0], release):
                emitted = fabric.commit(ops)
                output = fabric.state()[6]
                assert (hex(ADDRESS[6]), hex(output)) in emitted
                history.append(output)
        assert history == expected
        results.append(dict(sourceOrder=list(order), enabledThenReleased=list(map(hex, history))))
    return results


def trace(directory):
    x, names, edges, rows, through, _ = fixture(directory)
    assert names["StartTrigger"] == 39 and names["ReferenceTrigger"] == 40
    assert names["PXI_Trig0"] == 2
    fabric = Fabric(rows)
    guest = Reservation(x)
    oracle = Oracle(edges, rows, through)
    n = fabric.masks()
    assert n == 501
    entries, single = options(fabric)
    paths = walk(fabric, guest, oracle)
    aliases = overlap(fabric, guest, oracle, entries)
    history = both_orders(fabric, guest, oracle)
    guest.clear()
    assert guest.image == bytes(x.u.mem_read(HEAP, guest.floor - HEAP))
    return dict(
        hardwareAccess=False,
        arbitrationTested=False,
        commitOrder="test harness",
        mruSHA256=MODULE,
        distinctFieldValues=n,
        selectors=single,
        requests=paths,
        sharedFields=aliases,
        pxiTrig0=history,
    )


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: trace_route_fields.py <NI package directory>")
    print(json.dumps(trace(Path(sys.argv[1])), indent=2))
