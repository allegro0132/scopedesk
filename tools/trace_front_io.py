"""Replay the 2-channel Topaz external selectors without a PCI device.

Use a digital REF setup before routing. Its edge bits differ from both
the reset shadow and the MRU inversion selector. No input signal or PLL
is simulated. The fixture checks the pinned NI package digests.
"""
import json
import sys
from pathlib import Path

from trace_mru import fixture
from trace_route_clocks import DSF
from trace_route_fields import Fabric, flatten
from trace_route_requests import Oracle, Reservation
from trace_sync import routing


def replay(directory):
    x, names, edges, rows, through, _ = fixture(directory)
    guest = Reservation(x)
    oracle = Oracle(edges, rows, through)
    fabric = Fabric(rows)
    dsf = DSF()
    choices = [list(inputs.values()) for _, _, inputs in rows]

    def select(a, b):
        guest.clear()
        found = oracle.verify(guest, a, b, 0, 1, {})
        path = found["selectors"]
        assert found["nodes"] == ([a, 69, b] if b == 40 else [a, b])
        return (flatten(choices[r][i] for r, i in path),
                flatten(rows[r][1] for r, _ in reversed(path)))

    receivers, outputs, clocks = [], [], []
    for pin in (0, 1):
        source = 12 + pin
        select(source, 40)
        for edge in (1, 2):
            result = routing(rows, input_mode=1, edge=edge, input_node=source)
            assert result["initial"] == [edge << 16, 0, 15]
            assert not result["pulse"]
            rx = (edge << 16) | (0x110 + pin)
            assert result["writes"] == [("W", 0x20a58, rx), ("W", 0x20b1c, 0x6000f)]
            assert ("W", 0x20e0c, 0x200020) in result["programmed"]
            receivers.append(dict(pin=pin, edge=edge, command=hex(rx)))
        for node in (14, 15, 16, 17, 19, 20, 21):
            apply, release = select(node, source)
            fabric.fresh()
            address, code = hex(0x20a30 + 4*pin), node - 14 + 0x50
            assert fabric.commit(apply) == [(address, hex(code | 0x100))]
            assert fabric.commit(release) == [(address, hex(code))]
            outputs.append(dict(pin=pin, event=node, command=hex(code | 0x100), release=hex(code)))
    for a, b, expected in ((10, 45, 0x10dd), (10, 46, 0x20df), (46, 11, 0x10db)):
        apply, _ = select(a, b)
        got, n, _ = dsf.commit(0x10df, tuple(apply))
        assert got == expected and n == 1, hex(got)
        clocks.append(dict(source=a, destination=b, selected=hex(got)))
    return dict(virtual=True, receivers=receivers, outputs=outputs, clocks=clocks)


if __name__ == "__main__":
    print(json.dumps(replay(Path(sys.argv[1])), indent=2))
