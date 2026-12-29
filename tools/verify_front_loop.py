#!/usr/bin/env python3
"""Check one or two-module front panel trials, using only prior CLI receipts.

The receiver verifies its own hardware tags. Limits compare trigger spacings
to a known reference grid. They cannot identify skipped edges, establish
absolute frequency, measure an analog waveform, or prove physical wiring.
"""
import argparse
import json
import math
from pathlib import Path
from statistics import median

if __package__:
    from .verify_live_reference import events, quiet, require
else:
    from verify_live_reference import events, quiet, require


def binding(m):
    values = [m[k] for k in ("controller", "switchID", "registryID", "serviceID")]
    require(all(type(x) is int and 0 < x < 2**64 for x in values) and len(set(values)) == 4, "binding IDs")
    require(type(m["port"]) is int and 0 <= m["port"] <= 255 and m["port"] != 4, "port")
    bus = int(m["bdf"].split(":")[0])
    require(0 < bus <= 255 and m["bdf"] == f"{bus}:0:0", "PCI address")
    return tuple(values) + (m["port"], bus)


def panel(d, before=None, after=None):
    """Decode OUT2 and optionally verify both idle registry snapshots."""
    m = d["id"]
    binding(m)
    source = d["source"]
    require(source in ("pfi1-1k", "clk-out"), "output")
    square = source == "pfi1-1k"
    code = 1 if square else 2
    words = d["words"]
    require(type(words) is list and len(words) == 15 and
            all(type(x) is int and 0 <= x < 2**64 for x in words), "output words")
    n, ordinal, us = (d[k] for k in ("round", "afterOrdinal", "elapsedUS"))
    require(all(type(x) is int and 0 <= x < 2**32 for x in (n, ordinal, us)) and n, "output sequence")
    end = {"finished": 1, "stop": 2, "heartbeat": 3}.get(d["end"])
    require(end and type(d["armed"]) is bool, "output termination")
    require(words[:4] == [0x51600130, m["registryID"], (0x4f555400 | code) << 32 | n, end << 32] and
            words[6:9] == [1 << 32 | int(d["armed"]), 0x100000001, us] and
            words[10:12] == [0x100000001, 0x4f555432], "output identity or release")
    start, active, off = words[12:]
    require(all(type(d[k]) is int and d[k] == v for k, v in
                zip(("beganUS", "activeUS", "offUS"), words[12:])), "output window")
    polls, echoes = words[4] >> 32, words[9] >> 32
    require(words[4] & 0xffffffff == ordinal and polls <= 200 and us < 4_500_000, "output bounds")
    if d["armed"]:
        require(0 < start <= active <= start+us <= off < start+4_500_000 and off < 2**63,
                "output timing order")
        reads, writes = 104 + 5*(polls + int(square)), 5 if square else 2
        clock = 0x10df if square else 0x10db
        require(words[9] & 0xffffffff == clock and echoes in ((0, 0x130) if square else (0,)), "pin state")
        require(end != 1 or (us >= 4_000_000 and polls), "short interval")
        require(end != 3 or us >= 500_000, "early heartbeat timeout")
    else:
        reads, writes, clock = 99, 0, 0
        require(end == 2 and us == polls == words[9] == start == active == off == 0, "unexpected output")
    require(words[5] == writes << 32 | reads, "output traffic")
    require((before is None) == (after is None), "missing registry")
    if before is not None:
        require(before.get("PanelOutputRound", 0)+1 == n, "stale round")
        for p in (before, after):
            require(p["PanelOutputProtocol"] == 2 and p["PCICommand"] == 0 and
                    p.get("PanelOutputInFlight", 0) == p.get("LiveRefInFlight", 0) == 0 and
                    p.get("LiveRefVerifiedThrough", 0) == p.get("LiveRefOrdinal", 0) == ordinal and
                    not any(v for k, v in p.items() if k.endswith(("Failure", "Retained"))), "not idle")
        for k in ("RollingRound", "LiveRefReference", "LiveRefIO", "LiveRefOrdinal",
                  "LiveRefVerifiedThrough", "LiveRefInFlight", "TemperatureRound", "ClockInputRound"):
            require(before.get(k) == after.get(k), "acquisition state changed")
        fields = dict(Protocol=2, Began=start, Active=active, Off=off, InFlight=0, Round=n, Ordinal=ordinal, Failure=0,
                      Source=code, Released=1, Restored=1, Reads=reads, Writes=writes,
                      End=end, Polls=polls, Clock=clock, Echo=echoes, Elapsed=us)
        require(all(type(after.get("PanelOutput"+k)) is int and after["PanelOutput"+k] == v
                    for k, v in fields.items()), "published output state")
    return dict(port=m["port"], source=source, round=n, armed=d["armed"], end=d["end"],
                elapsedUS=us, activeDurationUS=start+us-active, releaseDelayUS=off-(start+us), polls=polls, reads=reads, writes=writes, restored=True,
                registryChecked=before is not None)


def grid(values, period):
    """Distance to the nearest whole cycle of the given stimulus, in ns."""
    require(period in (100, 1_000_000) and values and
            all(type(x) in (float, int) and math.isfinite(x) and 0 < x < 4.1e9 for x in values),
            "pair intervals")
    cycles = [round(dt/period) for dt in values]
    require(min(cycles) > 0, "less than half a nominal period")
    errors = [x-n*period for x, n in zip(values, cycles)]
    return dict(pairs=len(values), nominalPeriodNS=period,
                minCycles=min(cycles), maxCycles=max(cycles),
                medianSpacingNS=median(values), medianResidualNS=median(errors),
                maximumAbsResidualNS=max(map(abs, errors)))


def endpoint(d):
    """No output, timebase or correction may be inferred from a file name."""
    binding(d["module"])
    a = events(d) if d["hits"] else quiet(d)
    require(d["batch"] is True and d["hold"] is True and not d.get("partialArms") and
            not d.get("incompleteTest") and not a["cancelled"] and not d.get("correction"),
            "requires complete, uncorrected Live hardware arms")
    io = d["frontIO"]
    require(not io.get("clockInput") and io.get("bandMHz", 20) == 20, "clock or filter preset")
    a = {k: a[k] for k in ("port", "rising", "hits", "waits", "firstOrdinal", "lastOrdinal",
                           "segmentsPerArm", "holdoffUS", "points")}
    a.update(input=d["triggerSource"], levelMV=d["levelMV"], reject=io["reject"],
             source=io["source"], event=io["event"], pin=io["pin"], clockOut=io["clockOut"])
    return a


def compare(on, off, driver=None):
    """Receiver control precedes signal. The sender can be idle or acquiring."""
    m = binding(on["module"])
    require(m == binding(off["module"]), "different receiver binding")
    a, b = endpoint(on), endpoint(off)
    for field in ("input", "levelMV", "source", "reject", "rising", "segmentsPerArm", "holdoffUS", "points"):
        require(a[field] == b[field], "changed control "+field)
    for field in ("shortPretriggerPercent", "hysteresisPercent"):
        require(on[field] == off[field], "changed control "+field)
    require(b["waits"] and not b["hits"] and not b["event"] and not b["clockOut"] and
            b["lastOrdinal"] < a["firstOrdinal"], "no earlier, undriven, quiet control")
    controls = off["receipts"]
    captures = on["receipts"]
    require(controls[-1]["cycle"]["publishedUS"] < captures[0]["cycle"]["beganUS"], "control order")
    require(a["hits"] and not a["waits"], "not all test arms completed")
    result = dict(receiver=a, quietArms=b["waits"], controlLastOrdinal=b["lastOrdinal"])
    period = None
    if driver is None:
        require(a["source"] == 1 and a["clockOut"], "requires same-card CLK OUT to TRIG")
        period = 100
        result["stimulus"] = "clk-out"
    else:
        require(a["source"] in (2, 3, 4) and not a["clockOut"] and not a["event"], "passive PFI input")
        rx_pin = int(a["source"] == 3)
        if "words" in driver:
            tx = binding(driver["id"])
            state = panel(driver)
            require(state["armed"] and state["end"] == "finished" and state["source"] == "pfi1-1k"
                    and rx_pin == 0, "requires PFI 1 square to PFI 0")
            period = 1_000_000
            result["stimulus"] = state["source"]
            result["sourceRound"] = state["round"]
            issued, enabled = driver["beganUS"], driver["activeUS"]
            closed = issued+driver["elapsedUS"]
        else:
            tx = binding(driver["module"])
            z = endpoint(driver)
            require(z["event"] > 0 and z["pin"] != rx_pin and z["source"] in (0, 1),
                    "requires opposite PFI event pin")
            require((z["source"] == 1 and z["clockOut"] and z["hits"] and not z["waits"]) or
                    (z["source"] == 0 and not z["clockOut"] and not z["hits"]), "sender stimulus")
            require(z["event"] not in (5, 10) or z["hits"], "missing record or reference trigger")
            issued = driver["receipts"][0]["cycle"]["beganUS"]
            enabled = issued
            closed = driver["receipts"][-1]["cycle"]["capturedUS"]
            result.update(stimulus="event", sender=z)
        require(tx[:2] == m[:2] and len(set(tx[2:4]+m[2:4])) == 4 and tx[4] != m[4] and tx[5] != m[5],
                "requires two different cards in one chassis")
        first = captures[0]["cycle"]
        ready = first["armedUS"] + first["readyDelayUS"]
        require(controls[-1]["cycle"]["publishedUS"] < ready < issued <= enabled <= closed,
                "receiver was not waiting before sender")
        # The host observes completion after a STOP and a polling delay.
        # This establishes overlap, never an electrical propagation delay.
        for row in captures:
            cycle = row["cycle"]
            require(cycle["armedUS"] < closed and enabled <= cycle["observedUS"] <= closed+20_000,
                    "no acquisition overlap")
        result.update(sourcePort=tx[4], waitingBeforeSourceUS=issued-ready,
                      observationAfterSourceUS=first["observedUS"]-issued)
    if period and a["segmentsPerArm"] == 2:
        result["timing"] = grid([r["spacingNS"] for r in on["receipts"]], period)
    return result


def read(path):
    def unique(items):
        out = dict(items)
        require(len(out) == len(items), "repeated key")
        return out
    return json.loads(Path(path).read_bytes(), object_pairs_hook=unique)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("receipt", type=Path, help="module-output or receiving live-ref-fast JSON")
    p.add_argument("--quiet", type=Path, help="earlier matching no-edge control")
    p.add_argument("--sender", type=Path, help="other module's CLI JSON")
    p.add_argument("--max-residual-ns", type=float, help="require two segments and bound the grid residual")
    args = p.parse_args()
    doc = read(args.receipt)
    if "words" in doc:
        require(not args.quiet and not args.sender, "panel test only")
        result = panel(doc)
    else:
        require(args.quiet, "missing --quiet control")
        result = compare(doc, read(args.quiet), read(args.sender) if args.sender else None)
    if args.max_residual_ns is not None:
        t = result.get("timing")
        require(t and 0 <= args.max_residual_ns < t["nominalPeriodNS"]/2 and
                t["maximumAbsResidualNS"] <= args.max_residual_ns, "reference grid disagreement")
    print(json.dumps(result, indent=2, allow_nan=False))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, TypeError, KeyError, IndexError, OverflowError, AttributeError, OSError) as exc:
        raise SystemExit(f"Unverified trial ({exc})")
