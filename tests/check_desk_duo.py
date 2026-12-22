"""Offline checks for independent starts and ScopeDesk stream receipts."""
from copy import deepcopy
import json
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_desk_duo import geometry
from tools.verify_duo import verify_binding, receipt_path
from tools.verify_desk_setup import identical


def check(root, reference):
    receipt=json.loads((root/"v179-AB-duo.json").read_bytes())
    base=verify_binding(root, 179)
    assert identical(base, json.loads(reference.read_bytes()))
    data=base["duo"]
    receipt_path(receipt, 179, False)
    geometry(receipt, data, 179, "20s")
    rejected=0
    def reject(doc, decoded, selector="20s"):
        nonlocal rejected
        try:
            receipt_path(doc,179,False)
            geometry(doc,decoded,179,selector)
        except ValueError:
            rejected+=1
        else:
            raise AssertionError("corrupt pair accepted")

    for name, bad in (("applicationVersion",180),("action","duo"),("transport","external"),
                      ("card","B"),("sections",["B","A"]),("pagesPerSection",34)):
        reject(dict(receipt,**{name:bad}),data)
    reject(receipt,data,"20s-pxi0")
    reject(receipt,data,"20s-pxi0-step")
    reject(receipt,dict(data,bindings=data["bindings"][::-1]))
    reject(receipt,dict(data,bindings=data["bindings"][:1]*2))
    for k in ("retainedBytes","codeCount","pagesPerCard"):
        reject(receipt,dict(data,**{k:data[k]+1}))
    # Mutate both copies together to reach the geometry checks.
    for key,bad in (("format","SD200U02"),("referenceSource","CLK_IN"),("origin","fixture"),("divisor",2500),
                    ("requestedSeconds",8),("probeVersion",180),("groupsPerCard",0),("stoppedEarly",0),
                    ("physicalChannelsVerified",True),("calibrated",True),("timebaseVerified",True)):
        index=dict(data["index"],**{key:bad})
        reject(dict(receipt,index=index),dict(data,index=index))
    for key,bad in (("triggerShared",True),("phaseVerified",1),("windowsPerCard",1043)):
        index=dict(data["index"],timing=dict(data["index"]["timing"],**{key:bad}))
        reject(dict(receipt,index=index),dict(data,index=index))
    for name in "AB":
        for key in ("frames","matches","groups","requestedSeconds","retainedBytes","divisor","stoppedEarly"):
            copy=deepcopy(data)
            copy["cards"][name][key]+=1
            reject(receipt,copy)
        for key in ("RingDuo","RingSource","RingLimit","RingClosed","RingTickets","RingRound","RingAck",
                    "RingHighWater","RingPrevious","RingEarly","StreamReady","StreamMatches","StreamCompleted",
                    "StreamDivisor","StreamIdle","StreamRestored","StreamRetained","StreamFailure","StreamStopped",
                    "StreamEntered","RingFrontKey","RingFrontPhase","RingFrontReturned","RingFrontFailure"):
            copy=deepcopy(data)
            copy["cards"][name]["fields"][key]+=1
            reject(receipt,copy)

    print("Two 20 s streams, 2,084 windows,", data["codeCount"],"codes and",rejected,"refusals")


if __name__=="__main__":
    check(Path(sys.argv[1]),Path(__file__).resolve().parents[1]/"docs/v179-session.json")
