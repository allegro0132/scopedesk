"""Reconcile a ScopeDesk in-process two-card frontend stream without PCI access."""
import argparse
import contextlib
import io
import json
from pathlib import Path

if __package__:
    from .verify_desk_setup import DeskEvidence, identical, verify
    from .verify_duo import inspect_folder, receipt_path
    from .verify_session import require
else:
    from verify_desk_setup import DeskEvidence, identical, verify
    from verify_duo import inspect_folder, receipt_path
    from verify_session import require


class DeskStreams(DeskEvidence):
    def read(self, key):
        # inspect_folder also works with older per-card front-end checks.
        # The combined six-step setup publishes this exact boundary.
        return super().read("host-analog-complete" if key == "host-front-b" else key)


def geometry(receipt, decoded, version, selector, turn=1):
    """Only the two fixed 20 s configurations with both front ends at rest."""
    require(selector in ("20s", "20s-pxi0"), "unsupported selector")
    shared = selector == "20s-pxi0"
    index = receipt["index"]
    require(identical(index, decoded["index"]), "index changed")
    require(type(turn) is int and 1<=turn<=4 and
            (turn==1 or version>=279 and not shared) and ("continuation" in index)==(turn>1),
            "unsupported dual-card pass")
    stops=[0,0]
    if turn>1:
        stops=[decoded["cards"][c]["previousStop"] for c in "AB"]
        require(identical(index["continuation"], dict(round=turn,previousStops=stops)) and
                all(type(x) is int and x%64==0 and x>=1042*30720+256+4096+64 for x in stops),
                "continuation and previous stop disagree")
    def fields(data, **expected):
        require(all(k in data and identical(data[k], v) for k, v in expected.items()),
                "stream geometry or state mismatch")
    fields(receipt, applicationVersion=version, action="duo-front" if turn==1 else "duo-next", card="AB", transport="inProcess",
           sections=["A", "B"], pagesPerSection=33)
    fields(decoded, codeCount=32010240, retainedBytes=64020480, pagesPerCard=33, transport="inProcess")
    fields(index, divisor=6250, requestedSeconds=20, groupsPerCard=4001280, stoppedEarly=False,
           calibrated=False, physicalChannelsVerified=False, timebaseVerified=False, referenceSource="PXI_Clk10",
           format="SD200U02" if shared else "SD200U01", origin="directDMA", probeVersion=version)
    fields(index["timing"], windowsPerCard=1042, triggerShared=shared, phaseVerified=False)
    require(len(index["fronts"]) == 2 and len(decoded["bindings"]) == 2 and
            len(set(decoded["bindings"])) == 2 and
            all(type(x) is int and x > 0 for x in decoded["bindings"]), "bad service pair")
    for i, name in enumerate("AB"):
        card = decoded["cards"][name]
        fields(card, frames=1042, groups=4001280, matches=1041, divisor=6250,
               requestedSeconds=20, retainedBytes=32010240, stoppedEarly=False)
        front = index["fronts"][i]
        fields(front, binding=decoded["bindings"][i])
        fields(front["fields"], RingFrontKey=1000, RingFrontReady=1, RingFrontReturned=1,
               RingFrontPhase=5, RingFrontFailure=0)
        state = card["fields"]
        fields(state, RingDuo=1, RingTickets=1043, RingSource=4, RingLimit=1042, RingHighWater=1,
               RingClosed=turn, RingAck=1041, RingEarly=0, RingRound=turn, RingPrevious=stops[i],
               StreamReady=1, StreamRestored=1, StreamRetained=0, StreamMatches=1041, StreamEntered=1042,
               StreamCompleted=1042, StreamDivisor=6250, StreamIdle=1, StreamFailure=0, StreamStopped=65535)
        fields(state, **front["fields"])
        require(("RingStart" in state) == shared and "RingFrontGate" not in state, "wrong launch route")
        if shared:
            fields(state, RingStartPins=127, RingStartPulse=1-i, RingStartReady=1, RingStartClosed=1)


def audit(root, version, selector, rounds=1):
    require(type(rounds) is int and 1<=rounds<=4 and (rounds==1 or version>=279 and selector=="20s"),
            "unsupported series")
    session = DeskStreams(root, version)
    result = verify(root, version=version)
    require(identical(session.read("verified-setup"), result) and result["armed"] is False,
            "setup differs from the verified pair")
    with contextlib.redirect_stdout(io.StringIO()):
        session.preparation()
        session.analog()
    base={name:dict(session.last[name]) for name in "AB"}
    previous=None
    saved=[]
    seen=set()
    for n in range(1,rounds+1):
        tag="duo" if n==1 else "duo-"+str(n)
        prev="analog-complete" if n==1 else "duo" if n==2 else "duo-"+str(n-1)
        require(identical(session.read("link-before-"+tag), session.read("link-prepared"),
                          session.read("link-after-"+tag)), "service changed")
        require(identical(session.read("before-"+tag), session.read("host-"+prev)), "pre-arm state changed")
        request="duo-front "+selector if n==1 else "duo-next "+str(n)
        require(session.path("request-"+tag, ".txt").read_bytes()==(request+"\n").encode() and
                session.path("AB-"+tag, ".exit").read_bytes()==b"0\n" and
                session.path("AB-"+tag, ".stderr").read_bytes()==b"", "unexpected command or host result")
        receipt = session.read("AB-"+tag)
        require("index" in receipt and "noStart" not in receipt, "not a waveform")
        path = receipt_path(receipt, version, local=True)
        require(path not in seen, "duplicate session directory")
        seen.add(path)
        session.last={name:dict(base[name]) for name in "AB"}
        decoded = inspect_folder(path.parent, session, receipt, previous=previous)
        geometry(receipt, decoded, version, selector, n)
        for name in "AB":
            session.last[name].update(decoded["cards"][name]["fields"])
        session.boundary(tag)
        closed=session.read("host-"+tag)
        require(identical(json.loads((path.parent/"closed.json").read_bytes()), closed) and
                identical(decoded["bindings"], session.read("link-prepared")["services"]), "wrong final driver state")
        if previous is not None:
            prior=previous[0]
            end=max(arm["beginUS"]+prior["cards"][name]["lastEndUS"] for name,arm in
                    zip("AB",prior["index"]["timing"]["arms"]))
            require(min(arm["beginUS"] for arm in decoded["index"]["timing"]["arms"])>end,
                    "overlap between independent recordings")
        previous=decoded,closed
        result["pairedInventories"].append(tag)
        saved.append(decoded)
    result.update(armed=True, duo=decoded, selector=selector, phaseVerified=False, timebaseVerified=False)
    if rounds>1:
        result.update(recordings=saved, codeCount=sum(p["codeCount"] for p in saved))
    return result


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--version", required=True, type=int)
    parser.add_argument("--selector", required=True, choices=("20s", "20s-pxi0"))
    parser.add_argument("--rounds", type=int, choices=range(1,5), default=1)
    args=parser.parse_args()
    print(json.dumps(audit(args.root, args.version, args.selector, args.rounds), indent=2))
