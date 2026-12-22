"""Local regression for the P6139B measurement and its open control, without accessing a card."""
from copy import deepcopy
import json
import os
from pathlib import Path
import sys
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools import prepare_topaz, verify_pfi_session


def main(root):
    root = root.resolve(strict=True)

    def read(label):
        return json.loads((root / (label+".json")).read_bytes())

    snapshot = read("2-end")
    cards = snapshot["cards"]
    changes = 0

    def reject(value):
        nonlocal changes
        try:
            prepare_topaz.completed_desk(value, 292)
        except ValueError:
            changes += 1
            return
        raise AssertionError("accepted altered PFI 1 control")

    with patch.dict(os.environ, TOPAZ_DESK_ARCHIVE=str(root)):
        prepare_topaz.validate_target(snapshot, "AB", survey=True, tomic=True)
        reject(cards[::-1])
        reject(read("analog-complete")["cards"])
        reject(read("1-end")["cards"])
        for i in (0,1):
            for key in ("RingClosed","RingFrontKey","PFI1ProbeX","PFI1Released","PFI1Stopped",
                        "PFI1Restored","PFI1Echo","PFI1StartUS","PFI1StopUS","PFI1Writes",
                        "PFI1Reads","PCICommand","StreamIdle","StreamRestored","StreamStopped"):
                bad = deepcopy(cards)
                bad[i]["probe"][key] ^= 1
                reject(bad)
        library = Path(os.environ.get("TOPAZ_PFI_LIBRARY") or
                       Path.home() / "Library/Application Support/ScopeDesk/SD200")
        report = verify_pfi_session.audit(root, library, version=292, p6139b=True)
        quiet = verify_pfi_session.audit(root, None, version=292, p6139b=True, open_control=True)
        assert report["rounds"][:1] == quiet["rounds"]
        assert quiet["input"] is None and not quiet["probeConnected"]
        assert report["rounds"][1]["cards"][0]["matchedLanes"] == [0,2]
        assert report["rounds"][1]["cards"][1]["matchedLanes"] == []
        for key,value in (("input","CH1"),("autoDetected",True),("attenuation",1),
                          ("rangeMV",10000),("output","PFI0"),("externalVoltageVerified",True)):
            with patch.object(verify_pfi_session,"audit",return_value=report | {key:value}):
                reject(cards)
        for i in (0,1):
            for key,value in (("retainedBytes",0),("matchedLanes",[0,2]),("restored",False)):
                bad = deepcopy(report)
                bad["rounds"][0]["cards"][i][key] = value
                with patch.object(verify_pfi_session,"audit",return_value=bad):
                    reject(cards)
        for key,value in (("estimatedTipVpp",0),("attenuation",1),("lateUS",[100,400])):
            bad = deepcopy(report)
            bad["rounds"][1]["cards"][0]["probe"][key] = value
            with patch.object(verify_pfi_session,"audit",return_value=bad):
                reject(cards)
    print("Verified v292 open and P6139B rounds and rejected", changes, "altered cards or measurements")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
