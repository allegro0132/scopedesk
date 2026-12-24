"""Reconcile the v274 through v282 ScopeDesk in-process setup, without PCI access.

The in-process six-step analog command does not perform a second PCI scan
between its steps. Check its six individual receipts, fresh cache reads and
the two independent enumerations at the phase boundaries. Do not reconstruct
missing snapshots or use this audit for admission to a live operation.
"""

import argparse
import contextlib
import io
from hashlib import sha256
import json
from pathlib import Path
from uuid import UUID

if __package__:
    from .verify_analog import validate_report, verify_desk_front
    from .verify_calibration import LOGICAL_BYTES, validate
    from .verify_native import LINK, NativePair
    from .verify_session import check, check_fifo_packet, require
    from .verify_trim import verify as verify_trim
else:
    from verify_analog import validate_report, verify_desk_front
    from verify_calibration import LOGICAL_BYTES, validate
    from verify_native import LINK, NativePair
    from verify_session import check, check_fifo_packet, require
    from verify_trim import verify as verify_trim


def identical(first, *others):
    """JSON comparisons must distinguish booleans, integers and floats at any depth."""
    def encode(data):
        return json.dumps(data, sort_keys=True, separators=(",", ":"), allow_nan=False)
    expected = encode(first)
    return all(encode(value) == expected for value in others)


class DeskInventory(NativePair):
    """Read the cold, signed host and independent inventories before setup."""

    def __init__(self, root, version=274):
        require(type(version) is int and version in (274, 275, 276, 277, 278, 279, 280, 281, 282, 283, 284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309), "unrecognized setup version")
        super().__init__(version, Path(root))
        self.prefix = ""

    def read(self, key):
        return super().read("preflight" if key == "host-before" else key)

    def inventory(self):
        before = self.read("host-before")
        check(before, "cold", identityOK=True, capabilitiesOK=True, errors=[], adcAlignmentOK=False)
        require(identical(before, self.read("initial"), self.read("checked")), "cold snapshots changed")
        require(len(before["cards"]) == 2 and len(before["controllers"]) == 1, "expected one pair")
        bridge, = before["controllers"]
        check(bridge, "controller", port=4, resourced=True)
        require(all(type(c["registryID"]) is int for c in before["cards"]), "invalid entry type")
        self.ids = [hex(c["registryID"]) for c in before["cards"]]
        if self.version >= 275:
            self.snapshot("before")
            scanned = self.read("before")
            require(identical(before, self.read("host-before-capabilities")), "cold host disagreement")
            require(identical([c["probe"] for c in scanned["cards"]], [c["probe"] for c in before["cards"]]),
                    "independent cold reader disagreement")
        services = [c["serviceID"] for c in before["cards"]]
        ids = [int(s, 16) for s in self.ids] + services + [bridge["registryID"], bridge["switchID"]]
        require(len(set(ids)) == 6 and all(type(v) is int and 0 < v < 2**64 for v in ids),
                "invalid registry or service identity")
        for port, (role, rid, c) in enumerate(zip("AB", self.ids, before["cards"]), 2):
            check(c, role, generation=1, lanes=4, channels=2, port=port, revision=0, resourced=True,
                  barBytes=262144, switchID=bridge["switchID"])
            p = self.last[role] = c["probe"]
            check(p, role, ProbeVersion=self.version, ChassisPort=port, PCICommand=0, ConfigStatus=1,
                  FPGAProbe=1, IDStatus=1, ChipSignature=0xC0107AD0, Channels=2, Subsystem=0x76D01093,
                  BAR0Bytes=262144, CoreDescriptor=0x50489030, IOPortDescriptor=0x02090004, DMABase=0x2000)
            require(not any(k.startswith(("Topaz", "Cal", "Map", "LinkReady", "Stamp", "Trim", "Analog",
                                          "Recheck", "Pattern", "Record", "Wave", "Joint")) for k in p),
                    "not a fresh interface")
            check(self.read(role+"-signed-query"), role, registryID=rid, authorized=True, consumed=False)
            denial = self.path(role+"-denied", ".log").read_text().splitlines()
            require(denial in (["Unprivileged open 0xe00002e1"], ["Unprivileged open 0xe00002e2"]),
                    role+" unentitled client opened")
        self.initial = before
        return services


class DeskEvidence(DeskInventory):
    """Also check preparation against the resulting two driver services."""

    def __init__(self, root, version=274):
        super().__init__(root, version)
        self.logs = self.root / "prepare"
        require(self.logs.is_dir() and not self.logs.is_symlink(), "invalid preparation folder")

    def read(self, key):
        # Only acquisition-stage checks redirect the two independent receipts.
        # The original in-process prepared.json is checked separately below.
        alias = {"prepared": "independently-prepared", "host-prepared": "host-independently-prepared"}
        return super().read(alias.get(key, key))

    def cold(self):
        services = self.inventory()
        manifest = self.log("prepared")
        require(identical(manifest["bindings"], dict(zip("AB", services))), "wrong setup service pair")
        for key in ("link-prepared", "link-before-analog"):
            expected = dict(version=self.version, services=services, entries=self.ids, consumed=[True, True])
            require(identical(self.read(key), expected), key + " invalid link receipt")

    def boundary(self, key):
        self.snapshot(key, aligned=True)
        snapshot = self.read("host-"+key)
        require(identical(snapshot["controllers"], self.initial["controllers"]), key+" controller changed")
        for c, first in zip(snapshot["cards"], self.initial["cards"]):
            require(identical(c, dict(first, probe=c["probe"])), key+" service changed")
            require(all(type(value) is int for value in c["probe"].values()), key+" invalid register type")
            require(not any(v for k, v in c["probe"].items() if k.endswith(("Failure", "Retained"))),
                    key+" fault or retained pages")

    def preparation(self):
        self.cold()
        self.verify_log()
        stages = {}
        for name, rid in zip("AB", self.ids):
            packet = self.setup_steps(name, rid)
            stages[name] = check_fifo_packet(name, packet, name, rid, True)
        for op in LINK:
            for name, rid in zip("AB", self.ids):
                key = op+"-"+name.lower()
                event = self.read(name+"-"+op)
                p = self.snapshot(key, name, aligned=True)
                self.check_dma_stage(name, rid, op, event, p)
        self.boundary("prepared")
        require(identical(super().read("prepared"), self.read("host-prepared"), self.read("preanalog")),
                "preparation boundary changed")
        return stages

    def analog(self, *, full_bandwidth=False, probe_loopback=False):
        require(not probe_loopback or self.version >= 291 and not full_bandwidth, 'unsupported PFI 1 setup')
        span = 10000 if probe_loopback else 1000
        require(not full_bandwidth or self.version >= 281, 'unsupported full bandwidth test')
        band = 300 if full_bandwidth else 20
        for key in ("link-after-analog", "link-before-cache"):
            require(identical(self.read("link-prepared"), self.read(key)), key + " invalid link receipt")
        raw = self.read("analog")
        check(raw, "analog setup", armed=False, version=self.version, registryIDs=self.ids,
              rangesMV=[span]*4, bandsMHz=[band]*4)
        folders = raw["folders"]
        require(len(folders) == len(set(folders)) == 6 and
                all(str(UUID(Path(f).name)).upper() == Path(f).name for f in folders),
                "incomplete six-step receipt")
        result = dict(analog={})
        digests, trims, readbacks = [], [], []
        for name, rid in zip("AB", self.ids):
            table, trim, front = [self.read(name+"-"+k) for k in ("calibration", "adc-trim", "front")]
            for kind, event in (("calibration", table), ("adc-trim", trim), ("front", front)):
                require(identical(event, self.read(name+"-"+kind+"-cache")), name+" "+kind+" cache differs")
            data = validate(table, name, rid, self.version)
            digests.append(table["sha256"])
            cal = dict(CalBase=table["offset"], CalChanges=table["changes"], CalCount=LOGICAL_BYTES,
                       CalReady=1, CalFailure=0, CalMatched=63, CalUniform=table["uniform"], CalRestored=1)
            summary, fields = verify_trim(trim, data, name, rid, self.version)
            trims.append(len(summary["cores"]))
            readbacks.append(trim)
            key = "front-"+name.lower()
            result["analog"][key], analog = validate_report(front, key, data, rid, self.version)
            check(analog, key, AnalogRangeMV=span, AnalogBandwidthMHz=band, AnalogFrames=7)
            for changes in (cal, fields, analog):
                require(not self.last[name].keys() & changes.keys(), "settings applied twice")
                self.last[name].update(changes)
        check(raw, "setup tables and readbacks", tableSHA256=digests, readbacks=readbacks)
        self.boundary("analog-complete")
        require(identical(self.read("host-analog-complete"), self.read("pre-cache"), self.read("after-cache")),
                "cache reads changed the device")
        measured = verify_desk_front(self, result)
        require(identical(raw["response"], measured), "inconsistent ScopeDesk front-end results")
        screening = self.read("desk-front")["screening"]
        require([item["card"] for item in screening] == ["A", "B"], "wrong screening order")
        for card in screening:
            rows = card["directions"]
            require(len(rows) == 4 and all(type(d.get("input")) is int and type(d.get("rising")) is bool
                                           for d in rows) and {(d["input"], d["rising"]) for d in rows} ==
                    {(i, r) for i in (0, 1) for r in (True, False)}, "missing screening direction")
            for row in rows:
                check(row, "table screening", checked=102, usable=102, flagged=0, unresolved=0, issueMask=0)
        return dict(tableBytes=[LOGICAL_BYTES]*2, tableSHA256=digests, adcCores=trims,
                    screeningPerCard=408, responses=measured)


    def joint(self, recording, group=None):
        if __package__:
            from .collect_desk import read_record
            from .verify_paired import check_record
        else:
            from collect_desk import read_record
            from verify_paired import check_record
        suffix = "" if group is None else "-"+str(group)
        stage = "joint"+suffix
        previous = "analog-complete" if group in (None, 1) else "joint-"+str(group-1)
        require(identical(self.read("link-before-"+stage), self.read("link-prepared"), self.read("link-after-"+stage)),
                "driver instances changed")
        require(identical(self.read("before-"+stage), self.read("host-"+previous)), "pre-arm state changed")
        key = "AB-desk"+suffix
        require(self.path(key, ".exit").read_bytes() == b"0\n" and
                self.path(key, ".stderr").read_bytes() == b"", "joint operation failed")
        receipt = self.read(key)
        if group is None:
            check(receipt, "ScopeDesk acquisition", action="joint-burst", triggerChoice=33)
        else:
            check(receipt, "ScopeDesk acquisition", action="joint-series", jointPass=group)
        check(receipt, "joint sections", sections=["AB1", "AB2", "AB3", "AB4"])
        raw = read_record(recording, True, paired=True, burst=True, steps=4)
        result = check_record(self, receipt, raw)
        self.boundary(stage)
        require(identical(result, self.read("checked-record"+suffix)), "standalone decoder mismatch")
        result.update(fileSHA256=sha256(raw).hexdigest(), fileBytes=len(raw))
        return result


def verify(root, paired=None, *, groups=None, version=274, full_bandwidth=False, probe_loopback=False):
    require(not probe_loopback or paired is None and groups is None, 'unexpected PFI 1 setup capture')
    require(not full_bandwidth or paired is None and groups is None, 'unexpected full bandwidth capture')
    require(groups is None or (version >= 275 and paired is None and 1 <= len(groups) <= 4),
            "expected a single recording or a v275 or newer series")
    evidence = DeskEvidence(root, version)
    with contextlib.redirect_stdout(io.StringIO()):
        patterns = evidence.preparation()
        verified = evidence.analog(full_bandwidth=full_bandwidth, probe_loopback=probe_loopback)
        if probe_loopback:
            verified.update(rangesMV=[10000]*4, bandsMHz=[20]*4, preparationOhms=[1_000_000]*4)
        if full_bandwidth:
            verified.update(bandsMHz=[300]*4, preparationOhms=[1_000_000]*4, bandwidthMeasured=False)
    result = dict(probeVersion=evidence.version, transport="inProcess", ports=[2, 3], coldReader="PXIeHost",
                  negativeClientTests=2, preparationActions=20, analogActions=6, patternPackets=patterns,
                  pairedInventories=["prepared", "analog-complete"], analog=verified,
                  externalChannelMappingVerified=False, voltageScaleVerified=False, armed=False)
    if version >= 275:
        result.update(coldReader="pxie.py + PXIeHost", pairedInventories=["before", "prepared", "analog-complete"])
    if paired is not None:
        result["pairedAnalog"] = evidence.joint(paired)
        result["pairedInventories"].append("joint")
        result["armed"] = True
    if groups is not None:
        reports = []
        ids = set()
        for n, path in enumerate(groups, 1):
            token = evidence.read("AB-desk-"+str(n))["sessionID"]
            require(token not in ids, "session folder reused")
            ids.add(token)
            record = evidence.joint(path, n)
            require(record["previousReferenceTicks"] ==
                    ([r[-1] for r in reports[-1]["referenceTicks"]] if reports else [0, 0]),
                    "broken reference chain")
            require(record["fileSHA256"] not in {r["fileSHA256"] for r in reports}, "recording reused")
            reports.append(record)
            result["pairedInventories"].append("joint-"+str(n))
        result.update(armed=True, jointSeries=reports)
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    parser.add_argument("--version", type=int, choices=(274, 275, 276, 277, 278, 279, 280, 281, 282, 283, 284, 285, 286, 287, 288, 289, 290, 291, 292, 293, 294, 295, 296, 297, 298, 299, 300, 301, 302, 303, 304, 305, 306, 307, 308, 309), default=274)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--full-bandwidth", action="store_true",
                      help="require the full-bandwidth 1 MΩ setup for subsequent Buffer captures")
    mode.add_argument("--probe-loopback", action="store_true",
                      help="require the 10 Vpp, 1 MΩ, 20 MHz setup used with PFI 1")
    mode.add_argument("--paired", type=Path, help="verify the subsequent real four-step AB.pxjoint")
    mode.add_argument("--groups", nargs="+", type=Path, help="verify consecutive four-record groups starting at 1")
    args = parser.parse_args()
    print(json.dumps(verify(args.root, args.paired, groups=args.groups, version=args.version,
                            full_bandwidth=args.full_bandwidth, probe_loopback=args.probe_loopback), indent=2))
