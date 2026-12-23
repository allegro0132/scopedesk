"""Offline check of the v275 second-pass refusal, including both readers.

Revalidate the complete first recording, then require the exact stopped
state on both original services. Never construct an inventory or a receipt
from this report. The interrupted operation must not have a recording.
"""
import argparse
import json
from pathlib import Path

if __package__:
    from .verify_desk_setup import DeskEvidence, identical, verify
    from .verify_session import require
    from .verify_paired import receipt_path
else:
    from verify_desk_setup import DeskEvidence, identical, verify
    from verify_session import require
    from verify_paired import receipt_path


def stopped(first, last, references, *, signed):
    """Allow exactly the failure fields published by the original v275."""
    require(len(first["cards"]) == len(last["cards"]) == len(references) == 2, "wrong card count")
    def without_cards(data):
        return {k: v for k, v in data.items() if k != "cards"}
    require(identical(without_cards(first), without_cards(last)), "inventory changed")
    zeros = ("Archived ArmedPolls At EventBytes First Frames FrontAt FrontChecks FrontFailure FrontPhase "
             "Last LinkAt LinkFailure LinkFlags LinkStage Observed Pages Points ReadFailure Ready Restored "
             "Retained ReturnedPolls RouteRestored Stage Tags Transfers WaveFlags WaveSlot").split()
    for i, (old, card, ticks) in enumerate(zip(first["cards"], last["cards"], references)):
        # Registry UInt64.max reached the v275 Swift reader as signed -1.
        # It is a missing count here only, never a completed record.
        expected = dict.fromkeys(zeros, 0)
        expected.update(TX=0xffffffff, TXOff=0xffffffff, State=0xffffffff,
                        Records=-1 if signed else 0xffffffffffffffff,
                        Previous=ticks[-1], BurstCount=4, Preset=1000, Phase=5, Failure=3, Pass=2,
                        Source=1-i, Choice=0 if i else 36, EventFlags=0 if i else 192,
                        EventStage=0 if i else 2, EventFailure=0 if i else 8, EventAt=0 if i else 0x21070,
                        ControlFlags=0 if i else 0x4000, Control=0 if i else 19)
        if i:
            expected.update(FrontPhase=5, FrontChecks=3)

        def fixed(row):
            return dict(row, probe={k: v for k, v in row["probe"].items() if not k.startswith("Joint")})
        observed = {k[5:]: v for k, v in card["probe"].items() if k.startswith("Joint")}
        require(identical(expected, observed), "unexpected stopped state on "+"AB"[i])
        require(identical(fixed(old), fixed(card)) and card["probe"]["PCICommand"] == 0,
                "PCI, service or other acquisition fields changed")


def audit(root):
    log = DeskEvidence(root, 275)
    receipt = log.read("AB-desk-1")
    digests = [log.read(name+"-front")["tableSHA256"] for name in "AB"]
    recording = receipt_path(receipt, 275, digests, local=True)
    result = verify(root, version=275, groups=[recording])
    require(identical(result, log.read("verified-series-1")), "group one report mismatch")
    first = result["jointSeries"][0]
    require(first["triggerChoice"] == 33 and first["jointPass"] == 1, "wrong first group")
    require(identical(log.read("link-after-joint-1"), log.read("link-before-joint-2")) and
            identical(log.read("host-joint-1"), log.read("before-joint-2")), "changed before second call")
    require(log.path("request-2", ".txt").read_bytes() == b"pass=2 choice=36\n" and
            log.path("AB-desk-2", ".exit").read_bytes() == b"1\n" and
            log.path("AB-desk-2", ".json").read_bytes() == b"" and
            log.path("AB-desk-2", ".stderr").read_text() ==
            "PXIeHost: Driver call failed on board A, method 0x3e023 (IOKit 0xE00002BC)\n", "unexpected host result")
    for prefix in ("host-", ""):
        stopped(log.read(prefix+"joint-1"), log.read(prefix+"joint-2"),
                first["referenceTicks"], signed=bool(prefix))
    result["pairedInventories"].append("joint-2")
    result["stop"] = dict(passNumber=2, triggerChoice=36, source="A", stage="DMA snapshot",
                          lastRead="0x21070", exactPredicateKnown=False, masterEnabled=False,
                          receiverFrontChecks=3, armed=False, frames=0, pages=0, retained=False,
                          priorReferences=[v[-1] for v in first["referenceTicks"]])
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    print(json.dumps(audit(args.root), indent=2))
