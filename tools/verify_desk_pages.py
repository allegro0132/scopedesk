"""Independently verify the v276 mid-page rejection. No driver calls.

Only the preceding group has waveform data. Work out the precise failed
request from the event words and the number of attempts, without inferring
the unreported register value or a complete second recording.
"""
import argparse
from hashlib import sha256
import json
from pathlib import Path

if __package__:
    from .verify_desk_setup import DeskEvidence, identical, verify
    from .verify_session import require
    from .verify_paired import receipt_path, listener_front
    from .verify_joint_burst import validate_header
    from .verify_full_analog import geometry, COUNT
else:
    from verify_desk_setup import DeskEvidence, identical, verify
    from verify_session import require
    from verify_paired import receipt_path, listener_front
    from verify_joint_burst import validate_header
    from verify_full_analog import geometry, COUNT


def read_plan(positions):
    span = (1 << 29)//4
    plan = []
    for slot, (start, end) in enumerate(positions):
        for i in range(COUNT+1):
            _, length, _, _, pieces = geometry(start, end, i, span)
            for part, (seek, _, _) in enumerate(pieces):
                plan.append((slot, i, part, slot*span + seek, length))
    return plan


def stopped(first, last, reference, header, positions):
    """Both readers must agree with the event packet, including its previous ticks."""
    require(len(first["cards"]) == len(last["cards"]) == len(reference) == 2, "wrong card count")
    require(identical(dict(first,cards=[]),dict(last,cards=[])), "host fields changed")
    plan = [read_plan(entries) for entries in positions]
    require([len(x) for x in plan] == [2758,2758], "unexpected number of circular reads")
    attempt = [len(plan[0]),2461]
    slot, local, part, address, length = plan[1][attempt[1]-1]
    require((slot,local,part,address,length)==(3,391,0,0x1f45a580,30976), "wrong interrupted seek")
    frames = [4*689, slot*689+local]
    pages = [n//13 for n in frames]
    for i, (old, card, prior) in enumerate(zip(first["cards"], last["cards"], reference)):
        ticks = header["referenceTicks"][i]
        expect = dict(Archived=0, BurstCount=4, Choice=0 if i else 36, Control=0,
                      EventBytes=128 if i else 160, EventFailure=0, Failure=4 if i else 0,
                      First=ticks[0], Frames=frames[i], Last=ticks[-1], Pages=pages[i], Pass=2, Phase=5 if i else 4,
                      Preset=1000, Previous=prior[-1], ReadFailure=2 if i else 0, Ready=1-i, Restored=1-i,
                      Retained=0, Source=1-i, Stage=9 if i else 10, Tags=156 if i else 188, Transfers=attempt[i])
        if i:
            expect.update(ArmedPolls=0, At=0, ControlFlags=0x7fff, EventAt=0, EventFlags=0xeff, EventStage=0,
                          FrontAt=0, FrontChecks=3, FrontFailure=0, FrontPhase=5, IdleIssues=0,
                          IdleStamp=0x40402, IdleStopped=0xffff, IdleWave=0x402, LinkAt=0x21030,
                          LinkFailure=28, LinkFlags=192, LinkStage=13, Observed=0, OldCount=0,
                          OldTimestampBytes=128, OpenRX=0x3c076, Points=4, Records=4, ReturnedPolls=101,
                          RouteRestored=0, State=10, TX=0xffffffff, TXOff=0xffffffff, WaveFlags=0x481, WaveSlot=slot)
        actual = {k[5:]:n for k,n in card["probe"].items() if k.startswith("Joint")}
        require(identical(actual, expect), "unexpected joint status on "+"AB"[i])
        def fixed(c):
            return dict(c,probe={k:v for k,v in c["probe"].items() if not k.startswith("Joint")})
        require(identical(fixed(card),fixed(old)) and card["probe"]["PCICommand"]==0,
                "PCI, service or prior front end changed")
    return dict(version=276, passNumber=2, triggerChoice=36, source="A1", rising=False, levelMV=0,
                stage="pages", card="B", armed=True, accepted=False, lastRead="0x21030", responseRecorded=False,
                linkPhase=13, linkFailure=28, waveFlags=0x481, linkFlags=192,
                transferStartedForFailedRead=False, slot=slot, localIndex=local, address=address, bytes=length,
                completeFrames=frames, deliveredPages=pages, attemptedReads=attempt, plannedReads=list(map(len,plan)),
                firstGroups=header["firstGroups"], referenceTicks=header["referenceTicks"],
                previousTicks=header["previousReferenceTicks"], intervals=header["intervals"],
                timebaseVerified=False, relativeDelayVerified=False,
                restored=[True,False], retained=[False,False], pciCommands=[0,0])


def audit(root):
    log = DeskEvidence(root, 276)
    receipt = log.read("AB-desk-1")
    digests = [log.read(name+"-front")["tableSHA256"] for name in "AB"]
    recording = receipt_path(receipt, 276, digests, local=True)
    result = verify(root, version=276, groups=[recording])
    require(identical(result, log.read("verified-series-1")), "wrong completed group")
    first = result["jointSeries"][0]
    require(first["triggerChoice"]==33 and first["jointPass"]==1, "wrong first group")
    opening = log.read("link-before-joint-2")
    require(identical(log.read("link-after-joint-1"), opening) and
            identical(log.read("host-joint-1"),log.read("before-joint-2")), "stale before second call")
    require(log.path("request-2",".txt").read_bytes()==b"pass=2 choice=36\n" and
            log.path("AB-desk-2",".exit").read_bytes()==b"1\n" and log.path("AB-desk-2",".json").read_bytes()==b"" and
            log.path("AB-desk-2",".stderr").read_text()==
            "PXIeHost: Driver call failed on board B, method 0x3e024 (IOKit 0xE00002BC) (pages, Rejection diagnostics saved to AB-rejected.json)\n",
            "unexpected host result")
    failure = log.read("AB-rejected-2")
    evidence = failure["evidence"]
    require(identical(failure, dict(accepted=False, choice=36, evidence=evidence, format="SD200JointRejection1",
                                    stage="pages", origin=0, holdoff=0, listener=1000)), "wrong failure")
    require(evidence["bindings"]==list(map(hex,opening["services"])), "wrong services")
    for i, name in enumerate("AB"):
        info = evidence[name.lower()]
        require(identical(log.read(name+"-front"),info["front"]) and identical(log.read(name+"-adc-trim"),info["trim"])
                and identical(log.read(name+"-calibration"), info["table"]), "another setup")
    # Reuse only the event decoder. It requires A's completed transfer
    # count for the sender. There is no receiver summary and no file body.
    host = log.read("host-joint-2")
    meta = {"source":evidence, "summaries":[{"physicalReads":host["cards"][0]["probe"]["JointTransfers"]}]}
    header, _, ids, positions = validate_header(meta, False, listener_front)
    require(header["jointPass"] == 2 and header["version"] == 276 and header["triggerChoice"] == 36 and
            [hex(i) for i in ids] == opening["entries"] and header["tableSHA256"]==digests and
            header["previousReferenceTicks"] == [z[-1] for z in first["referenceTicks"]] and header["equalSpacing"],
            "inconsistent timestamps or roles")
    stop = stopped(log.read("host-joint-1"),host,first["referenceTicks"],header,positions)
    require(identical(stop,stopped(log.read("joint-1"),log.read("joint-2"),first["referenceTicks"],header,positions)),
            "inconsistent status")
    stop["rejectionSHA256"]=sha256(log.path("AB-rejected-2",".json").read_bytes()).hexdigest()
    result["pairedInventories"].append("joint-2")
    result["stop"]=stop
    return result


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    print(json.dumps(audit(parser.parse_args().root),indent=2))
