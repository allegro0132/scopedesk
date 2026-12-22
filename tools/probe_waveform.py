"""Export an independently decoded PFI 1 trace from a v291 or newer loopback recording."""
import argparse
from array import array
import csv
from hashlib import sha256
import json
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
            levels["rangeMV"] == 10000 and levels["bandMHz"] == 20 and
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
                nominalGroupNS=400, trigger=burst["trigger"], matchingColumns=hits,
                controlColumn=control, estimatedInput=channel, timebaseVerified=False,
                calibrated=False, scales=levels["scales"], lanes=lanes), traces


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
            label(left-18,y+6,str(level),16,faint,align="end")
        label(54,top+height/2+5,"V",17,faint,align="middle")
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
                    y = screen((chunk[j]*factor["mvPerCode"]+factor["zeroMV"])/1000)
                    points.append(f"{x},{y}")
            add(f'<polyline points="{" ".join(points)}" fill="none" stroke="{color}" '
                f'stroke-width="1.65" stroke-linejoin="round" stroke-opacity="0.95"/>')

    label(56,48,"ScopeDesk     /     NI PXIe-5160     /     "+card,17,green,600)
    label(1380,48,"10 Vpp     ·     1 MΩ     ·     DC     ·     20 MHz",18,faint,500,"end")
    label(56,100,f"PFI 1  →  CH {hit}     同卡回环实测",35,pale,600)
    label(1380,95,f"ADC  L{hit}  +  L{hit+2}      /      {row['fullCycles']} 个完整周期",19,pale,500,"end")
    line(56,127,1384,127)
    for n,(title,value) in enumerate([
            ("频率 · 标称时基",f"{row['frequencyHz']/1000:.3f} kHz"),
            ("占空比",f"{row['duty']*100:.2f}%"),
            ("平台电压差 · 估算",f"{row['amplitudeMV']/1000:.3f} V"),
            ("低 / 高电平 · 估算",f"{row['lowMV']/1000:.3f} / {row['highMV']/1000:.3f} V")]):
        x = 56+328*n
        label(x,162,title,17,faint)
        label(x,202,value,30,pale,600)
    label(56,251,"局部波形    5 ms",22,pale,600)
    label(930,251,f"CH {hit}  ·  ADC L{hit}",18,green,600)
    label(1145,251,f"未接线对照  ·  ADC L{control}",18,orange,600)
    zoom = detail(analysis)
    plot(280,207,zoom,12500,10,zoom)
    label(56,578,"输出前后    100 ms",22,pale,600)
    label(1377,578,"0 ms 为首个实测上升沿",17,faint,400,"end")
    edge = row["risingGroups"][0]
    plot(605,154,edge-50000,250000,10,edge)
    line(56,819,1384,819)
    label(56,855,"按本卡校准表换算   ·   标称组间隔 400 ns   ·   完整周期统计已排除关断时的末尾脉冲",17,faint)
    label(1380,855,analysis["frameSHA256"][:16],16,faint,400,"end")
    add("</svg>")
    return "\n".join(parts)+"\n"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stream", type=Path)
    parser.add_argument("--csv", type=Path, help="write the 5 ms detail as ADC codes")
    parser.add_argument("--svg", type=Path, help="write a trace with calibration-table estimates")
    args = parser.parse_args()
    a, traces = verify(args.stream)
    targets = [x for x in (args.csv, args.svg) if x]
    require(len(set(x.resolve() for x in targets)) == len(targets) and
            all(not p.exists() and not p.is_symlink() for p in targets), "choose unused output paths")
    if args.svg:
        with args.svg.open("x", encoding="utf-8") as out:
            out.write(trace_svg(a, traces))
    if args.csv:
        export_csv(args.csv, a, traces)
    print(json.dumps(a, indent=2, allow_nan=False))


if __name__ == "__main__":
    try:
        main()
    except (KeyError, ValueError, OSError, TypeError, IndexError, OverflowError) as error:
        sys.exit("Cannot verify loopback: "+str(error))
