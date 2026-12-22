"""Compare SD200 stream timing with the nominal ADC payload cadence.

With no arguments, list the per-card budgets for complete profiles. With a
receipt directory, driver version and ordered modes, independently audit
the real volatile recordings before comparing their clocks. This tool
does not access the device or estimate faster DMA from a smaller read.
"""
import argparse
import json
from pathlib import Path

if __package__:
    from .verify_ram import MODES, audit, sections
    from .verify_ring import DEADLINE, OVERLAP, STEP, turn_deadline
    from .verify_session import require
else:
    from verify_ram import MODES, audit, sections
    from verify_ring import DEADLINE, OVERLAP, STEP, turn_deadline
    from verify_session import require


def profile(mode):
    """All durations use integer ns. A rollover needs three extra reads."""
    require(mode in MODES, "unknown RAM stream mode")
    reads, divider, units, _ = MODES[mode]
    blocks, laps = sections(reads, divider, units)
    step = units * STEP
    block_ns = step * divider // 10
    duration = blocks * block_ns
    deadline = turn_deadline(reads) if laps else DEADLINE * (4 * divider // 5) // 1000
    require(reads == blocks + 3 * laps and duration < deadline * 1000, "invalid nominal duration")
    return dict(mode=mode, divider=divider, physicalReads=reads, retainedBlocks=blocks,
                rolloverReads=reads-blocks, rollovers=laps, blockBytes=step, readBytes=step+OVERLAP,
                extraBytes=reads*(step+OVERLAP)-blocks*step, payloadBytes=blocks*step,
                nominalBytesPerSecond=10_000_000_000//divider, nominalBlockNS=block_ns,
                nominalDurationNS=duration, averageBudgetNS=duration//reads,
                driverDeadlineUS=deadline)


def compare(mode, item):
    """No time in beforeLatchUS is assumed to be idle. It also contains
    checks, host publication and waiting for a free slot. The latch through
    DMA interval is therefore a lower bound on the full work per read.
    """
    spec = profile(mode)
    t = item["timing"]
    n = spec["physicalReads"]
    require(item["card"] in ("A", "B") and item["frames"] == n and
            item["divider"] == spec["divider"] and item["payloadBytes"] == spec["payloadBytes"] and
            item["nominalBytesPerSecond"] == spec["nominalBytesPerSecond"] and
            t["blockBytes"] == spec["blockBytes"] and t["nominalBlockNS"] == spec["nominalBlockNS"] and
            t["lastEndUS"] + t["remainingUS"] == spec["driverDeadlineUS"] and
            0 < t["maxOutstanding"] == item["highWater"] <= t["slots"], "cadence receipt mismatch")
    fetch = t["masterUS"] + t["otherFetchUS"]
    active = t["latchUS"] + t["afterLatchUS"] + fetch
    require(0 < fetch <= active and active + t["beforeLatchUS"] == t["lastEndUS"] and
            all(type(t[k]) is int and t[k] >= 0 for k in
                ("latchUS","afterLatchUS","masterUS","otherFetchUS","beforeLatchUS")),
            "inconsistent driver phases")
    require(0 < t["firstToLastUS"] < t["lastEndUS"] and
            item["payloadBytesPerSecond"] == (spec["payloadBytes"]-spec["blockBytes"])*1_000_000//t["firstToLastUS"]
            and 0 < item["hostBytesPerSecond"], "invalid completion cadence")
    # Compare only equal physical windows. A positive difference leaves
    # time to cover all other work, without proving a sustainable rate.
    targets = []
    for key in MODES:
        target = profile(key)
        if target["readBytes"] != spec["readBytes"]:
            continue
        reads = target["physicalReads"]
        budget = target["nominalDurationNS"]
        # Subtract rationals first. Avoid a positive bias on borderline
        # cases when only a fraction of a microsecond separates the means.
        residual = (budget*n - active*1000*reads)//(n*reads)
        targets.append(dict(mode=key, averageBudgetNS=target["averageBudgetNS"],
                            remainingForOtherWorkNS=residual,
                            fetchP95vsBlockNS=target["nominalBlockNS"]-t["p95FetchUS"]*1000))
    return dict(card=item["card"], mode=mode, physicalReads=n, pendingPeak=item["highWater"],
                slots=t["slots"], driverDeadlineRemainingUS=t["remainingUS"],
                nominalBytesPerSecond=spec["nominalBytesPerSecond"], dmaBytesPerSecond=item["payloadBytesPerSecond"],
                hostBytesPerSecond=item["hostBytesPerSecond"],
                dmaSpanDeltaNS=t["firstToLastUS"]*1000-(spec["retainedBlocks"]-1)*spec["nominalBlockNS"],
                averageCursorToEndNS=active*1000//n, averageFetchNS=fetch*1000//n,
                averageMasterNS=t["masterUS"]*1000//n, averageOtherFetchNS=t["otherFetchUS"]*1000//n,
                averageBeforeCursorNS=t["beforeLatchUS"]*1000//n,
                measuredWorkPPM=active*1_000_000_000//spec["nominalDurationNS"],
                sameSizeBudgets=targets)


def report(root=None, version=None, modes=None):
    result = dict(profiles=[profile(m) for m in MODES], measurements=[],
                  timebaseVerified=False, ratesArePerCard=True)
    if root is None:
        require(version is None and not modes, "expected only profiles")
        return result
    require(version and modes, "expected receipt directory, version and ordered modes")
    source = audit(root, version, modes, include_timing=True)
    result.update(version=version, setupSHA256=source["setupSHA256"])
    for row in source["measurements"]:
        cards = [compare(row["mode"], item) for item in row["cards"]]
        result["measurements"].append(dict(round=row["round"], mode=row["mode"], cards=cards,
                                           receiptSHA256=row["receiptSHA256"]))
    return result


def table(data):
    lines = ["  Mode     MB/s     Reads   Extra       Payload B     Block ms    ms/read"]
    for p in data["profiles"]:
        lines.append(f'{p["mode"]:>6} {p["nominalBytesPerSecond"]/1e6:8.2f} {p["physicalReads"]:9d}'
                     f' {p["rolloverReads"]:7d} {p["payloadBytes"]:15,d} {p["nominalBlockNS"]/1e6:12.6f}'
                     f' {p["averageBudgetNS"]/1e6:10.6f}')
    if data["measurements"]:
        lines.extend(["", "Measured in RAM, per card. All times are means in microseconds per physical read.",
                      "  Mode   Card  DMA MB/s  Mac MB/s    Master  Other fetch  Cursor to end   Left    Slots"])
    for m in data["measurements"]:
        for c in m["cards"]:
            rest = next(x["remainingForOtherWorkNS"] for x in c["sameSizeBudgets"] if x["mode"] == m["mode"])
            lines.append(f'{c["mode"]:>6} {c["card"]:>6} {c["dmaBytesPerSecond"]/1e6:9.3f}'
                         f' {c["hostBytesPerSecond"]/1e6:9.3f} {c["averageMasterNS"]/1000:9.1f}'
                         f' {c["averageOtherFetchNS"]/1000:12.1f} {c["averageCursorToEndNS"]/1000:14.1f}'
                         f' {rest/1000:7.1f} {c["pendingPeak"]:4d}/{c["slots"]}')
    lines.append("Extra counts rollover reads. Nominal budgets include them.")
    if data["measurements"]:
        lines.append("Left also covers checks and waiting. No higher throughput is implied.")
    return "\n".join(lines)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path, nargs="?")
    parser.add_argument("version", type=int, nargs="?")
    parser.add_argument("modes", nargs="*")
    parser.add_argument("--table", action="store_true", help="Print a compact table instead of JSON")
    arg = parser.parse_args()
    if arg.root is not None and (not arg.version or not arg.modes):
        parser.error("expected directory, version and ordered modes")
    data = report(arg.root, arg.version, arg.modes)
    print(table(data) if arg.table else json.dumps(data, indent=2, sort_keys=True, allow_nan=False))
