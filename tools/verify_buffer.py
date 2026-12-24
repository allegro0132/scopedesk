"""Audit disconnected full-bandwidth Buffer captures without a device or host process.

The setup must use 1 Vpp with the filter bypassed on all four inputs. Each
card records two local references per request. The test checks relay status,
calibration-derived programming, every ADC code and the final PCI state.
It cannot measure input bandwidth, absolute voltage, or BNC mapping.
"""
import argparse
from array import array
from collections import Counter
import contextlib
import io
import json
from pathlib import Path
import sys
from uuid import UUID

if __package__:
    from .verify_desk_setup import DeskEvidence, identical, verify
    from . import verify_buffer_pages as large
    from .verify_full_analog import SHORT, LONG, TOTAL
    from .verify_manual import read_file, require, offset_steps, HEADER, PAGE
    from .verify_stream_codes import channel
else:
    from verify_desk_setup import DeskEvidence, identical, verify
    import verify_buffer_pages as large
    from verify_full_analog import SHORT, LONG, TOTAL
    from verify_manual import read_file, require, offset_steps, HEADER, PAGE
    from verify_stream_codes import channel


SEQUENCE = (("A", 1, 3), ("B", 1, 3), ("A", 2, 1), ("B", 2, 2))


def timing(summary, transfers, *, command_ns=None):
    """Break down completed DMA reads. Storage, inter-read gaps and capture
    are outside the link clock. A command wall time includes these intervals.
    """
    require(type(summary) is dict and all(type(summary[k]) is int for k in (
        "physicalReads", "totalMasterUS", "longestMasterUS", "retainedBytes", "splitWindows", "anchors")),
        "invalid Buffer timing metadata")
    pair = summary["physicalReads"] == large.PAIR_PAGES
    buffer = pair or summary["physicalReads"] == large.PAGES
    count = large.PAIR_PAGES if pair else large.PAGES if buffer else 1378
    width = large.PAIR_SIZE if pair else large.SIZE if buffer else LONG
    require(len(transfers) == summary["physicalReads"] == count + summary["splitWindows"] and
            0 <= summary["splitWindows"] <= (0 if buffer else 6) and
            summary["anchors"] == 2 and summary["retainedBytes"] == TOTAL*2,
            "wrong two-slot read count")
    require(all(type(size) is type(elapsed) is type(master) is int and size in (SHORT, width) and
                0 < master < 50000 and master <= elapsed < (1 << 32)
                for size, elapsed, master in transfers), "invalid Buffer DMA interval")
    sizes, elapsed, bme = zip(*transfers)
    anchors = sizes.count(SHORT)
    require(2 <= anchors <= (2 if buffer else 4) and count-2 <= len(sizes)-anchors <= count+2 and
            (not buffer or sizes[0] == sizes[count//2] == SHORT) and
            sum(bme) == summary["totalMasterUS"] and max(bme) == summary["longestMasterUS"],
            "mismatched Buffer transfer timing")
    ordered = sorted(elapsed)
    n = len(ordered)
    driver = sum(ordered)
    retained = summary["retainedBytes"]
    result = dict(physicalReads=n, witnessReads=anchors, dmaBytes=sum(sizes), retainedBytes=retained,
                  duplicateAndPaddingBytes=sum(sizes)-retained, masterUS=sum(bme), otherDriverUS=driver-sum(bme),
                  totalDriverUS=driver, medianDriverUS=ordered[(n-1)//2], p95DriverUS=ordered[(95*n-1)//100],
                  peakDriverUS=ordered[-1], driverOnlyRetainedBps=retained*1_000_000//driver)
    if command_ns is not None:
        require(type(command_ns) is int and driver*1000 < command_ns < 1 << 63, "invalid command duration")
        result.update(commandNS=command_ns, commandRetainedBps=retained*1_000_000_000//command_ns)
    return result


def inspect(path, *, session=None, command_ns=None):
    """Validate a two-record local capture. Return measured data and the requested analog path separately."""
    require(path.is_file() and path.absolute() == path.resolve(strict=True) and
            path.stat().st_size in (HEADER + 106 * PAGE, HEADER + large.PAGES * PAGE, HEADER + large.PAIR_BYTES), "not a regular two-record capture")
    retained, ctx, transfers = [], {}, []
    with path.open("rb") as f:
        capture = read_file(f, session=session, retain=retained, context=ctx, readout=transfers)
    config = capture["receipt"]
    fields, words = config["fields"], config["words"]
    buffer = large.selected(ctx["version"], fields["InputKey"], fields["InputRecords"])
    expected = large.pages(2, ctx["version"]) if buffer else 106
    require(ctx["origin"] == "directDMA" and ctx["version"] >= 171 and
            len(retained) == fields["InputRecords"] == 2 and
            "rangesMV" not in ctx["front"] and
            fields["InputReady"] == fields["InputRestored"] == 1 and not fields["InputRetained"] and
            fields["InputEventBytes"] == 64 and fields["InputFrames"] == (expected if buffer else 1378),
            "wrong acquisition or incomplete restore")
    key = fields["InputKey"]
    load, ac = divmod(key >> 24, 4)
    band = config["bandMHz"]
    run = words[6] >> 32
    released = words[9] >> 40
    require(0 <= load <= 3 and run == 0xc03 ^ load and (released == 0xc03 if load else not released),
            "unexpected termination status")
    normalized = offset_steps(key, ctx["version"])
    impedance = [50 if load & 1 << i else 1000000 for i in (0, 1)]
    bandwidth = [500 if z == 50 and band == 300 else band for z in impedance]
    groups = TOTAL // 8
    slots = []
    for raw in retained:
        require(len(raw) == groups * 8, "unexpected retained length")
        block = array("h", raw)
        if sys.byteorder != "little":
            block.byteswap()
        slots.append([channel(i, Counter(block[i::4]), groups) for i in range(4)])
    summary = capture["summary"]
    require(summary["retainedBytes"] == groups * 16 and summary["pages"] == expected and
            summary["seams"] == (expected-4 if buffer else 1374) and 0 < summary["longestMasterUS"] <= summary["totalMasterUS"],
            "incomplete Buffer waveform")
    return dict(card=ctx["name"], probeVersion=ctx["version"], round=capture["round"], rangeMV=config["rangeMV"],
                requestedMHz=bandwidth, impedanceOhms=impedance, acMask=ac, loadMask=load, filterBypassed=band == 300,
                offsetSteps=list(normalized), offsetDAC=config["offsetDAC"], compensation=config["compensation"],
                terminationSense=run, afterRelease=released if load else None, tableSHA256=ctx["tableHash"],
                referenceTicks=capture["referenceTicks"], previousReference=capture["previousReference"],
                groupsPerRecord=groups, signedCodes=groups * 8, slots=slots, summary=summary,
                timing=timing(summary, transfers, command_ns=command_ns),
                bandwidthMeasured=False, timebaseVerified=False, voltageVerified=False, physicalChannelsVerified=False)


def audit(root, library, count, *, command_times=False, version=281):
    require(root.is_dir() and root.resolve(strict=True) == root.absolute(), "unsafe session directory")
    require(library.is_dir() and library.resolve(strict=True) == library.absolute(), "unsafe library")
    require(type(count) is int and 1 <= count <= len(SEQUENCE), "unknown Buffer phase")
    root, library = root.absolute(), library.absolute()
    require(type(version) is int and version in (281, 282, 283, 284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309), "unsupported Buffer session")
    p = DeskEvidence(root, version)
    setup = verify(root, version=version, full_bandwidth=True)
    require(identical(setup, p.read("verified-setup")), "setup changed")
    with contextlib.redirect_stdout(io.StringIO()):
        p.preparation()
        p.analog(full_bandwidth=True)
    previous = "analog-complete"
    results, seen, last = [], set(), {}
    for card, number, mask in SEQUENCE[:count]:
        key = f"buffer-{number}-{card}"
        require(identical(p.read("link-prepared"), p.read("link-before-" + key), p.read("link-after-" + key)),
                "host services changed")
        require(identical(p.read("before-" + key), p.read("host-" + previous)), "stale pre-arm snapshot")
        reply = p.read(key + "-desk")
        token = reply["sessionID"]
        require(token not in seen and UUID(token).version == 4 and str(UUID(token)).upper() == token,
                "bad or reused capture ID")
        seen.add(token)
        folder = library / token
        require(folder.is_dir() and folder.resolve(strict=True) == folder, "untrusted recording directory")
        data = reply["result"]
        report = data["report"]
        require(set(data) == {"report", "recording"} and identical(p.read(key + "-cache"), report),
                "mismatched host report")
        for suffix in ("calibration", "adc-trim", "front", "manual"):
            f = folder / (card + "-" + suffix + ".json")
            expected = report if suffix == "manual" else p.read(card + "-" + suffix)
            require(f.is_file() and not f.is_symlink() and 0 < f.stat().st_size <= 1048576 and
                    identical(json.loads(f.read_bytes()), expected), "cache or sidecar changed")
        duration = None
        if command_times:
            receipt = p.read(key + "-time")
            duration = receipt["commandNS"]
            require(identical(receipt, dict(card=card, sessionID=token, ordinal=number, commandNS=duration)) and
                    type(duration) is int, "unmatched command timer")
        checked = inspect(folder / (card + ".pxmanual"), session=(p, card, report), command_ns=duration)
        require(checked["card"] == card and checked["round"] == number and checked["probeVersion"] == version and
                checked["rangeMV"] == 1000 and checked["filterBypassed"] and checked["loadMask"] == mask and
                checked["acMask"] == 0 and checked["offsetSteps"] == [0, 0] and
                checked["previousReference"] == last.get(card, 0) and
                identical(checked["summary"], data["recording"]), "wrong Buffer settings or waveform summary")
        last[card] = checked["referenceTicks"][-1]
        p.last[card].update(report["fields"])
        p.boundary(key)
        require(identical(p.read(key + "-final"), p.read("host-" + key)), "changed after readback")
        results.append(checked)
        previous = key
    return dict(probeVersion=version, externalCables=False, reference="local", simultaneous=False,
                records=results, signedCodes=sum(i["signedCodes"] for i in results), bandwidthMeasured=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("library", type=Path)
    parser.add_argument("count", type=int, choices=range(1, 5))
    parser.add_argument("--version", type=int, choices=(281, 282, 283, 284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309), default=281)
    parser.add_argument("--command-times", action="store_true", help="require separate monotonic CLI elapsed times")
    args = parser.parse_args()
    print(json.dumps(audit(args.root, args.library, args.count, command_times=args.command_times,
                           version=args.version), indent=2, sort_keys=True))
