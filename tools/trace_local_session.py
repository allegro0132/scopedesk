"""Check a complete local 16-record recording against NI-SCOPE 26.8.

Use only verified saved timestamps and pages. The emulator issues fetches
on a virtual bus. This is a layout comparison, not another acquisition.
"""
from hashlib import sha256
import json
from pathlib import Path
import sys

from verify_input import centered_header
from verify_manual import read_file

N = 16
MASK = (1 << 61) - 1
SPAN = (1 << 29) // N


def saved(path, card, version, reference):
    with path.open("rb") as handle:
        context = {}
        proof = read_file(handle, context=context)
        assert context["version"] == version and context["name"] == card
        assert context["origin"] == "directDMA"
        assert proof["receipt"] == reference["report"]
        assert proof["receipt"]["fields"]["InputRecords"] == N
        handle.seek(0)
        _, summary, _, _, _, _, _, _, _, receipt = centered_header(handle, b"SD200M01")
        assert summary == reference["recording"]

    packet = receipt[44 + 2*N:44 + 6*N]
    assert [w >> 61 for w in packet] == [2, 3, 7, 4] * N
    assert [w & MASK for w in packet[1::4]] == proof["referenceTicks"]
    rows = []
    for i in range(N):
        start, ref, echo, stop = [w & MASK for w in packet[4*i:4*i+4]]
        assert 0 < start < ref == echo and 170001 <= stop - (ref-start) <= 170009
        assert not rows or start - rows[-1][1] >= 170001
        rows.append([0, ref, 0, start, ref, stop*8])
    return summary, packet, rows, context["first"]


def verify(root, executable, version, full):
    from trace_segmented import controller, positions, walk

    report = json.loads((Path(__file__).resolve().parents[1] / f"docs/v{version}-session.json").read_bytes())
    assert report["probeVersion"] == version and report["manuals"]
    results = {}
    for card, reference in report["manuals"].items():
        assert card in ("A", "B")
        summary, packet, rows, first = saved(root / f"v{version}-{card}.pxmanual", card, version, reference)
        q, ops = controller(N, False)
        assert len(ops) == 319
        starts = positions(q, N, False, packet, rows)
        assert starts == first
        checks = walk(q, N, False, packet, rows, starts, executable, full)
        assert checks["dmaCalls"] == summary["physicalReads"]
        assert checks["splitFrames"] == summary["splitWindows"]
        assert checks["dmaCalls"] - checks["splitFrames"] == 11024
        assert not full or checks["fetches"] == checks["dmaCalls"]
        results[card] = dict(bodySHA256=summary["bodySHA256"], configuration=len(ops),
                             configurationSHA256=sha256(json.dumps(ops, separators=(",", ":")).encode()).hexdigest(),
                             firstGroups=starts, wrapBytes=[max(0, row[5]*8-SPAN) for row in rows],
                             state14After=[i+1 for i in range(N-1) if reference["report"]["words"][8] & (1 << (16+i))],
                             **checks)
    return dict(source=f"v{version}-saved-local", comparison="virtual", records=N, slotBytes=SPAN,
                allFrames=full, cards=results)


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) not in (5, 6) or sys.argv[5:] not in ([], ["--all"]):
        sys.exit("usage: python tools/trace_local_session.py NI_DIRECTORY VERIFIED_DIRECTORY SEGMENTED_BINARY VERSION [--all]")
    print(json.dumps(verify(Path(sys.argv[2]), sys.argv[3], int(sys.argv[4]), "--all" in sys.argv[5:]), indent=2))
