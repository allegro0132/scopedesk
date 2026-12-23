"""Export an independently decoded PFI 1 trace from a v291 or newer loopback recording."""
import argparse
from array import array
import csv
from hashlib import sha256
import json
import math
from pathlib import Path
import sys
from xml.sax.saxutils import escape

if __package__:
    from .verify_probe_burst import inspect
    from .verify_session import require
    from .verify_stream_levels import read
else:
    from verify_probe_burst import inspect
    from verify_session import require
    from verify_stream_levels import read


def transitions(values, lo, hi):
    """Use the middle of the two plateaus for an independent full-record count."""
    require(-512 <= lo < hi <= 511 and hi-lo >= 16, "unresolved plateaus")
    previous = None
    rising, falling = [], []
    for i, code in enumerate(values):
        level = code*2 > lo+hi
        if level != previous:
            if previous is not None:
                (rising if level else falling).append(i)
            previous = level
    require(2 <= len(rising) == len(falling) and
            all(a < b < c for a,b,c in zip(rising, falling, rising[1:]+[len(values)])),
            "not a bounded train of complete high intervals")
    periods = [b-a for a,b in zip(rising, rising[1:])]
    widths = [b-a for a,b in zip(rising[:-1], falling)]
    n = len(periods)
    return dict(risingGroups=rising, fallingGroups=falling, fullCycles=n,
                periodGroups=[min(periods), max(periods)], highGroups=[min(widths), max(widths)],
                frequencyHz=n*2500000/sum(periods), duty=sum(widths)/sum(periods),
                finalHighGroups=falling[-1]-rising[-1])


def samples(data, lane):
    words = array("h", data)
    if sys.byteorder != "little":
        words.byteswap()
    return array("h", (x >> 6 for x in words[lane::4]))


def verify(path):
    report, burst, raw = inspect(path)
    levels, = read(path)
    require(levels["card"] == report["card"] and levels["version"] == report["probeVersion"] and
            levels["frameSHA256"] == report["sha256"] and levels["divisor"] == 500 and
            (levels["rangeMV"],levels["bandMHz"],report["front"]["pfi1"].get("probeX",1)) in
            ((10000,20,1),(1000,20,10),(1000,300,10)) and
            levels["tableSHA256"] == report["front"]["tableSHA256"], "capture and estimates disagree")
    hits = burst["matchedLanes"]
    require(hits in ([0,2], [1,3]), "expected exactly one gated pair of ADC columns")
    channel = hits[0]
    scale = levels["scales"][channel]
    require(scale["columns"] == hits and scale["input"] == channel, "incorrect scale columns")
    start = report["front"]["pfi1"]["startUS"]
    stop = report["front"]["pfi1"]["stopUS"]
    traces, lanes = [], []
    for lane in hits:
        values = samples(raw, lane)
        row = burst["active"]["lanes"][lane]
        lo, hi = row["lowQuartileCode"], row["highQuartileCode"]
        edges = transitions(values, lo, hi)
        first, last = edges["risingGroups"][0], edges["fallingGroups"][-1]
        require(abs(first*0.4-start) < 1500 and abs(last*0.4-stop) < 1500 and
                edges["fullCycles"] >= row["completeCycles"] and
                990 <= edges["frequencyHz"] <= 1010 and 0.45 <= edges["duty"] <= 0.55,
                "transitions outside the verified interval or period range")
        step = scale["mvPerCode"]
        zero = scale["zeroMV"]
        lanes.append(dict(lane=lane, lowCode=lo, highCode=hi, lowMV=lo*step+zero,
                          highMV=hi*step+zero, amplitudeMV=(hi-lo)*step,
                          railSamples=values.count(-512)+values.count(511), **edges))
        traces.append(values)
    control = 1-channel
    require(not burst["active"]["lanes"][control]["candidate"], "unexpected control signal")
    traces.append(samples(raw, control))
    return dict(card=report["card"], version=report["probeVersion"], origin=report["origin"],
                frameSHA256=report["sha256"], retainedSHA256=sha256(raw).hexdigest(),
                nominalGroupNS=400, rangeMV=levels["rangeMV"], bandMHz=levels["bandMHz"],
                trigger=burst["trigger"], matchingColumns=hits,
                controlColumn=control, estimatedInput=channel, timebaseVerified=False,
                calibrated=False, scales=levels["scales"], lanes=lanes), traces


def plateau(values, edges, step, zero):
    """Compare 4–24 µs and 400–450 µs after each transition, leaving the last high out."""
    cycles = edges["fullCycles"]
    rise = edges["risingGroups"][:-1]
    fall = edges["fallingGroups"][:-1]
    periods = edges["risingGroups"][1:]
    require(cycles > 0 and len(rise) == len(fall) == cycles and
            all(a+1125 <= b and b+1125 <= c for a,b,c in zip(rise,fall,periods)),
            "too short for a plateau comparison")

    def mean(edge, start, count):
        return zero+step*sum(sum(values[i+start:i+start+count]) for i in edge)/(cycles*count)

    high0, low0 = mean(rise,10,50), mean(fall,10,50)
    high1, low1 = mean(rise,1000,125), mean(fall,1000,125)
    span = high1-low1
    require(span > 0, "unresolved plateaus")
    return dict(earlyHighMV=high0, earlyLowMV=low0, lateHighMV=high1, lateLowMV=low1,
                lateSpanMV=span, riseDeviationPct=(high0-high1)*100/span,
                fallDeviationPct=(low0-low1)*100/span)


def p6139b(analysis, traces):
    """The operator supplies the 10X ratio. Nothing here changes the saved ADC codes."""
    levels = []
    for lane, values in zip(analysis["lanes"], traces):
        scale = analysis["scales"][lane["lane"] % 2]
        levels.append(plateau(values, lane, scale["mvPerCode"], scale["zeroMV"]))
    require(len(levels) == 2, "both ADC lanes needed")
    metrics = {k: (levels[0][k]+levels[1][k])/2 for k in levels[0]}
    return dict(model="P6139B", attenuation=10, selectedByOperator=True, earlyUS=[4,24], lateUS=[400,450],
                lanes=levels, average=metrics, estimatedTipVpp=metrics["lateSpanMV"]*0.01,
                nominalCodeStepMV=analysis["scales"][analysis["estimatedInput"]]["mvPerCode"])


def plateau_rows(analysis, traces):
    """Average the two ADC lanes, aligning each high/low phase to its own edge.

    Rows are non-overlapping 2 µs means. Only complete high/low pairs enter
    the result. A common end time avoids padding across an early transition.
    """
    require(analysis.get("probe", {}).get("attenuation") == 10 and
            len(analysis["lanes"]) == 2 and len(traces) >= 2, "a P6139B measurement is required")
    metrics = analysis["probe"]["average"]
    periods = []
    shortest = 1250
    for lane, data in zip(analysis["lanes"], traces):
        require(not lane["railSamples"], "clipped measurement")
        rise, fall = lane["risingGroups"], lane["fallingGroups"]
        require(len(rise) == len(fall) == lane["fullCycles"]+1 and
                0 <= rise[0] < rise[-1] < len(data), "wrong cycle count")
        for a,b,c in zip(rise,fall,rise[1:]):
            shortest = min(shortest,b-a,c-b)
        periods.append((data,rise[:-1],fall[:-1]))
    require(shortest >= 1125, "not enough plateau data")
    scale = analysis["scales"][analysis["estimatedInput"]]
    span = metrics["lateSpanMV"]
    require(span > 0, "missing amplitude")
    rows = []
    for start in range(0, shortest-4, 5):
        high = low = 0.0
        for data,rise,fall in periods:
            def mv(indices):
                total = sum(sum(data[i+start:i+start+5]) for i in indices)
                return scale["zeroMV"]+scale["mvPerCode"]*total/(5*len(indices))
            high += mv(rise)/2
            low += mv(fall)/2
        rows.append((start*2//5, start*2//5+2, high, low,
                     100*(high-metrics["lateHighMV"])/span, 100*(low-metrics["lateLowMV"])/span))
    return rows


def plateau_svg(analysis, rows):
    """Reveal slow settling apart from edge shape and nominal probe ratio."""
    probe = analysis["probe"]
    metrics = probe["average"]
    pale, faint, grid = "#edf6ff", "#a5b6cb", "#2a384b"
    green, orange = "#4ce3c4", "#ffc25f"
    parts = ['<svg xmlns="http://www.w3.org/2000/svg" width="1440" height="800" viewBox="0 0 1440 800">',
             '<rect width="1440" height="800" fill="#0b111c"/>']
    def label(x,y,value,sz=17,color=faint,anchor="start"):
        parts.append(f'<text x="{x}" y="{y}" font-family="Helvetica Neue, Hiragino Sans GB, sans-serif" '
                     f'font-size="{sz}" fill="{color}" text-anchor="{anchor}">{escape(str(value))}</text>')
    def line(x,y,u,v,color=grid):
        parts.append(f'<path d="M{x} {y}L{u} {v}" stroke="{color}" fill="none"/>')
    card, channel = analysis["card"], analysis["estimatedInput"]
    label(60,48,f"ScopeDesk    /    PXIe-5160    /    {card}    /    CH {channel}",18,green)
    label(1380,48,f"{analysis['rangeMV']//1000} Vpp    ·    1 MΩ    ·    DC    ·    {analysis['bandMHz']} MHz",18,faint,"end")
    label(60,104,"P6139B  10×     /     Square-wave Plateau Error",33,pale)
    label(1380,100,"Baseline is the mean level 400–450 µs after each edge",19,faint,"end")
    line(60,130,1380,130)
    for x,key,value,ink in [(60,"Input Plateau Difference",f"{metrics['lateSpanMV']:.2f} mV",pale),
                            (390,"Estimated Probe Tip Voltage",f"{probe['estimatedTipVpp']:.3f} Vpp",pale),
                            (720,"4–24 µs After Rising Edge",f"{metrics['riseDeviationPct']:+.2f}%",green),
                            (1050,"4–24 µs After Falling Edge",f"{metrics['fallDeviationPct']:+.2f}%",orange)]:
        label(x,169,key)
        label(x,211,value,31,ink)

    subset = [r for r in rows if r[0]>=4]
    limit = max(1, math.ceil(max(abs(v) for r in subset for v in r[4:])*2.2)/2)
    def x(us):
        return round(115+us*2.5,2)
    def y(pct):
        return round(460-pct*177/limit,2)
    for start,end,name in [(4,24,"Early Window"),(400,450,"Baseline")]:
        parts.append(f'<rect x="{x(start)}" width="{x(end)-x(start)}" y="283" height="354" '
                     'fill="#9cc8fc" fill-opacity="0.13"/>')
        label(x((start+end)/2),268,name,16,faint,"middle")
    for i in range(11):
        u = x(i*50)
        line(u,283,u,637)
        label(u,669,i*50,16,faint,"middle")
    for i in range(-2,3):
        pct = i*limit/2
        line(x(0),y(pct),x(500),y(pct),grid if i else "#66788f")
        label(98,y(pct)+6,f"{pct:g}%",16,faint,"end")
    for col,ink in [(4,green),(5,orange)]:
        points = " ".join(f"{x(r[0]+1)},{y(r[col])}" for r in subset)
        parts.append(f'<polyline points="{points}" stroke="{ink}" stroke-width="2.5" '
                     'stroke-linejoin="round" fill="none"/>')
    label(740,709,"Nominal time from rising or falling edge  /  µs",18,pale,"middle")
    count = ", ".join(f"L{r['lane']} × {r['fullCycles']}" for r in analysis["lanes"])
    label(60,759,f"{count} cycles    ·    2 µs averaging per point    ·    Error normalized to input plateau difference    ·    First 4 µs omitted")
    label(1380,759,analysis["frameSHA256"][:16],16,faint,"end")
    return "".join(parts)+"</svg>"


def detail(analysis):
    return analysis["lanes"][0]["risingGroups"][0]+10*2500-625


def export_csv(path, analysis, traces):
    columns = analysis["matchingColumns"]+[analysis["controlColumn"]]
    with path.open("x", newline="", encoding="utf-8") as f:
        out = csv.writer(f)
        out.writerow(["group", "nominalTimeUS"]+[f"L{i}_code" for i in columns])
        start = detail(analysis)
        for index in range(start, start+12500):
            out.writerow([index, f"{index*0.4:.1f}"]+[v[index] for v in traces])


def trace_svg(analysis, traces):
    row = analysis["lanes"][0]
    hit = analysis["matchingColumns"][0]
    card = analysis["card"]
    probe = analysis.get("probe")
    control = analysis["controlColumn"]
    pale, faint, grid = "#edf6ff", "#a5b6cb", "#2a384b"
    green, orange = "#4ce3c4", "#ffc25f"
    parts = ['<svg xmlns="http://www.w3.org/2000/svg" width="1440" height="900" viewBox="0 0 1440 900">',
             '<rect width="1440" height="900" fill="#0b111c"/>']
    add = parts.append

    def label(x, y, value, size=17, ink=pale, weight=400, align="start"):
        add(f'<text x="{x}" y="{y}" font-family="Helvetica Neue, Hiragino Sans GB, sans-serif" '
            f'font-size="{size}" fill="{ink}" font-weight="{weight}" text-anchor="{align}">{escape(str(value))}</text>')

    def line(x, y, u, v, ink=grid):
        add(f'<path d="M{x} {y}L{u} {v}" stroke="{ink}" fill="none" stroke-width="1"/>')

    def plot(top, height, first, count, ticks, origin):
        left, width, lower, upper = 108, 1260, -0.5, 4
        def screen(code):
            return round(top+height*(upper-code)/(upper-lower), 2)
        add(f'<rect x="{left}" y="{top}" width="{width}" height="{height}" fill="#101b2a"/>')
        for i in range(ticks+1):
            x = left+width*i/ticks
            line(x,top,x,top+height)
            label(x,top+height+26, f"{(first+count*i/ticks-origin)/2500:g}", 16, faint, align="middle")
        for level in range(5):
            y = screen(level)
            line(left,y,left+width,y,grid if level else "#4a637e")
            label(left-18,y+6,str(level*100 if probe else level),16,faint,align="end")
        label(41,top+height/2+5,"mV" if probe else "V",17,faint,align="middle")
        label(left+width+35,top+height+26,"ms",16,faint,align="middle")
        for lane, data, color in [(hit,traces[0],green),(control,traces[2],orange)]:
            factor = analysis["scales"][lane%2]
            points = []
            for i in range(width):
                a, b = first+i*count//width, first+(i+1)*count//width
                chunk = data[a:b]
                # Emit both extrema in their original temporal order.
                indices = sorted({0,chunk.index(min(chunk)),chunk.index(max(chunk)),len(chunk)-1})
                for j in indices:
                    x = round(left+width*(a+j-first)/count, 2)
                    y = screen((chunk[j]*factor["mvPerCode"]+factor["zeroMV"])/(100 if probe else 1000))
                    points.append(f"{x},{y}")
            add(f'<polyline points="{" ".join(points)}" fill="none" stroke="{color}" '
                f'stroke-width="1.65" stroke-linejoin="round" stroke-opacity="0.95"/>')

    label(56,48,"ScopeDesk     /     NI PXIe-5160     /     "+card,17,green,600)
    label(1380,48,f"{analysis['rangeMV']//1000} Vpp     ·     1 MΩ     ·     DC     ·     {analysis['bandMHz']} MHz",18,faint,500,"end")
    route = f"PFI 1  →  P6139B  10×  →  CH {hit}" if probe else f"PFI 1  →  CH {hit}     Same-board Loopback"
    label(56,100,route,35,pale,600)
    label(1380,95,f"ADC  L{hit}  +  L{hit+2}      /      {row['fullCycles']} complete cycles",19,pale,500,"end")
    line(56,127,1384,127)
    if probe:
        amplitude = ("CH Input · Plateau Voltage Difference",f"{probe['average']['lateSpanMV']:.1f} mV")
        voltages = ("Probe Tip · 10× Estimate",f"{probe['estimatedTipVpp']:.3f} Vpp")
    else:
        amplitude = ("Plateau Voltage Difference · Estimated",f"{row['amplitudeMV']/1000:.3f} V")
        voltages = ("Low / High Levels · Estimated",f"{row['lowMV']/1000:.3f} / {row['highMV']/1000:.3f} V")
    for n,(title,value) in enumerate([
            ("Frequency · Nominal Timebase",f"{row['frequencyHz']/1000:.3f} kHz"),
            ("Duty Cycle",f"{row['duty']*100:.2f}%"),
            amplitude, voltages]):
        x = 56+328*n
        label(x,162,title,17,faint)
        label(x,202,value,30,pale,600)
    label(56,251,"Waveform Detail    5 ms",22,pale,600)
    label(930,251,f"CH {hit}  ·  ADC L{hit}",18,green,600)
    label(1145,251,f"Disconnected Control  ·  ADC L{control}",18,orange,600)
    zoom = detail(analysis)
    plot(280,207,zoom,12500,10,zoom)
    label(56,578,"Around Output    100 ms",22,pale,600)
    label(1377,578,"0 ms is the first measured rising edge",17,faint,400,"end")
    edge = row["risingGroups"][0]
    plot(605,154,edge-50000,250000,10,edge)
    line(56,819,1384,819)
    note = ("Vertical axis is CH input   ·   Mean 400–450 µs after edge   ·   Nominal group interval 400 ns   ·   Probe attenuation specified by operator"
            if probe else "Converted with the board calibration table   ·   Nominal group interval 400 ns   ·   Complete-cycle statistics exclude the final pulse at shutdown")
    label(56,855,note,17,faint)
    label(1380,855,analysis["frameSHA256"][:16],16,faint,400,"end")
    add("</svg>")
    return "\n".join(parts)+"\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stream", type=Path)
    parser.add_argument("--csv", type=Path, help="write the 5 ms detail as ADC codes")
    parser.add_argument("--svg", type=Path, help="write a trace with calibration-table estimates")
    parser.add_argument("--probe", choices=["P6139B"], help="account for an operator-confirmed passive 10X probe")
    parser.add_argument("--plateau-csv", type=Path, help="write two-lane means in 2 µs intervals")
    parser.add_argument("--plateau-svg", type=Path, help="plot high/low deviations from the late plateau")
    args = parser.parse_args()
    a, traces = verify(args.stream)
    factor = a["trigger"].get("probeX")
    require(not (args.probe and factor == 1), "operator selection contradicts the saved wiring")
    if args.probe or factor == 10:
        a["probe"] = p6139b(a, traces)
    rows = plateau_rows(a, traces) if args.plateau_csv or args.plateau_svg else None
    targets = [x for x in (args.csv, args.svg, args.plateau_csv, args.plateau_svg) if x]
    require(len(set(x.resolve() for x in targets)) == len(targets) and
            all(not p.exists() and not p.is_symlink() for p in targets), "choose unused output paths")
    if args.svg:
        with args.svg.open("x", encoding="utf-8") as out:
            out.write(trace_svg(a, traces))
    if args.csv:
        export_csv(args.csv, a, traces)
    if args.plateau_svg:
        with args.plateau_svg.open("x", encoding="utf-8") as out:
            out.write(plateau_svg(a, rows))
    if args.plateau_csv:
        with args.plateau_csv.open("x", newline="", encoding="utf-8") as out:
            writer = csv.writer(out)
            writer.writerow(["startUS","endExclusiveUS","highMV","lowMV","highDeviationPct","lowDeviationPct"])
            writer.writerows(rows)
    print(json.dumps(a, indent=2, allow_nan=False))


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, OSError, TypeError, IndexError, OverflowError) as error:
        sys.exit("Cannot verify loopback: "+str(error))
