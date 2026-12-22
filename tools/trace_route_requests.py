"""Check Tomic route requests and selector ownership with the NI-MRU guest.

This exercises one card's in-memory allocator, not a device transaction.
Arguments, node IDs and signal senses are local fixtures. No driver, kernel
module, service or hardware is started. See docs/routing-mru.md.
"""

import argparse
from collections import Counter
from heapq import heappush, heappop
import json
from pathlib import Path
import struct

from trace_mru import HEAP, MODULE, NODES, PACKAGE, fixture


def symbol(index):
    return f"nimru2k{index:07}"


class Reservation:
    """Execute NI 1931 -> 1949 + 1095 in the isolated guest.

    NI 1890 and 1698 initialize the topology view and all three reservation
    arrays. The range validator (1925 -> 2275) sees a fixture with the
    already-decoded topology, rather than a live device or a resource pool.
    """

    def __init__(self, x):
        self.x = x
        view = x.alloc(0x80)
        self.graph = graph = x.alloc(0x100)
        x.call(symbol(1890), view, x.t, 0, x.status)
        x.call(symbol(1698), graph, view, 0, x.status)
        assert x.word(x.status + 8) == 0 and x.get(graph) == x.t and x.word(graph + 0x98) == 71
        self.pointers = [x.get(graph + k) for k in (0x78, 0xA0, 0xC0)]
        self.empty = self.arrays()
        # The GraphState decoded for the snapshot API has a different
        # placeholder at index zero. There is no route through index zero.
        for i, (a, data) in enumerate(zip(self.pointers, self.empty)):
            assert x.allocs[a] == 71 * 4
            original = bytes(x.u.mem_read(x.get(x.h + i * 8), 71 * 4))
            assert data[4:] == original[4:]
        self.manager = x.alloc(0x68)
        device = x.alloc(0x1A0)
        x.put(self.manager + 0x48, device)
        x.put(device + 0x178, x.t)
        self.floor = x.heap
        self.allocations = x.allocs.copy()
        self.freed = x.freed.copy()
        self.image = bytes(x.u.mem_read(HEAP, self.floor - HEAP))

    def arrays(self):
        return tuple(bytes(self.x.u.mem_read(a, 71 * 4)) for a in self.pointers)

    def restore(self, data):
        for a, buf in zip(self.pointers, data, strict=True):
            assert len(buf) == 71 * 4
            self.x.u.mem_write(a, buf)

    def clear(self):
        self.restore(self.empty)
        # Each call produces its own transient result tree. Begin a new
        # batch only after checking that no state escaped into the fixture.
        x = self.x
        if x.heap - self.floor >= 0x400000:
            assert self.image == bytes(x.u.mem_read(HEAP, self.floor - HEAP))
            assert x.freed & self.allocations.keys() == self.freed
            x.u.mem_write(self.floor, bytes(x.heap - self.floor))
            x.heap = self.floor
            x.allocs = self.allocations.copy()
            x.freed = self.freed.copy()

    def vector(self, data):
        return self.x.blob(struct.pack("<QQQ", 1, 1, self.x.blob(data)))

    def read_vector(self, a, fmt):
        x = self.x
        cap, n, buf = (x.get(a + k) for k in (0, 8, 16))
        assert 1 <= n <= cap <= 71 and buf not in x.freed
        assert x.allocs[buf] == cap * struct.calcsize(fmt)
        return list(struct.iter_unpack(fmt, x.u.mem_read(buf, n * struct.calcsize(fmt))))

    def request(self, src, dst, first, second):
        x = self.x
        assert src in NODES and dst in NODES and src != dst
        assert first in (0, 1) and second in (0, 1)
        inp = self.vector(struct.pack("<IIB55x", src, 0, first))
        targets = self.vector(struct.pack("<I", dst))
        out = x.alloc(0x80)
        x.call(symbol(1808), out)
        x.call(symbol(1931), self.manager, inp, targets, second, out, self.graph, x.status)
        assert x.word(x.status + 8) == 0
        root = x.get(out + 0x58)
        if not root:
            return None
        assert x.allocs[root] == 0xB8 and root not in x.freed
        assert x.get(root) == (out + 0x50) | 1
        assert x.get(root + 8) == x.get(root + 16) == 0
        assert x.word(root + 0x18) == dst and x.word(root + 0xB0) == 1
        path = [n for n, in self.read_vector(root + 0x98, "<I")][::-1]
        assert path[0] == src and path[-1] == dst and len(set(path)) == len(path)
        # One tuple per hop: component family, member, option, ordinal.
        commands = self.read_vector(root + 0x50, "<4I")
        return path, x.word(root + 0xB4), commands


class Oracle:
    """Independent minimum cost with fixed predecessors and option indices."""

    def __init__(self, edges, rows, through):
        self.through = through
        self.rows = rows
        self.card = {node: [] for node in NODES}
        self.edges = {}
        self.indices = {}
        for a, b, cost, row in edges:
            dst, _, choices = rows[row]
            assert (a, b) not in self.edges and b == dst and (a, 0) in choices and cost > 0
            self.edges[a, b] = cost, row
            self.card[a].append((b, cost))
        for i, (b, _, choices) in enumerate(rows):
            for index, (a, inv) in enumerate(choices):
                assert self.edges[a, b][1] == i
                assert (a, b, inv) not in self.indices
                # All four switchable inversions terminate a route. A
                # path cannot invert in a hidden intermediate selector.
                assert not inv or b not in through
                self.indices[a, b, inv] = index

    def minimum(self, src, dst, inv, used):
        scores = {src: 0}
        queue = [(0, src)]
        while queue:
            cost, n = heappop(queue)
            if cost != scores[n]:
                continue
            if n == dst:
                return cost
            if n != src and n not in self.through:
                continue
            for v, w in self.card[n]:
                index = self.indices.get((n, v, inv if v == dst else 0))
                if index is None or (v in used and used[v][:2] != (n, index)):
                    continue
                if v not in scores or cost + w < scores[v]:
                    scores[v] = cost + w
                    heappush(queue, (cost + w, v))
        return None

    def verify(self, guest, src, dst, first, second, used):
        # The two fixture bits enter at separate ABI positions. A match
        # requests inversion. Neither is an analog edge slope.
        inverted = int(first == second)
        cost = self.minimum(src, dst, inverted, used)
        before = guest.arrays()
        got = guest.request(src, dst, first, second)
        assert bool(got) == (cost is not None), (src, dst, inverted, used, cost, got)
        if got is None:
            assert guest.arrays() == before
            return None
        path, total, commands = got
        assert all(n in self.through for n in path[1:-1])
        assert total == cost == sum(self.edges[a, b][0] for a, b in zip(path, path[1:]))
        assert len(commands) == len(path) - 1
        expected = [bytearray(buf) for buf in before]
        selectors = []
        for hop, (a, b) in enumerate(zip(path, path[1:]), 1):
            selector = self.edges[a, b][1]
            group = int(selector >= 6)
            option = self.indices[a, b, inverted if b == dst else 0]
            assert commands[hop - 1] == (group, selector - 6 * group, option, hop)
            assert b not in used or used[b][:2] == (a, option)
            old_count = used[b][2] if b in used else 0
            used[b] = a, option, old_count + 1
            for buf, value in zip(expected, used[b], strict=True):
                struct.pack_into("<I", buf, b * 4, value)
            selectors.append([selector, option])
        assert guest.arrays() == tuple(expected)
        return dict(nodes=path, selectors=selectors, cost=cost)



def sweep(guest, oracle):
    counts = Counter()
    pairs = 0
    for src in NODES:
        for dst in NODES:
            if src == dst:
                continue
            pairs += 1
            for inv in (0, 1):
                guest.clear()
                route = oracle.verify(guest, src, dst, inv, 1, {})
                guest.clear()
                other = oracle.verify(guest, src, dst, 1 - inv, 0, {})
                assert route == other
                if route is not None:
                    counts[inv, len(route["selectors"])] += 1
    assert counts == {(0, 1): 433, (0, 2): 361, (0, 3): 53, (1, 1): 4, (1, 2): 113, (1, 3): 53}
    return dict(
        directedPairs=pairs,
        requests=pairs * 4,
        nonInvertedByHopCount=[counts[0, n] for n in (1, 2, 3)],
        invertedByHopCount=[counts[1, n] for n in (1, 2, 3)],
    )


def ownership(guest, oracle):
    counts = Counter()
    redirects = Counter()
    for row, (dst, _, choices) in enumerate(oracle.rows):
        for i, (src, first) in enumerate(choices):
            guest.clear()
            used = {}
            initial = oracle.verify(guest, src, dst, first, 1, used)
            assert initial["selectors"] == [[row, i]]
            snapshot = guest.arrays()
            for j, (other, second) in enumerate(choices):
                guest.clear()
                guest.restore(snapshot)
                held = used.copy()
                result = oracle.verify(guest, other, dst, second, 1, held)
                if i == j:
                    assert result == initial and held == {dst: (src, i, 2)}
                    counts["reused"] += 1
                elif src == other:
                    assert not result and held == used and first != second
                    counts["oppositeInversionRejected"] += 1
                elif result:
                    assert len(result["selectors"]) >= 2 and held[dst] == (src, i, 2)
                    counts["differentSourceViaExistingInput"] += 1
                    redirects[src] += 1
                else:
                    assert held == used
                    counts["differentSourceRejected"] += 1
    assert counts == dict(
        reused=437,
        oppositeInversionRejected=8,
        differentSourceViaExistingInput=319,
        differentSourceRejected=10339,
    )
    return dict(
        orderedPairs=sum(counts.values()),
        **counts,
        redirectsByPenultimateNode=[[i, n] for i, n in sorted(redirects.items())],
    )


def scenarios(guest, oracle):
    """Separate guest states per card. Rejected requests do not own resources."""
    result = {}
    cases = {
        "sharedStartA": [(57, 39), (39, 2), (40, 2), (57, 39, 1)],
        "sharedReferenceA": [(40, 2), (39, 2)],
        "receiverB": [(2, 39), (2, 40), (2, 40), (2, 40, 1)],
        "receiverInverted": [(2, 39, 1), (2, 40, 1), (2, 39), (2, 40)],
        "frequency": [(36, 13), (51, 13), (36, 40), (51, 40)],
        "tone": [(51, 13), (36, 13), (51, 40), (36, 40)],
        "viaStretchedResource": [(63, 69), (36, 40), (36, 40, 1)],
        "clock": [(10, 46), (46, 11), (10, 11), (10, 45)],
        "differentJacks": [(45, 61), (45, 13), (36, 13, 1)],
        "analog": [(41, 43), (41, 40)],
    }
    for name, requests in cases.items():
        guest.clear()
        used = {}
        result[name] = []
        for case in requests:
            a, b, inv = case if len(case) == 3 else (*case, 0)
            selected = oracle.verify(guest, a, b, inv, 1, used)
            result[name].append(dict(start=a, end=b, inverted=bool(inv), path=selected))
    return result


def trace(directory):
    x, names, edges, rows, through, _ = fixture(directory)
    guest = Reservation(x)
    oracle = Oracle(edges, rows, through)
    assert len(oracle.indices) == 437
    assert names["StartTrigger"] == 39 and names["ReferenceTrigger"] == 40
    plans = scenarios(guest, oracle)
    empty = sweep(guest, oracle)
    held = ownership(guest, oracle)
    guest.clear()
    assert guest.image == bytes(x.u.mem_read(HEAP, guest.floor - HEAP))
    return dict(
        hardwareAccess=False,
        deviceTransactions=False,
        package=PACKAGE,
        kernelSHA256=MODULE,
        empty=empty,
        occupied=held,
        scenarios=plans,
    )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    print(json.dumps(trace(parser.parse_args().directory), indent=2))
