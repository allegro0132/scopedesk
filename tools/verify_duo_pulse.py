"""Explain a v278 PXI_Trig0 start on one host timeline after full archive checks."""
from argparse import ArgumentParser
from pathlib import Path
import json

if __package__:
    from .verify_duo import verify_with_reports
    from .verify_ring import FIXED
    from .verify_launch import MASK, order, same, start
    from .verify_session import require
else:
    from verify_duo import verify_with_reports
    from verify_ring import FIXED
    from verify_launch import MASK, order, same, start
    from verify_session import require


# The setup observations occupy one byte. A compact code replaces neither
# of the two independent 24-bit reads of the selected input.
SETUP = {0x61: (0, 0), 0x62: (2, 2), 0x63: (0, 0x4000),
         0x64: (2, 0x4000), 0x65: (0x4000, 0x4000), 0x66: (2, 0x3c076)}


def timeline(index, reports, transfers):
    version, duration, timing = index["probeVersion"], index["requestedSeconds"], index["timing"]
    require(type(version) is int and version == 278 and index["format"] == "SD200U02" and
            index["referenceSource"] == "PXI_Clk10" and index["divisor"] == 6250 and
            timing["phaseVerified"] is False and timing["triggerShared"] is True and
            index["timebaseVerified"] is False and len(reports) == len(transfers) == 2,
            "expected a v278 dual stream with a shared pulse")
    a, b = words = [r["sharedStart"]["words"] for r in reports]
    rows = []
    for i, (card, receipt, vector) in enumerate(zip("AB", reports, words)):
        require(receipt["card"] == card and receipt["origin"] == index["origin"] and
                same(receipt["probeVersion"], version) and same(receipt["seconds"], duration) and
                receipt["registryID"] == index["registryIDs"][i], "unexpected stream or launch identity")
        reads = start(vector, card, receipt["registryID"], version, duration, stream=True)
        require(same(timing["arms"][i], receipt["pairedArm"]) and
                same(receipt["pairedArm"], dict(beginUS=vector[12], endUS=vector[13])),
                "wrong host arm interval")
        origin = a[12]
        armed = vector[12] - origin
        waiting = [armed + n for n in reads["waitingUS"]]
        advancing = [armed + n for n in reads["progressUS"]]
        tag, echo = divmod(vector[24] & MASK, 1 << 24)
        before, setup = SETUP[tag]
        require(echo == vector[24] >> 32 and waiting[-1] <= a[15]-origin and
                advancing[0] >= a[16]-origin and advancing[2] <= a[17]-origin,
                "unstable selection or progress outside pulse interval")
        begin, end = transfers[i]
        require(type(begin) is int and type(end) is int and 0 < begin < end and
                a[17] <= vector[12]+begin < vector[12]+end <= vector[31],
                "first transfer outside the released interval")
        rows.append(dict(card=card, registryID=receipt["registryID"], setupCode=hex(tag),
                         before=hex(before), afterSetup=hex(setup), selected=hex(vector[24] >> 32),
                         confirmed=hex(echo), released=hex(vector[25] & MASK), pulseCount=reads["pulseCount"],
                         armStartUS=armed, armedUS=vector[13]-origin, waitingUS=waiting, progressUS=advancing,
                         cursorBytes=reads["progressBytes"], firstDMAUS=[armed+begin, armed+end]))
    verified = order(a, b)
    require(same(timing["start"], dict(route="PXI_Trig0", source="A", pulses=1,
                pulseWritesUS=verified["pulseWritesUS"], waitAfterBArmUS=verified["waitAfterBArmUS"])) and
            rows[0]["firstDMAUS"][1] <= rows[1]["firstDMAUS"][0], "inconsistent joint start or transfer order")
    return dict(probeVersion=version, origin=index["origin"], referenceSource=index["referenceSource"],
                requestedSeconds=duration, hostTimeOrigin="A.arm.begin", cards=rows,
                start=timing["start"], pulseCommandUS=[a[15]-origin, a[16]-origin],
                outputDisabledUS=a[17]-origin, phaseVerified=False, timebaseVerified=False)


def inspect(path, *, fixture=False):
    transfers = [None, None]

    def observe(card, frame):
        if transfers[card] is None:
            n, offset, begin, end = FIXED.unpack_from(frame)[:4]
            require((n, offset) == (0, 0), "not the first frame")
            transfers[card] = (begin, end)

    result, reports = verify_with_reports(path, fixture=fixture, observe_frame=observe)
    view = timeline(result["index"], reports, transfers)
    return dict(view, manifestSHA256=result["manifestSHA256"], frameSHA256=result["index"]["frameSHA256"])


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path)
    parser.add_argument("--fixture", action="store_true")
    args = parser.parse_args()
    print(json.dumps(inspect(args.file, fixture=args.fixture), indent=2))
