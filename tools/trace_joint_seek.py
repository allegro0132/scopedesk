"""Compare NI's k717 seek and read sequence at a rejected joint page.

The bootstrap and address come from the failed session. All controller
readings supplied here are artificial. This program cannot recover the
missing response or issue a command to a real device.
"""
from base64 import b64decode
import json
from pathlib import Path
import struct
import sys

from trace_capture import fetch
from trace_segmented import controller, positions, expected, allocation
from verify_desk_pages import audit


def run(folder):
    observation = audit(folder)["stop"]
    evidence = json.loads((folder / "AB-rejected-2.json").read_bytes())["evidence"]["b"]
    tdcs = struct.unpack_from("<II", b64decode(evidence["table"]["numeric"], validate=True), 8040)
    packet = evidence["words"][128:144]
    slots = {k: [] for k in (2, 3, 4, 7)}
    for word in packet:
        tag, value = divmod(word, 1 << 61)
        slots[tag].append(value)
    assert slots[3] == observation["referenceTicks"][1]
    rows = [[0, slots[3][i], 0, slots[2][i], slots[7][i], slots[4][i]*8] for i in range(4)]
    q, _ = controller(4, False, tdc=tdcs)
    first = positions(q, 4, False, packet, rows, tdc=tdcs)
    assert first == observation["firstGroups"][1]
    span = 1 << 27
    reads = [request for slot in range(4) for request in expected(span, slot, first[slot], rows[slot][-1])]
    attempt = observation["attemptedReads"][1]
    request, base, parts = reads[attempt-1]
    frame, part, lower, upper, seek, length, skip, take = request
    assert parts == 1 and not part and not skip and take == length
    assert [lower // span, frame, seek, length] == [3, observation["localIndex"], observation["address"], 30976]
    assert len(reads) == observation["plannedReads"][1]
    q, _ = controller(4, False, tdc=tdcs)
    assert allocation(q, 3840)[1] == ("supplied", length)
    start = base // 8
    results = []
    for status in (0x13, 0x53, 0x93, 0xd3):
        for confirm in (0x13, 0x53, 0x93, 0xd3):
            ops = fetch(length, seek_status=status, seek_confirm=confirm, points=3840,
                        records=4, index=3, slot_bytes=span, window=(q, start, start+3840))["ops"]
            assert len(ops) == 29
            addr = [(a,v) for op,a,v in ops if op == "W" and 0x21018 <= a <= 0x21020]
            assert addr == [(0x2101c,lower), (0x21020,upper), (0x21018,seek)]
            assert [v for op,a,v in ops if op == "R" and a == 0x21030] == [status, confirm]
            results.append([status, confirm])
    return dict(virtual=True, responseRecorded=False, triggerChoice=observation["triggerChoice"],
                version=observation["version"], card="B", slots=4, firstGroups=first, attempt=attempt,
                startGroup=start, slotBytes=span, localIndex=frame, windowBytes=length, address=seek,
                programmed=addr, simulatedResponses=results, operationsPerFetch=len(ops))


if __name__=="__main__":
    if not __debug__ or len(sys.argv)!=3:
        sys.exit("usage: python tools/trace_joint_seek.py NI_DIRECTORY SESSION")
    print(json.dumps(run(Path(sys.argv[2])), indent=2))
