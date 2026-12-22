"""Replay completed Buffer readout in NI 26.8, without PCI or live data.

The source and receiver use previously captured full-rate timing coordinates.
The other four slots stress the two boundaries of the aperture. The NI setup,
allocation and fetch routines operate on virtual memory. No timing measurement
or hardware bandwidth is inferred from these traces.
"""
from hashlib import sha256
import gc
import json
from pathlib import Path
import sys

from trace_capture import fetch
from trace_depth import seeks, PRE, POST, SPAN, KEEP, SIZE, STEP, COUNT
from trace_full_rate import build
from trace_windows import allocation


BLOCK = STEP * 16
CREDIT = BLOCK + 256
READS = COUNT // 16
SHORT = 16640
BORDER = KEEP + 128


def sources():
    evidence = Path(__file__).resolve().parents[1] / "docs/v82-shared/v82-session.json"
    pair = json.loads(evidence.read_bytes())["sharedReference"]
    assert pair["verified"]
    for role in ("source", "receiver"):
        for slot, (segment, anchor) in enumerate(zip(pair[role+"Events"]["segments"], pair[role+"Windows"])):
            old = seeks(segment, anchor)
            first = (int(segment["referenceMinusStart"])*8 - PRE)*8
            stop = int(segment["stopCount"])*64
            yield role, slot, first, stop, old
    for start, label in ((0, "minimum"), (SPAN-BORDER, "maximum")):
        for slot in (0, 1):
            old = [start+min(i*STEP, BORDER-SIZE) for i in range(COUNT)]
            yield label, slot, start + 64*slot, start + BORDER, old


def layout(first, stop, old):
    base = first//128*128
    assert 0 <= first <= base+64 and first % 64 == 0
    assert base+BORDER <= stop <= SPAN and stop % 64 == 0
    assert len(old) == COUNT == READS*16
    starts = [base+min(i*BLOCK, BORDER-CREDIT) for i in range(READS)]
    assert [a+CREDIT-b for a, b in zip(starts, starts[1:])] == [256]*41+[16256]
    assert starts[0] == base and starts[-1]+CREDIT == base+BORDER
    # Each of the 688 old read intervals, including its discarded overlap,
    # is contained in the corresponding group of sixteen.
    for i, seek in enumerate(old):
        pos = starts[i//16]
        assert pos <= seek < seek+SIZE <= pos+CREDIT <= stop
    anchor = base+(PRE-1024)*8
    assert any(pos <= anchor and anchor+SHORT <= pos+CREDIT for pos in starts)
    return [(anchor, SHORT)] + [(s, CREDIT) for s in starts]


def check_fetch(ops, base, span, offset, size):
    assert len(ops) == 29
    writes = [(k, v) for op, k, v in ops if op == "W"]
    assert writes == [
        (0x24818, 512), (0x24800, 1), (0x24800, 512),
        (0x2101c, base), (0x21020, base+span), (0x21018, base+offset),
        (0x24800, 4), (0x24800, 0), (0x24810, size), (0x24800, 256),
        (0x21088, 16), (0x24800, 0), (0x24800, 512), (0x21088, 32)
    ]


def pair_layout(first, stop, old):
    # Three equal transactions. Together they cover the same byte
    # interval as all 688 original frames, including their overlaps.
    base = first//128*128
    assert first-base in (0, 64) and base+BORDER <= stop <= SPAN and stop % 64 == 0
    assert len(old) == COUNT and old[0] == base and old[-1]+SIZE == base+BORDER
    assert all(a < b <= a+SIZE for a, b in zip(old, old[1:]))
    starts = [base, base+7040000, base+BORDER-7040256]
    assert [a+7040256-b for a, b in zip(starts, starts[1:])] == [256, 896]
    anchor = base+(PRE-1024)*8
    assert starts[1] <= anchor and anchor+SHORT <= starts[1]+7040256
    return [(anchor, SHORT)] + [(s, 7040256) for s in starts]


def verify(pair=False):
    credit, request, allocated = (7040256, 880000, 8388608) if pair else (CREDIT, 61440, 524288)
    records = []
    for role, slot, first, stop, old in sources():
        plan = (pair_layout if pair else layout)(first, stop, old)
        q, setup = build(1, SPAN, POST, PRE)
        assert ("W", 0x20290, 160000) in setup and ("W", 0x20298, 170001) in setup
        expected = [("allocated", allocated), ("supplied", credit), ("format", 2, 4)]
        allocated_plan = allocation(q, request)
        assert allocated_plan == expected, allocated_plan
        base = slot * SPAN
        digest = sha256()
        total_ops = 0
        for offset, size in plan:
            assert offset % 128 == 0 and 0 <= offset <= stop-size
            # Four signed 16-bit words per group. The extra 256 bytes of
            # allocation and credit are never requested as additional points.
            points = (size-256)//8
            cursor = offset//8
            ops = fetch(size, points=points, records=2, index=slot, slot_bytes=SPAN,
                        window=(q, cursor, cursor+points))["ops"]
            check_fetch(ops, base, SPAN, offset, size)
            digest.update(json.dumps(ops, separators=(",", ":")).encode())
            total_ops += len(ops)
        records.append(dict(case=role, slot=slot, first=first, written=stop, witness=plan[0][0],
                            firstSeek=plan[1][0], lastSeek=plan[-1][0], reads=len(plan),
                            operations=total_ops, traceSHA256=digest.hexdigest()))
        del q
        gc.collect()
    assert len(records) == 8
    return dict(driver="26.8", virtual=True, physicalDMA=False, hardwareWrites=0, speedMeasured=False,
                slotBytes=SPAN, creditBytes=credit, allocationBytes=allocated, retainedBytesPerRecord=KEEP,
                legacyReadsPerRecord=1+COUNT, readsPerRecord=4 if pair else 1+READS, records=records)


def segments(path):
    from trace_segmented import controller, positions
    from verify_manual import read_file, centered_header
    from verify_buffer_pages import segment_pages

    with path.open("rb") as f:
        context = {}
        blocks = []
        report = read_file(f, context=context, retain=blocks)
        f.seek(0)
        receipt = centered_header(f, b"SD200M01")[-1]
    n = report["receipt"]["fields"]["InputRecords"]
    assert len(blocks) == n
    retained = sha256()
    for data in blocks:
        retained.update(data)
    del blocks, data
    assert context["origin"] == "directDMA" and n in (4, 8, 16) and len(receipt) == 50+7*n
    packet = receipt[44+2*n:44+6*n]
    assert [x >> 61 for x in packet] == [2, 3, 7, 4]*n
    rows = []
    for i in range(n):
        start, ref, sync, stop = [v & ((1 << 61)-1) for v in packet[4*i:4*i+4]]
        assert ref == sync == report["referenceTicks"][i]
        rows.append([0, ref, 0, start, ref, stop*8])
    q, setup = controller(n, False)
    first = positions(q, n, False, packet, rows)
    assert first == context["first"]
    span = (1 << 29)//n
    digest, addresses = sha256(), sha256()
    reads = wraps = 0
    for i, (begin, row) in enumerate(zip(first, rows)):
        if i:
            q, config = controller(n, False)
            assert setup == config
        assert allocation(q, 61440) == [("allocated", 524288), ("supplied", CREDIT), ("format", 2, 4)]
        assert allocation(q, 3840)[1] == ("supplied", SIZE)
        assert allocation(q, 2048)[1] == ("supplied", SHORT)
        wraps += int(begin*8 % span + KEEP > span)
        requests = segment_pages(begin*8, row[5]*8, span)
        for page in requests:
            for logical, size, skip, keep, parts in page:
                points = (size-256)//8
                for offset, _, _ in parts:
                    assert offset%128 == 0 and offset+size <= span
                    cursor = offset//8
                    ops = fetch(size, points=points, records=n, index=i, slot_bytes=span,
                                window=(q, cursor, cursor+points))["ops"]
                    check_fetch(ops, i*span, span, offset, size)
                    addresses.update(offset.to_bytes(4, "little")+size.to_bytes(4, "little"))
                    digest.update(json.dumps(ops, separators=(",", ":")).encode())
                    reads += 1
        del q
        gc.collect()
        print(path.name, "record", i+1, "reads", reads, file=sys.stderr, flush=True)
    assert 60*n <= reads <= 63*n
    return dict(card=context["name"], sourceVersion=context["version"], sourceBandMHz=report["receipt"]["bandMHz"],
                bodySHA256=report["summary"]["bodySHA256"], slotBytes=span, records=n,
                wraps=wraps, originalReads=report["summary"]["physicalReads"], reads=reads, operations=29*reads,
                addressSHA256=addresses.hexdigest(), operationsSHA256=digest.hexdigest(),
                retainedSHA256=retained.hexdigest())


if __name__ == "__main__":
    if __debug__ and len(sys.argv) >= 4 and sys.argv[2] == "--segments":
        files = [segments(Path(p)) for p in sys.argv[3:]]
        result = dict(comparison="virtual", throughputMeasured=False, allocationBytes=524288,
                      creditBytes=CREDIT, retainedBytesPerRecord=KEEP, sessions=files)
    elif __debug__ and len(sys.argv) == 3 and sys.argv[2] == "--pair":
        result = verify(pair=True)
    elif __debug__ and len(sys.argv) == 2:
        result = verify()
    else:
        raise SystemExit("usage: trace_buffer_window.py NI_LINUX_DIRECTORY [--pair | --segments FILE ...]")
    print(json.dumps(result, sort_keys=True, indent=2))
