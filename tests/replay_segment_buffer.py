"""Replay previously validated 4/8/16-segment local captures through the
current completed-window reader. No hardware and no output recording.
The old physical proof is never reused for the simulated reads.
"""
from hashlib import sha256
import json
from pathlib import Path
import struct
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_manual import read_file, centered_header
from tools.verify_full_analog import geometry, FRAME, LONG, PAGE, PRE, SLOT, TOTAL, WORDS
from tools.verify_buffer_pages import segment_pages


def source(file, first, written, span):
    # Sort the original physical reads in absolute byte order. Require an
    # uninterrupted measured interval, including both sides of each wrap.
    chunks = []
    for i in range(53):
        raw = file.read(PAGE)
        assert len(raw) == PAGE
        count = 0
        for j in range(13):
            point, size, skip, keep, reads = geometry(first, written, 13*i+j, span)
            cursor = point
            for addr, left, n in reads:
                start = 128 + FRAME*count
                h = struct.unpack_from("<8Q", raw, start)
                assert h[4:7] == (point, size << 32 | addr, keep << 32 | skip)
                chunks.append((cursor-left, raw[start+320:start+320+size]))
                cursor += n
                count += 1
        assert WORDS.unpack_from(raw)[3] == count
    chunks.sort(key=lambda x: x[0])
    start = chunks[0][0]
    flat = bytearray()
    for origin, payload in chunks:
        offset = origin-start
        assert 0 <= offset <= len(flat)
        covered = min(len(payload), len(flat)-offset)
        assert flat[offset:offset+covered] == payload[:covered]
        flat.extend(payload[covered:])
    assert TOTAL+128 <= len(flat) <= TOTAL+128+2*LONG
    return start, flat, len(chunks)


def replay(executable, path):
    with path.open("rb") as f:
        context = {}
        proof = read_file(f, context=context)
        f.seek(0)
        receipt = centered_header(f, b"SD200M01")[-1]
        n = proof["receipt"]["fields"]["InputRecords"]
        assert n in (4, 8, 16) and len(receipt) == 50+7*n
        events = receipt[44+2*n:44+6*n]
        assert [x >> 61 for x in events] == [2, 3, 7, 4]*n
        result = dict(card=context["name"], version=context["version"], source=context["origin"],
                      bandMHz=proof["receipt"]["bandMHz"], segments=n, bytes=n*TOTAL)
        span = 2*SLOT//n
        old = new = turns = extra = 0
        digest, addresses = sha256(), sha256()
        with subprocess.Popen([str(executable), str(n)], stdin=subprocess.PIPE, stdout=subprocess.PIPE) as run:
            try:
                run.stdin.write(struct.pack(f"<{4*n}Q", *events))
                for i in range(n):
                    start, ref, sync, stop = [w&((1 << 61)-1) for w in events[4*i:4*i+4]]
                    first, written = (8*(ref-start)-PRE)*8, stop*64
                    assert ref == sync and first == context["first"][i]*8
                    base, data, length = source(f, first, written, span)
                    turns += int(first%span + TOTAL > span)
                    old += length
                    expected = [(addr, size) for page in segment_pages(first, written, span)
                                for _, size, _, _, reads in page for addr, _, _ in reads]
                    run.stdin.write(struct.pack("<QI", base, len(data)))
                    run.stdin.write(data)
                    run.stdin.flush()
                    codes = run.stdout.read(TOTAL)
                    assert len(codes) == TOTAL and codes == data[first-base:first-base+TOTAL]
                    assert sha256(codes).hexdigest() == proof["summary"]["dataSHA256"][i]
                    digest.update(codes)
                    count, = struct.unpack("<I", run.stdout.read(4))
                    assert 60 <= count <= 63
                    raw = run.stdout.read(8*count)
                    assert list(struct.iter_unpack("<II", raw)) == expected
                    addresses.update(raw)
                    new += count
                    extra += count-60
                run.stdin.close()
                assert not f.read(1) and not run.stdout.read(1) and run.wait() == 0
            finally:
                if run.poll() is None:
                    run.kill()
        assert old == proof["summary"]["physicalReads"]
        result.update(oldReads=old, simulatedReads=new, wraps=turns, splits=extra, sha256=digest.hexdigest(),
                      addressSHA256=addresses.hexdigest())
        return result


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) < 3:
        raise SystemExit("usage: replay_segment_buffer.py [--verify] BUFFER_REPLAY RECORD.pxmanual ...")
    args = sys.argv[1:]
    verify = args[0] == "--verify"
    if verify:
        args.pop(0)
    executable, *files = [Path(p).resolve(strict=True) for p in args]
    expected = []
    if verify:
        doc = Path(__file__).resolve().parents[1]/"docs/segment-buffer-ni.json"
        expected = json.loads(doc.read_bytes())["sessions"]
        assert len(files) == len(expected)
    for i, file in enumerate(files):
        actual = replay(executable, file)
        if verify:
            row = expected[i]
            assert actual["source"] == "directDMA" and row["operations"] == 29*row["reads"]
            for a, b in (("version", "sourceVersion"), ("card", "card"), ("bandMHz", "sourceBandMHz"),
                         ("sha256", "retainedSHA256"), ("addressSHA256", "addressSHA256"), ("wraps", "wraps"),
                         ("oldReads", "originalReads"), ("simulatedReads", "reads"), ("segments", "records")):
                assert actual[a] == row[b], (file.name, a)
        print(json.dumps(actual, sort_keys=True), flush=True)
