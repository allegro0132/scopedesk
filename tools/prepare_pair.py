"""Run the fixed cold-board diagnostics or replay their saved evidence.

This does not install a driver. An explicit live invocation requires the
two cold registry IDs, disconnected signals, and the matching signed build.
No retries, capture, output signal generation, or entry into waveform DMA.
"""
import argparse
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys

if __package__:
    from .verify_session import (
        check,
        check_dma,
        check_fifo,
        check_stamp,
        check_startup,
        require,
    )
else:
    from verify_session import (
        check,
        check_dma,
        check_fifo,
        check_stamp,
        check_startup,
        require,
    )

ROOT = Path(__file__).resolve().parents[1]
APP = Path("/Applications/ScopeDesk.app")
if not (APP / "Contents/MacOS/PXIeHost").is_file():
    APP = Path("/Applications/PXIeHost.app")
HOST = APP / "Contents/MacOS/PXIeHost"
PROBE = APP / "Contents/Library/SystemExtensions/com.allegro.pxiehost.probe.dext"


class Pair:
    def __init__(self, version, root, live_ids=None):
        self.root = root
        self.version = version
        self.live = live_ids is not None
        self.ids = live_ids or []
        self.last = {}
        self.prefix = f"v{version}-"

    def path(self, key, suffix=".json"):
        return self.root / (self.prefix + key + suffix)

    def read(self, key):
        return json.loads(self.path(key).read_bytes())

    def command(self, key, args):
        # Reserve the output atomically before entering the driver.
        if self.live:
            with self.path(key).open("xb") as out:
                result = subprocess.run(args, cwd=ROOT, stdout=out, check=False)
            if result.returncode:
                raise RuntimeError(f"{key} stopped with status {result.returncode}")
        return self.read(key)

    def host(self, name, label, *args):
        key = f"{name}-{label}"
        report = self.command(key, [HOST, *args])
        check(
            report, key, card=name, registryID=self.ids["AB".index(name)], verified=True
        )
        return report

    def snapshot(self, phase, changed=None, aligned=False):
        arg = "--require-alignment" if aligned else "--require-capabilities"
        if phase == "before":
            a, b = self.read("before"), self.read("host-before")
            if self.live:

                def query(args):
                    return json.loads(subprocess.check_output(args, cwd=ROOT))

                require(
                    query([sys.executable, "pxie.py", arg])["cards"] == a["cards"]
                    and query([HOST, "status", arg])["cards"] == b["cards"],
                    "cold snapshot changed",
                )
        else:
            a = self.command(phase, [sys.executable, "pxie.py", arg])
            b = self.command("host-" + phase, [HOST, "status", arg])
        check(
            a,
            phase,
            enumeration_ok=True,
            identity_ok=True,
            capabilities_ok=True,
            routing_ok=True,
            errors=[],
        )
        check(b, phase, identityOK=True, capabilitiesOK=True, errors=[])
        require(len(a["cards"]) == len(b["cards"]) == 2, phase + " card count")
        if aligned:
            check(a, phase, adc_alignment_ok=True)
            check(b, phase, adcAlignmentOK=True)
        for i, name in enumerate("AB"):
            card, other = a["cards"][i], b["cards"][i]
            p = card["probe"]
            check(
                card,
                phase,
                port=2 + i,
                registry_id=self.ids[i],
                via_8379=True,
                subsystem="1093:76d0",
                pci="1093:c4c4",
                link_gen=1,
                link_width=4,
                resourced=True,
            )
            check(other, phase, port=2 + i, registryID=int(self.ids[i], 16), probe=p)
            check(
                p,
                phase,
                ProbeVersion=self.version,
                PCICommand=0,
                ChipSignature=0xC0107AD0,
            )
            if phase == "before":
                check(p, phase, ConfigStatus=1, FPGAProbe=1)
                require(
                    not any(
                        k.startswith(
                            (
                                "TopazStage",
                                "Record",
                                "Wave",
                                "SecondWave",
                                "Events",
                                "Stamp",
                                "Map",
                                "Pattern",
                                "Recheck",
                            )
                        )
                        for k in p
                    ),
                    f"{name} already used",
                )
            elif name != changed:
                require(p == self.last[name], phase + " peer changed")
            else:
                check(
                    p,
                    phase,
                    ConfigStatus=32,
                    FPGAProbe=2,
                    TopazRestored=1,
                    RecheckRestored=1,
                )
            self.last[name] = p
        if changed:
            return self.last[changed]

    def check_signature(self):
        for path, bundle in [
            (APP, "com.allegro.pxiehost"),
            (PROBE, "com.allegro.pxiehost.probe"),
        ]:
            info = plistlib.loads((path / "Contents/Info.plist").read_bytes())
            check(
                info,
                "signature",
                CFBundleVersion=str(self.version),
                CFBundleIdentifier=bundle,
            )
            subprocess.run(
                [
                    "/usr/bin/codesign",
                    "--verify",
                    "--strict",
                    "-R",
                    f'=anchor apple generic and identifier "{bundle}" and certificate leaf[subject.OU] = "XMK4M33WP7"',
                    path,
                ],
                check=True,
            )

    def admit(self):
        if self.live:
            require(
                self.root == ROOT / "build" and self.version >= 27, "unexpected build"
            )
            self.check_signature()
        else:
            self.ids = [c["registry_id"] for c in self.read("before")["cards"]]
        require(
            len(set(self.ids)) == 2
            and all(re.fullmatch(r"0x[0-9a-f]{8,16}", s) for s in self.ids),
            "registry pair",
        )
        auth = self.path("authorization", ".log").read_text()
        require(
            auth.count('"authorized" : true') == auth.count('"consumed" : false') == 2
            and all(f'"registryID" : "{s}"' in auth for s in self.ids)
            and len(
                re.findall(r"^Unprivileged (?:open|query) 0xe00002e[12]$", auth, re.M)
            )
            == 2,
            "missing access tests",
        )
        self.snapshot("before")
        if self.live:
            for name, rid in zip("AB", self.ids):
                reply = json.loads(subprocess.check_output([HOST, "fpga-query", name]))
                check(reply, name, registryID=rid, authorized=True, consumed=False)
                denial = subprocess.check_output(
                    [ROOT / "build/tests/deny", rid], text=True
                )
                require(
                    re.fullmatch(
                        r"Unprivileged (?:open|query) 0xe00002e[12]", denial.strip()
                    ),
                    name + " reject foreign",
                )
            # One pass even if the process is interrupted or another starts.
            with self.path("preparation", ".started").open("x") as marker:
                marker.write(" ".join(self.ids) + "\n")

    def setup_steps(self, name, rid):
        lc = name.lower()
        event = self.host(name, "attempt", "configure-" + lc + "-once", rid)
        check(
            event,
            name,
            configStatus="0x00000020",
            signature="0x4F68696F",
            pciRestored=True,
            words=1481666,
            drains=185209,
            doneBeforeRestore=True,
        )
        check(
            self.host(name, "recheck-first", "fpga-recheck", name),
            name,
            pciRestored=True,
            sequence=1,
            done=True,
        )
        check(self.snapshot("checked-" + lc, name), name, Recheck=1)
        item = self.host(name, "inventory", "inventory-" + lc + "-once", rid)
        check(
            item,
            name,
            spiRestored=True,
            bytesRead=148,
            bank0MiB=1024,
            bank1MiB=1024,
            checksum="0x625F",
            pciRestored=True,
        )
        check(self.snapshot("inventory-" + lc, name), name, TableReads=148)
        item = self.host(name, "startup", "startup-" + lc + "-once", rid)
        check(item, name, frames=27, writes=76 if self.version>=68 else 75, pciRestored=True)
        p = self.snapshot("startup-" + lc, name)
        check_startup(self.read, name, p, rid, False)
        item = self.host(name, "align", "align-pattern-" + lc + "-once", rid)
        check(item, name, cycles=100, writes=227 if self.version >= 56 else 223,
              frames=9 if self.version >= 56 else 7, pciRestored=True)
        pat = item["pattern"]
        check(
            pat,
            name,
            verified=True,
            released=True,
            comparatorRestored=True,
            pciRestored=True,
            wordsRead=96,
            patternMatched=True,
        )
        require(
            set(pat["codes"]) == {341, 1023}
            and pat["codes"][44:] == pat["codes"][:-44],
            name + " pattern",
        )
        check(
            self.host(name, "recheck-aligned", "fpga-recheck", name),
            name,
            pciRestored=True,
            sequence=2,
            done=True,
        )
        p = self.snapshot("aligned-" + lc, name, name == "B")
        check_startup(self.read, name, p, rid, True)
        check(
            p,
            name,
            Recheck=2,
            PatternMatched=1,
            PatternFailure=0,
            PatternCount=96,
            PatternRestored=1,
        )
        return pat

    def prepare(self, name, rid):
        pat = self.setup_steps(name, rid)
        stem = name + "-pattern"
        require(
            pat == self.host(name, "pattern", "fifo", name, "pattern"),
            name + " FIFO cache",
        )
        if self.live:
            subprocess.run(
                [HOST, "fifo", name, "pattern", self.path(stem, ".csv")],
                cwd=ROOT,
                check=True,
            )
        check_fifo(self.root, self.prefix + stem, pat, name, rid, True)
        print(name, "loaded, clocked, aligned and verified 96 words", flush=True)

    def dma(self, name, rid, op):
        lc = name.lower()
        event = self.host(name, op, "dma-" + op + "-" + lc + "-once", rid)
        p = self.snapshot(op + "-" + lc, name, True)
        require(
            event == self.host(name, op + "-cached", "dma-" + op, name),
            name + " " + op + " cache",
        )
        self.check_dma_stage(name, rid, op, event, p)
        print(name, op, "verified", flush=True)

    @staticmethod
    def check_dma_stage(name, rid, op, event, p):
        require(op in ("map", "link", "stamp"), "unknown DMA stage")
        if op == "map":
            check(
                event,
                name,
                prepared=4,
                completed=4,
                buffersIntact=True,
                pciRestored=True,
                registerReads=42,
                busMasterRequested=False,
                dmaTransferVerified=False,
                directionFlags=[1, 2, 1, 2],
                segments=[1, 1],
            )
            require(not any(event["requires64Bit"]), name + " DMA address")
            check(
                event["registers"],
                name,
                **{"0xA4": "0x19990010", "0x24800": "0x00040402"},
            )
            require(
                event["registers"]["0x26800"] in ("0x00000402", "0x00040402"),
                name + " timestamp standby",
            )
            check(
                p,
                name,
                MapFailure=0,
                MapReady=1,
                MapRestored=1,
                MapReads=42,
                MapPrepared=4,
                MapCompleted=4,
            )
        elif op == "link":
            check_dma(event, name, name, rid)
            check(
                p,
                name,
                LinkFailure=0,
                LinkReady=1,
                LinkRestored=1,
                LinkFlags=0xEFF,
                LinkPrepared=3,
                LinkCompleted=3,
                LinkStopped=65535,
                LinkWrites=57,
                LinkEvidence=event["evidence"],
            )
        else:
            check_stamp(event, name, name, rid)
            check(
                p,
                name,
                StampFailure=0,
                StampReady=1,
                StampDMA=0xEFF,
                StampRestored=1,
                StampStopped=65535,
                StampBytes=event["observedBytes"],
                StampCompleted=3,
                StampPrepared=3,
                StampRoute=1,
            )

    def run(self):
        self.admit()
        for name, rid in zip("AB", self.ids):
            self.prepare(name, rid)
        for stage in ("map", "link", "stamp"):
            for name, rid in zip("AB", self.ids):
                self.dma(name, rid, stage)
        print(
            "Evidence OK through timestamps"
            if self.live
            else "Offline replay OK through timestamps"
        )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", type=int, required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--replay", type=Path)
    mode.add_argument("--prepare-disconnected", nargs=2, metavar=("A_ID", "B_ID"))
    options = parser.parse_args()
    try:
        Pair(
            options.version,
            options.replay or ROOT / "build",
            options.prepare_disconnected,
        ).run()
    except (
        RuntimeError,
        ValueError,
        OSError,
        KeyError,
        IndexError,
        TypeError,
        subprocess.CalledProcessError,
    ) as e:
        sys.exit("Stopped: " + str(e))
