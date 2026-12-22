"""Independent read of a short, explicitly exported in-memory capture."""
from pathlib import Path
from hashlib import sha256
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import inspect, check_stream_order
from tools.verify_stream_budget import measure as budget
from tools.verify_stream_clock import measure as clock


def check(path):
    blocks = []
    report, fields, stats = inspect(path, True, retained_block=blocks.append)
    assert len(blocks) == stats["logicalWindows"] == 80 and stats["matches"] == 4
    assert report["stats"]["frames"] == 5 and stats["stoppedEarly"] and stats["round"] == 6
    assert fields["RingLimit"] == 407 and fields["RingWindowBytes"] == 491776
    assert stats["nominalGroupPeriodUS"] == 0.04 and stats["divisor"] == 50
    period = b"".join((n << 6).to_bytes(2, "little") for n in range(73))
    expected = (period * (491520 * 5 // len(period) + 1))[:491520 * 5]
    assert b"".join(blocks) == expected and stats["retainedSHA256"] == sha256(expected).hexdigest()
    b, = budget(path, True)
    assert b["nominalBytesPerSecond"] == 200000000 and b["logicalWindows"] == 80
    assert b["deadlineUS"] == 1280000 and b["nominalBlockNS"] == 2457600
    clock(path, 5, report["sha256"], 50)
    old = dict(RingRound=5, RingLimit=163)
    check_stream_order(old, fields, 1, bulk=407)
    for active, prior, limit in [(old, fields, 255), (old, fields, None), ({"RingRound": 1, "RingLimit": 652}, None, 407)]:
        try:
            check_stream_order(active, prior, 1, bulk=limit)
        except ValueError:
            continue
        raise AssertionError("mixed stream geometry")
    with tempfile.TemporaryDirectory(dir=path.parent) as work:
        bad = Path(work)/"A.pxstream"
        data = bytearray(path.read_bytes())
        for i, mask in [(7, 1), (7, 2), (16384+312, 4), (16384+492112+320, 64), (-17, 1)]:
            data[i] ^= mask
            bad.write_bytes(data)
            data[i] ^= mask
            try:
                inspect(bad, True)
            except ValueError:
                continue
            raise AssertionError("damaged R03 capture")
    print("R03 explicit save: 5 transfers, 80 blocks, 1,228,800 ADC codes and D50 timing verified")


if __name__ == "__main__":
    check(Path(sys.argv[1]))
