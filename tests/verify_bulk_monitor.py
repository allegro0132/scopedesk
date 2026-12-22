"""Compare ScopeDesk's last display and full-scale estimates for both fast layouts."""
from pathlib import Path
import json
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_ring import inspect, bulk_clock
from tools.read_stream_arrays import header, read as read_array
from tools.verify_stream_levels import read, same
from tools.verify_preview import check
from verify_stream_map import verify as verify_map


def verify_array(path, groups, divisor):
    """Compare every code against independent, de-duplicated DMA blocks."""
    folder = path.parent / "export.pxadc"
    ns = 2*divisor//5
    with (folder/"A.npy").open("rb") as array:
        assert array.read(128) == header(2*groups)

        def check_block(raw):
            # Stream rows follow lanes 0,1 then 2,3. Reverse the 10-bit
            # sign extension and restore left alignment in every word.
            samples = array.read(len(raw))
            assert len(samples) == len(raw) and len(raw)%8 == 0
            assert not samples[1::2].translate(None, b"\x00\x01\xfe\xff")
            mask = int.from_bytes(b"\xc0\xff"*(len(raw)//2), "little")
            restored = (int.from_bytes(samples, "little") << 6) & mask
            assert restored.to_bytes(len(raw), "little") == raw

        inspect(path, fixture=True, retained_block=check_block)
        assert array.tell() == 128+8*groups and not array.read(1)
    for mv in (False, True):
        fields, rows = read_array(folder, "A", 2*groups-16, 16, fixture=True, nominal=True, mv=mv)
        assert fields[2].endswith(f"D{divisor}_" + ("mV-est" if mv else "signed10"))
        assert [row[1] for row in rows] == [j*ns for j in range(2*groups-16, 2*groups)]
    print("NPY", 4*groups, "codes, nominal", ns, "ns, code and mV-est slices verified", flush=True)


def verify(root, name, method, views, total, round_no):
    path = root/name/'A.pxstream'
    last = []
    report, state, details = inspect(path, fixture=True, final_samples=last.append)
    assert len(last)==1 and details["logicalWindows"]==views and details["round"]==round_no
    divisor = 15 if method==64 else 20 if method in (60,63) else 50
    assert bulk_clock(report,state)==(method,divisor,views,total)
    displayed = json.loads(path.with_suffix(".pxstream.preview").read_bytes())
    raw = json.loads(path.with_suffix(".pxstream.raw-preview").read_bytes())
    for receipt, numeric in ((displayed, True), (raw, False)):
        preview = check(receipt, path.parent, report, state, last[0], allow_raw=not numeric)
        assert preview["index"]==views-1 and receipt["target"]==total
        assert preview["unit"]==("mV-est" if numeric else "code")
    assert raw["codes"]==displayed["codes"] and raw["bins"]==displayed["bins"]
    assert not set(raw).intersection({"clock","estimates","tableSHA256","binding"})
    assert displayed["clock"]["method"]==0x3f000+method
    mutations = [dict(displayed, target=views), dict(displayed,index=details["frames"]-1),
                 dict(displayed,clock=dict(displayed["clock"],limit=total)),
                 dict(displayed,clock=dict(displayed["clock"],round=1)),
                 dict(displayed,clock=dict(displayed["clock"],method=0x3f030)),
                 dict(displayed,bins=displayed["bins"][:3])]
    for item in mutations:
        try:
            check(item, path.parent, report, state, last[0])
        except ValueError:
            continue
        raise AssertionError("stale or altered preview accepted")
    levels = read(path, fixture=True)
    assert same(json.loads(path.with_suffix(".pxstream.levels").read_bytes()),levels)
    assert len(levels)==1 and levels[0]["groups"]==views*3840 and levels[0]["stoppedEarly"]
    overview = verify_map(path, "A", json.loads(path.with_suffix(".pxstream.map").read_bytes()), fixture=True)
    assert overview["boundaryPages"]==([274] if method in (60,63,64) else [274,547] if method==56 else [])
    if method in (63,64):
        verify_array(path, views*3840, divisor)
    print("Monitor", name, views, "logical windows, raw and estimated previews, four envelopes,",
          len(mutations), "mutations and full calibration replay checked", flush=True)


if __name__=="__main__":
    if not __debug__:
        raise SystemExit("run without -O")
    root = Path(sys.argv[1])
    if sys.argv[2:]==["--fast"]:
        verify(root, "saved-fast", 64, 35*256, 85*256, 2)
    elif sys.argv[2:]==["--eight"]:
        verify(root, "saved-eight", 63, 35*256, 255*256, 4)
    elif sys.argv[2:]==["--large"]:
        verify(root, "saved-large", 60, 137*64, 1018*64, 5)
    else:
        assert len(sys.argv)==2
        verify(root, "saved-bulk", 52, 80, 407*16, 6)
        verify(root, "saved-turn", 56, 1093*16, 1628*16, 5)
