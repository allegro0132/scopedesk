"""Reconcile the v285 seek stop or v289 time limit after completed RAM measurements.

The unpublished 400 MB/s attempt is never counted as a measurement. This
offline check opens no device and needs no saved waveform or client secret.
"""
import argparse
import json
from pathlib import Path

if __package__:
    from .verify_desk_setup import identical
    from .verify_ram import audit as completed, digest
    from .verify_ring import physical_start, GUARD, LARGE_SIZE, EIGHT_SIZE, OVERLAP, SPAN
    from .verify_session import require
else:
    from verify_desk_setup import identical
    from verify_ram import audit as completed, digest
    from verify_ring import physical_start, GUARD, LARGE_SIZE, EIGHT_SIZE, OVERLAP, SPAN
    from verify_session import require

MODES = ["80", "100", "125", "200", "4s-80", "4s-100", "4s-125", "4s-250", "4s-333"]
LAST, STOP = "9-4s-333", "10-4s-400"


def session(version):
    require(type(version) is int and version in (285, 289), "unknown protected stop")
    return (MODES, LAST, STOP) if version == 285 else (["4s-500-8m"], "1-4s-500-8m", "2-1s-667-8m")


def stopped(old, new, version=285):
    """Verify every register against the last successful snapshot and the observed change."""
    a, b = old["cards"]
    p = a["probe"]
    count = len(session(version)[0])
    require(p["ProbeVersion"] == version and p["RingClosed"] == p["RingRound"] == count and
            p["StreamIdle"] == p["StreamRestored"] == 1 and p["PCICommand"] == 0, "last completed stop")
    if version == 289:
        width = EIGHT_SIZE
        delta = dict(RingRound=2, RingLimit=91, RingPrevious=p["StreamStable"], RingAck=88,
                     RingFrontReleaseUS=95257, RingFrontSetupUS=106776, RingFrontReadyPolls=298,
                     StreamDivisor=15, StreamClockRatio=0x0200000f, StreamFailure=7, StreamStep=10,
                     StreamStage=7, StreamElapsedUS=1358164, StreamReads=733, StreamWrites=328,
                     StreamEntered=90, StreamCompleted=89, StreamMatches=86, StreamWindow=89,
                     StreamReady=0, StreamStable=0, StreamCursor=760246336, StreamOpenWindow=1,
                     StreamIssue=0, StreamBeforeUS=1140365, StreamAfterUS=1140380,
                     StreamBeginUS=1140522, StreamEndUS=1152504, StreamBytes=EIGHT_SIZE,
                     StreamWords=EIGHT_SIZE//8, StreamSizeBefore=0, StreamSizeAfter=0,
                     StreamMasterUS=10312, StreamBusCode=0, StreamFirstSeek=0xd3, StreamController=0xd3,
                     StreamControllerEnd=0xd3, StreamBusStage=0, StreamBusFault=0,
                     StreamBusFlags=0xeff, StreamWaveFlags=0xfff)
    else:
        width = LARGE_SIZE
        delta = dict(RingRound=10, RingLimit=829, RingPrevious=p["StreamStable"], RingAck=357,
                     RingFrontReleaseUS=96087, RingFrontSetupUS=106546, StreamDivisor=25,
                     StreamClockRatio=0x02000019, StreamFailure=1, StreamStep=12, StreamStage=7,
                     StreamElapsedUS=1942611, StreamReads=2346, StreamWrites=1135,
                     StreamEntered=359, StreamCompleted=358, StreamMatches=355, StreamWindow=358,
                     StreamReady=0, StreamStable=0, StreamCursor=694128768, StreamOpenWindow=1,
                     StreamIssue=3, StreamBeforeUS=1735295, StreamAfterUS=1735310,
                     StreamBeginUS=1735401, StreamEndUS=1736394, StreamBytes=0, StreamWords=0,
                     StreamSizeBefore=0, StreamSizeAfter=0, StreamMasterUS=0, StreamBusCode=0,
                     StreamFirstSeek=0x13, StreamController=0x53, StreamControllerEnd=0xffffffff,
                     StreamBusStage=13, StreamBusFault=28, StreamBusFlags=0xc0, StreamWaveFlags=0x481)
    expected = p | delta
    require(identical(new, old | {"cards": [a | {"probe": expected}, b]}),
            "another register or card changed at stop")
    require(expected["RingClosed"] == count and expected["StreamStopped"] == 65535 and
            expected["StreamRetained"] == 0 and expected["RingWindowBytes"] == width and
            expected["RingFrontReturned"] == 1 and expected["RingFrontFailure"] == 0 and
            not any(v for k, v in expected.items() if k.endswith(("Failure", "Retained"))
                    and k != "StreamFailure"), "stream did not restore")
    return expected


def audit(root, version=285):
    modes, last, stop = session(version)
    root = Path(root)
    success = completed(root, version, modes)
    detail = completed(root, version, modes, include_timing=True)

    def raw(key):
        path = root / (key + ".json")
        require(path.is_file() and path.resolve(strict=True) == path.absolute() and
                path.stat().st_size <= 2**22, "unsafe or missing receipt " + key)
        return path.read_bytes()

    def read(key):
        return json.loads(raw(key))

    require(identical(success, read("verified-" + last)), "completed journal changed")
    before = read("link-after-" + last)
    require(identical(before, read("link-prepared"), read("link-pre-" + stop)) and
            before["consumed"] == [True, True], "different driver services")
    files = read("artifacts-" + stop)
    require(identical(files, dict(countBefore=480, countAfter=480, unchanged=True)) and
            raw("ram-" + stop) == b"" and not (root / ("verified-" + stop + ".json")).exists(),
            "rejected stream returned output")
    wanted = {f"ram-{i}-{m}.json" for i, m in enumerate(modes, 1)} | {"ram-" + stop + ".json"}
    require({p.name for p in root.glob("ram-*.json")} == wanted, "unexpected stream command")
    old, new = read(last + "-end"), read(stop + "-end")
    probe = stopped(old, new, version)
    host = read("host-" + stop + "-end")
    require(identical(probe, stopped(read(last + "-final"), host, version)), "inventories disagree")
    if version == 289:
        offset = physical_start(probe["StreamWindow"], True, EIGHT_SIZE - OVERLAP)
        lead = probe["StreamCursor"] - offset - EIGHT_SIZE
        active = probe["StreamEndUS"]
        setup = probe["RingFrontSetupUS"]
        require(offset == 652738560 and GUARD <= lead < SPAN-EIGHT_SIZE and
                active < 1200000 and setup + active >= 1250000, "unexpected D15 deadline")
        detail["stop"] = dict(card="A", mode="1s-667-8m", round=2, closed=1, completed=89, attempted=90,
                              timeUS=probe["StreamElapsedUS"], unmatchedWindow=89,
                              confirmedOverlaps=86, issue=0, busFault=0, busStage=0, seek=offset % SPAN,
                              cursor=probe["StreamCursor"], cursorLeadBytes=lead,
                              lastReadBytes=EIGHT_SIZE, lastReadMasterUS=probe["StreamMasterUS"],
                              setupUS=setup, releaseUS=probe["RingFrontReleaseUS"], lastReadEndUS=active,
                              armedDeadlineUS=1200000, controllerLimitUS=1250000, failure=7, step=10,
                              retainedMappings=0, pciCommand=0, restored=True, otherCardUnchanged=True,
                              waveformPublished=False, statusSHA256=digest(new), hostStatusSHA256=digest(host))
        return detail
    offset = physical_start(probe["StreamWindow"], True, LARGE_SIZE - OVERLAP)
    lead = probe["StreamCursor"] - offset - LARGE_SIZE
    require(offset == 692060160 and GUARD <= lead < SPAN - LARGE_SIZE, "invalid cursor proof")
    detail["stop"] = dict(card="A", mode="4s-400", round=10, closed=9, completed=358, attempted=359,
                          timeUS=probe["StreamElapsedUS"], unmatchedWindow=358, controller=[19, 83],
                          confirmedOverlaps=355, issue=3, busFault=28, busStage=13, seek=offset % SPAN,
                          cursor=probe["StreamCursor"], cursorLeadBytes=lead, failedWindowBytes=0,
                          failedWindowMasterUS=0, retainedMappings=0, pciCommand=0, restored=True,
                          otherCardUnchanged=True, waveformPublished=False, statusSHA256=digest(new),
                          hostStatusSHA256=digest(host))
    return detail


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--version", type=int, choices=(285, 289), default=285)
    args = parser.parse_args()
    print(json.dumps(audit(args.root, args.version), sort_keys=True, indent=2))
