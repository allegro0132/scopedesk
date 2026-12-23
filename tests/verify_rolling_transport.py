"""Cross-check the C++ publication, Swift reader and Python receipt fields."""
from pathlib import Path
import json
import struct
import sys

from tools.verify_rolling import receipt, joint, throughput, PERIOD


def check(transport, result, *, paired=False):
    # PXIeRollingInfo and the final 16 words are separated by either
    # simulated payloads or compact test headers with first/last words.
    with transport.open("rb") as f:
        api, rid, previous, method, number, front, bias, ratio, running = struct.unpack("<QQQ6I", f.read(48))
        f.seek(-640 if paired else -128, 2)
        x = struct.unpack("<16Q", f.read(128))
        if paired:
            before = list(struct.unpack("<32Q", f.read(256)))
            after = list(struct.unpack("<32Q", f.read(256)))
            assert after == result["launch"]["words"]
            after[25] |= 0xffffffff
            after[29] &= ~64
            after[31] = 0
            assert before == after
    low = (1 << 32)-1
    assert result["version"] == api-0x51600000+5 and result["registryID"] == hex(rid)
    assert result["elapsedUS"] == x[6] and result["startCursor"] == x[3]
    assert x[1] == method << 32 | number and previous == x[2]
    assert x[8] >> 32 == x[0] & low and x[10] == 1 << 32 | ratio
    assert running == 15 and x[9] >> 32 == 31 and x[9] & low == 0x7c7f and x[15] == 0
    fields = dict(Method=method, Round=number, Frames=x[0] & low, Raw=x[4], Stop=x[5], Previous=x[2],
                  Bytes=x[7], HighWater=x[8] & low, Restored=1, Retained=0, Stage=x[13] >> 32,
                  Failure=x[13] & low, Issue=x[15] & low, ErrorAt=x[14] & low,
                  ErrorValue=x[14] >> 32, Clock=x[9] >> 32, Ratio=x[10] & low, Front=front,
                  Offset0=bias & 65535, Offset1=bias >> 16, Ready=x[0] >> 32, Returned=1)
    assert receipt(result, paired=paired) == fields
    if paired or transport.suffix == ".transport":
        # Rebuild required cursor from the independent per-lap index.
        block = 491520 if result["rate"] < 200 else 7864320
        lap = (1 << 28)//block + 3
        lags, transfers = [], []
        with transport.open("rb") as f:
            f.seek(48)
            for n in range(fields["Frames"]):
                turn, local = divmod(n, lap)
                pace = local*block if local < lap-3 else 1 << 28
                required = (turn << 28) + pace + block + 4416
                record = f.read(336)
                lags.append(struct.unpack_from("<Q", record, 24)[0]-required)
                if paired:
                    assert struct.unpack_from("<I", record, 48)[0] == n
                    transfers.append(tuple(before[12] + t for t in struct.unpack_from("<QQ", record, 32)))
            assert min(lags) >= 0 and len(f.read()) == (640 if paired else 128)
        assert result["backlog"] == dict(latestBytes=lags[-1], peakBytes=max(lags))
        return transfers


def check_pair(base):
    data = json.loads((base/"dual.pxlive/index.json").read_bytes())
    a, b = data["receipt"], data["paired"][0]["receipt"]
    tx = check(base/"live-A.pair", a, paired=True)
    rx = check(base/"live-B.pair", b, paired=True)
    assert joint(a, b)["phaseVerified"] is False
    rate = throughput([a, b])
    assert rate["card"] == "AB" and rate["uniqueBytes"] == 2*a["acquiredBytes"]
    assert rate["payloadMBs"] == round(2*a["acquiredBytes"]/max(a["elapsedUS"], b["elapsedUS"]), 5)
    assert rate["hostMBs"] == round(2*a["acquiredBytes"]/a["elapsedHostUS"], 5)
    assert rate["phaseVerified"] is False and rate["pressureStop"] is False
    latest = max(a["launch"]["words"][11], b["launch"]["words"][7])
    for (start, end), (other, stop) in zip(tx, rx):
        assert latest <= start < end <= other < stop
        latest = stop
    assert len(tx) == len(rx) == a["frames"] and b["launch"]["words"][31] >= latest
    for r in (a, b):
        words = r["launch"]["words"]
        warm = r["rate"] in (270, 278) or (r["rate"], r["card"]) in ((250, "A"), (263, "B"))
        assert (r["previousStop"] > 0) == warm == (r["round"] == 2)
        assert words[24] >> 24 & 0xff == (0x67 if warm else 0x66)
        for change in (dict(round=1, previousStop=0) if warm else dict(round=2, previousStop=1 << 24),
                       dict(launch=dict(words=words[:24] + [words[24] ^ (1 << 24)] + words[25:]))):
            try:
                receipt(dict(r, **change), paired=True)
            except ValueError:
                continue
            raise AssertionError(("mismatched rolling restart", r["card"]))
        for index, bad in ((0, words[0] ^ (1 << 32)), (1, 0), (2, 0), (12, 0), (14, 1), (15, 1),
                           (18, words[18] | (1 << 32)), (23, 0), (24, words[24] ^ 2), (25, 999),
                           (26, 0), (27, 0), (28, 0), (29, words[29] & ~64), (31, 0)):
            v = words.copy()
            v[index] = bad
            try:
                receipt(dict(r, launch=dict(words=v)), paired=True)
            except ValueError:
                continue
            raise AssertionError((r["card"], index))
    print("Both paired receipts match every transfer and reject 30 damaged launch fields")


if __name__ == "__main__":
    base = Path(sys.argv[1])
    check(base/"live.bin", json.loads((base/"offline.pxlive/index.json").read_bytes())["receipt"])
    check_pair(base)
    if len(sys.argv) == 3 and sys.argv[2] == "--transport":
        for rate in (250, 263, 270, 278):
            check_pair(base/f"pair{rate}")
        for rate in PERIOD:
            model = base/f"{rate}.transport"
            check(model, json.loads(model.with_suffix(".transport.json").read_bytes()))
    print("C++ running/header and terminal words, Swift receipt, and Python registry reconstruction match")
