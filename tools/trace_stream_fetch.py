"""Replay conditioned SD200 rings through NI-SCOPE 26.8's tNormalAcq in memory.

No device or host application is opened. The reader and settings builder run
under Unicorn. Only complete disconnected four-round sessions are accepted.
Output positions within the two NI arrays are ordinals, not calibrated times.
"""
import argparse
from collections import Counter
from hashlib import sha256
from itertools import permutations
import json
from pathlib import Path
import struct
import sys

if __package__:
    from .verify_stream_codes import STEP, audit, channel, content, inspect, require, same
else:
    from verify_stream_codes import STEP, audit, channel, content, inspect, require, same


def offsets(mapping):
    """All bijections to [NI0-even, NI1-even, NI0-odd, NI1-odd]."""
    require(len(mapping) == 4 and all(m is None or type(m) is int and m in (0, 1)
                                      for m in mapping), "unexpected input labels")
    return [list(p) for p in permutations(range(4))
            if [mapping[i] for i in p] == [0, 1, 0, 1]]


class Recovered:
    """Check each NI word, then rebuild totals from the two returned arrays."""
    def __init__(self, reader):
        self.reader = reader
        self.hist = [Counter() for _ in range(4)]
        self.hashes = [sha256(), sha256()]
        self.groups = 0

    def take(self, block):
        require(len(block) == STEP, "short retained block")
        source = struct.unpack("<%dh" % (STEP // 2), block)
        arrays = self.reader.convert(2, source, left=True)
        require(len(arrays) == 2, "missing NI result")
        for i, data in enumerate(arrays):
            require(data == source[i::2], "NI converter changed ADC words or order")
            self.hashes[i].update(struct.pack("<%dh" % len(data), *data))
            self.hist[i].update(data[::2])
            self.hist[i+2].update(data[1::2])
        self.groups += STEP // 8

    def close(self, expected):
        require(self.groups == expected["groups"] > 0, "different retained length")
        result = [channel(i, hist, self.groups) for i, hist in enumerate(self.hist)]
        require(same(result, expected["lanes"]), "statistics differ from raw input")
        return [d.hexdigest() for d in self.hashes], [r["sum"] for r in result]


def classify(sums, groups, predicted):
    """Apply the disconnected test to each parity, without averaging a pair."""
    require(len(sums) == 4 and all(len(row) == 4 for row in sums)
            and len(predicted) == 2 and all(32 <= abs(d) <= 190 for d in predicted)
            and type(groups) is int and groups > 0, "invalid replay dimensions")
    mapping = []
    for a, b, c, z in zip(*sums):
        delta = [(2*x-a-z)/(2*groups) for x in (b, c)]
        ids = [i for i, d in enumerate(predicted) if abs(z-a) <= 3*groups
               and abs(delta[i] - d) <= max(4, abs(d)*0.12) and abs(delta[1-i]) <= 3]
        mapping.append(ids[0] if len(ids) == 1 else None)
    return mapping


def run(reader, archive, version, docs):
    root = archive / f"verified-v{version}"
    results = audit(root, version)
    reference = json.loads((docs / f"v{version}-positions.json").read_bytes())
    require(same(results, reference), "four-round report differs from session")
    records = []
    batches = [(c, item) for c in "AB"
               for item in (results[c] if isinstance(results[c], list) else [results[c]])]
    for card, result in batches:
        runs, sums = [], []
        for number, expected in enumerate(result["runs"], result["runs"][0]["round"]):
            suffix = "" if number == 1 else f"-{number}"
            path = content(root / f"v{version}-stream-front{suffix}", card + ".pxstream")
            replay = Recovered(reader)
            report, _, _ = inspect(path, retained_block=replay.take)
            require(report["card"] == card and report["registryID"] == expected["registryID"]
                    and report["sha256"] == expected["frameSHA256"]
                    and report["probeVersion"] == version and number == expected["round"]
                    and all(lane["atMinRail"] == lane["atMaxRail"] == 0 for lane in expected["lanes"]),
                    "changed session or clipped data")
            hashes, totals = replay.close(expected)
            runs.append(dict(round=number, frameSHA256=report["sha256"], niArraySHA256=hashes))
            sums.append(totals)
        mapping = classify(sums, result["groups"], result["predictedDeltaCodes"])
        require(mapping == [lane["internalInput"] for lane in result["lanes"]],
                "independent NI response classification differs")
        orders = offsets(mapping)
        require(bool(orders) == result["consistent"], "inconsistent assignment")
        records.append(dict(card=card, version=version, divisor=result["divider"],
                            tableSHA256=result["tableSHA256"], groupsPerRun=result["groups"],
                            inputByArrayAndParity=[mapping[::2], mapping[1::2]],
                            consistentPermutations=orders, runs=runs))
    return records


def main():
    if not __debug__:
        sys.exit("NI trace checks require assertions")
    from trace_fetch import Normal, Settings
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("packages", type=Path)
    ap.add_argument("archive", type=Path)
    ap.add_argument("versions", type=int, nargs="+")
    ap.add_argument("--docs", type=Path, default=Path(__file__).resolve().parents[1] / "docs")
    args = ap.parse_args()
    require(len(set(args.versions)) == len(args.versions)
            and all(125 <= v < 10000 for v in args.versions), "invalid session list")
    user, kernel = Settings(args.packages).compute(3, 1, True)
    require(user == (1, 1, 10, 2, 2, 2) and kernel == (4, 2, 2), "unexpected NI format")
    reader = Normal(args.packages)
    records = []
    for version in args.versions:
        data = run(reader, args.archive, version, args.docs)
        records.extend(data)
        print(f"v{version}", [d["inputByArrayAndParity"] for d in data], file=sys.stderr, flush=True)
    groups = sum(d["groupsPerRun"] * len(d["runs"]) for d in records)
    print(json.dumps(dict(niSettings=user, kernelSettings=kernel, observations=records,
                          groups=groups, codes=4*groups, windows=groups*8//STEP,
                          physicalChannelsVerified=False, sampleOrderVerified=False,
                          voltageVerified=False, timebaseVerified=False),
                     sort_keys=True, indent=2, allow_nan=False))


if __name__ == "__main__":
    main()
