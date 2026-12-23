"""Check ordinary and wide clock pilot wire fixtures and both reference chains."""
from copy import deepcopy
from pathlib import Path
import sys
from uuid import uuid4

sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from tools import verify_joint_burst as steps, verify_paired as files, verify_full_analog as full
from tools.verify_ring import wave_at


def check(paths):
    previous = [0, 0]
    rejected = 0

    def reject(fn, *args):
        nonlocal rejected
        try:
            fn(*args)
        except ValueError:
            rejected += 1
        else:
            raise AssertionError("corrupt series accepted")

    if len(paths) not in (4, 7):
        raise ValueError("Supply four ordinary groups or all seven wide pilot groups")
    wide = len(paths) == 7
    keys = (34,)*7 if wide else (33, 4, 65, 66)
    for n, (path, trigger) in enumerate(zip(paths, keys), 1):
        with path.open("rb") as f:
            report = files.verify(f, fixture=True)
            f.seek(0)
            doc = files.header(f.read(files.HEADER), burst=True)
            if n == 1 and report["version"] >= 277:
                f.seek(files.HEADER+128+full.FRAME+64)
                bus = full.BUS.unpack(f.read(full.BUS.size))
                link, wave = bus[:32], bus[32:]
                def bench(value, joint=True, size=full.LONG, ring=0):
                    raw = wave[:12]+(value,)+wave[13:]
                    return wave_at(link, raw, wave[1], "joint test", size=size,
                                   joint_window=joint, ring_version=ring)
                ready = wave[12] & 0xffff0000
                assert bench(ready | 1, False) is None
                assert bench(ready | 0x8002) == 2 and bench(ready | 0x8100) == 256
                for polls in (0, 257, 0x8000, 0x8001, 0x8101, 0xffff):
                    reject(bench, ready | polls)
                reject(bench, 0x538002)
                reject(bench, ready | 0x8002, False)
                reject(bench, ready | 0x8002, True, 16640)
                reject(bench, ready | 0x8002, True, full.LONG, 277)
        assert report["jointPass"] == n and report["triggerChoice"] == trigger
        assert report["previousReferenceTicks"] == previous
        assert report["frontPresets"] == [0x83e8 if wide else 1000]*2
        if wide:
            assert report["version"] >= 295
            if report.get("pfi1Gates"):
                assert len(report["pfi1Gates"]) == 4 and report["version"] >= 304
                for role, i in [("a", j) for j in range(26, 31)]+[("b", 15)]:
                    copy = deepcopy(doc)
                    copy["source"][role]["words"][i] &= 0xffffffff if role == "a" else 0
                    reject(steps.validate_header, copy, True, files.listener_front)
                for gate in report["pfi1Gates"]:
                    assert 34000 <= gate["durationUS"] < 60000
            for i, name in enumerate("ab"):
                rows = files.registry(i, report['summaries'][i]['physicalReads'], trigger, 0x83e8, report['version'], burst=True)
                assert rows["JointPreset"] == 0x83e8 and rows["JointChoice"] == (34 if not i else 0)
                for word, value in ((12,1000), (12,0), (-1,0)):
                    copy = deepcopy(doc)
                    copy["source"][name]["words"][word] = value
                    reject(steps.validate_header, copy, True, files.listener_front)
            if report["version"] >= 303:
                # The source's two trigger DACs and all three return
                # steps are bound to the same v303 pilot plan.
                for word, bit in ((35,0),(35,16),(47,0),(47,16),(47,32)):
                    copy = deepcopy(doc)
                    copy["source"]["a"]["words"][word] ^= 1 << bit
                    reject(steps.validate_header, copy, True, files.listener_front)
            for word, value in ((34,1000<<32|34),(13,33)):
                copy = deepcopy(doc)
                copy["source"]["a"]["words"][word] = value
                reject(steps.validate_header, copy, True, files.listener_front)
        assert report["version"] >= 275 and report["fixture"] and report["equalSpacing"]
        assert len(report["intervals"]) == 6 and all(s["pages"] == 212 for s in report["summaries"])
        if report["version"] >= 277:
            assert [s.get("waitedSeeks",0) for s in report["summaries"]] == [int(n==3),int(n==2)]
        previous = [refs[-1] for refs in report["referenceTicks"]]
        for name in "ab":
            for bad in (0, 1, (5 << 61), 2**64-1, n << 61 | (2**61-1)):
                copy = deepcopy(doc)
                copy["source"][name]["words"][-1] = bad
                reject(steps.validate_header,copy,True,files.listener_front)
        if report["version"] >= 276:
            a, b = (doc["source"][name]["words"] for name in "ab")
            count = 4 if n == 2 or n >= 4 else 0
            before = 2 if n == 1 else 0x3c076
            wrong = 0x3c076 if n == 1 else 2
            assert (a[31], b[63]) == (count << 32 | 1, count)
            assert a[41] & 0xffffffff == b[17] >> 32 == before
            if n > 1:
                assert (a[154], b[150]) == ((0,0) if n == 4 else (160,128))
            for name, index, value in (
                    ("a",31,3<<32|1),("b",63,3),("b",62,8),("a",41,a[41]&~0xffffffff|wrong),
                    ("b",17,wrong<<32),("a",154,128),("b",150,160),("b",150,136),("a",154,168)):
                copy = deepcopy(doc)
                copy["source"][name]["words"][index] = value
                reject(steps.validate_header, copy, True, files.listener_front)
            if n > 1:
                for name, index in (("a",132),("b",128)):
                    copy = deepcopy(doc)
                    w = copy["source"][name]["words"]
                    assert w[index] >> 61 == 2
                    w[-1] = n << 61 | ((w[index] & (2**61-1))-170000)
                    reject(steps.validate_header, copy, True, files.listener_front)
        sid = str(uuid4()).upper()
        digests = report["tableSHA256"]
        receipt = dict(applicationVersion=report["version"], transport="inProcess", action="joint-series",
                       card="AB", sessionID=sid, file=f"/tmp/Library/Application Support/ScopeDesk/SD200/{sid}/AB.pxjoint",
                       sections=["AB1","AB2","AB3","AB4"], pagesPerSection=22, referencePage=11,
                       groupsPerSection=2639936, tableSHA256=digests[0], receiverTableSHA256=digests[1],
                       triggerChoice=trigger, intervalDeltaTicks=0, intervals=report["intervals"], jointPass=n)
        files.receipt_path(receipt,report["version"],digests)
        for bad in (0, 8 if wide else 5, True, False, None, str(n), float(n)):
            reject(files.receipt_path,dict(receipt, jointPass=bad),report["version"],digests)
        reject(files.receipt_path,dict(receipt, action="joint-burst"),report["version"],digests)
        reject(files.receipt_path,dict(receipt, applicationVersion=274),274,digests)
    print(f"{len(paths)} groups · {424*len(paths)} verified pages · {6*len(paths)} interval comparisons · {rejected} corruptions rejected")


if __name__ == "__main__":
    check([Path(name) for name in sys.argv[1:]])
