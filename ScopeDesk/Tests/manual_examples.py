"""Run the guide's MCP examples against fresh, demo-only stdio sessions."""
from pathlib import Path
import json
import math
import sys

sys.dont_write_bytecode = True
from mcp_session import Client

ROOT = Path(__file__).resolve().parents[1]
# These sections describe existing frames rather than opening their own.
SETUP = {
    ("MCP", "Peak detection and averaging"): (4, {}),
    ("MCP", "Reusing workbench analysis settings"): (1, {"shape": "nrz"}),
    ("MCP", "Comparing frames"): (2, {}),
    ("Meters", "MCP and export"): (1, {"frequencyHz": 10000}),
}


def sections(folder):
    for path in sorted(folder.glob("*.md")):
        title, examples = "", []
        for line, text in enumerate(path.read_text(encoding="utf8").splitlines(), 1):
            if text.startswith(("## ", "### ")):
                if examples:
                    yield path.stem, title, examples
                title, examples = text.split(" ", 1)[1], []
            if text.lstrip().startswith('{"name":"scope_'):
                examples.append((line, json.loads(text)))
        if examples:
            yield path.stem, title, examples


def check(name, args, result):
    if name == "pcm" and args["protocol"] == "tdm":
        assert result["eventMap"] == {"stride": 4, "offsets": {"PCM0": 0, "PCM3": 3}}
    if name == "audio" and args["channel"] == "PCM3":
        assert abs(result["audio"]["fundamentalHz"] - 3000) < 0.01
    if name == "decode" and args.get("offset") == 2975:
        event = result["events"][0]
        assert event["first"] == 190402
        assert [event["fields"][key] for key in ("sample", "frame", "slot")] == ["4592", "743", "3"]
    if name == "vsa" and args["modulation"] == "qam16":
        v = result["vsa"]
        assert abs(v["frequencyOffsetHz"] - 420) < 1 and 0.28 < v["evmRMSPercent"] < 0.30
        assert 50.7 < v["merDB"] < 51
    if name == "ddc" and args["channel"] == "M":
        source = result["sourceMap"]
        assert [source[key] for key in ("sourceFirst", "sourceStride", "sourceDelaySamples")] == [416, 8, 375]
    if name == "rf" and args.get("channelCenterHz") == 1e6:
        rf = result["rf"]
        assert math.isclose(rf["peak"]["toneDBm"], 3.9794, abs_tol=0.001)
        assert abs(rf["channel"]["lowerDBc"] + 20) < 0.01 and abs(rf["channel"]["upperDBc"] + 30) < 0.01
    if name == "rf" and args.get("segmentCount"):
        page = result["trend"]
        assert len(page["power"]) == args["segmentCount"] and page["firstSample"] == args["first"]
    if name == "rf" and args.get("holdFrameIds"):
        held = result["hold"]
        assert held["segmentsPerFrame"] == [2, 4] and held["peakBin"] == 2
        assert math.isclose(result["traces"]["meanPower"][0], 0.5)
        assert math.isclose(held["traces"]["meanPower"][0], 19 / 6)
        assert math.isclose(held["traces"]["minPower"][0], 0.5)
        assert math.isclose(held["traces"]["maxPower"][0], 4.5)


def run(language, groups):
    count, called, catalog = 0, set(), set()
    for doc, title, examples in groups:
        client = Client("--language", language)
        try:
            if not catalog:
                catalog = {tool["name"][6:] for tool in client.rpc("tools/list")["tools"]}
            n, initial = SETUP.get((doc, title), (0, {}))
            for _ in range(n):
                client.call("open", source="demo", **initial)
            for line, example in examples:
                name, args = example["name"][6:], example["arguments"]
                assert name != "open" or args["source"] == "demo"
                try:
                    check(name, args, client.call(name, **args))
                except Exception as error:
                    raise AssertionError(f"{doc}.md line {line} ({title}, {name})") from error
                called.add(name)
                count += 1
        finally:
            client.close()
    assert called and catalog == called, ("missing manual examples", catalog - called)
    print(f"Manual examples ({language}) passed: {count} calls across {len(called)} tools, including zero span and 16-QAM")


def main():
    english = list(sections(ROOT / "Manual" / "en" / "Docs"))
    chinese = list(sections(ROOT / "Docs"))
    assert len(english) == len(chinese)
    aligned = []
    for (doc, title, en), (other, _, zh) in zip(english, chinese):
        assert doc == other and [body for _, body in en] == [body for _, body in zh], (doc, title)
        aligned.append((doc, title, zh))
    run("en", english)
    run("zh-Hans", aligned)


if __name__ == "__main__":
    main()
