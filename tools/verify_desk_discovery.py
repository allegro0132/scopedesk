"""Compare saved SD200 cold inventories, client checks and the native ScopeDesk window.

All inputs are observations. This verifier does not contact IOKit and its
output must not be used to authorize a client or a hardware operation.
"""

import argparse
import json
from pathlib import Path
import stat

if __package__:
    from .verify_desk_setup import DeskInventory, identical
    from .verify_session import check, require
else:
    from verify_desk_setup import DeskInventory, identical
    from verify_session import check, require


HOST_RECEIPTS = ("preflight", "host-before-capabilities", "initial", "checked", "after-link", "after-window")
PCI_RECEIPTS = ("before", "pci-after-window")
RECEIPTS = HOST_RECEIPTS + PCI_RECEIPTS + ("A-signed-query", "B-signed-query", "link-cold", "window",
                                           "link-window", "desk-check")
FILES = tuple(key + ".json" for key in RECEIPTS) + ("A-denied.log", "B-denied.log")


def check_channels(host, pci):
    ports, routes, transport = {}, {}, {}
    for name, card, bus in zip("AB", host["cards"], pci["cards"]):
        for ch in range(2):
            ports[name + str(ch)] = card["port"]
            routes[name + str(ch)] = dict(channel=ch, bdf=card["bdf"], port=card["port"])
        check(bus, name, ni=True, fpga_signature_ok=False, verified_at_load=False)
        rows = bus["transport"]
        require(len(rows) == 9 and all(type(v) is int and v > 0 for v in rows.values()),
                "invalid transport fields")
        check(rows, name, dma_channels=16, channel_stride=256, register_offset=0x2000, address_bits=64)
        transport[name] = {}
        for key, value in rows.items():
            first, *tail = key.split("_")
            transport[name][first + "".join(k.capitalize() for k in tail)] = value
    require(identical(host["channelPorts"], ports) and identical(pci["channel_map"], routes),
            "incorrect channel routing")
    require(identical(host["transportByCard"], transport), "transport inventory mismatch")


def snapshot(root, version=280):
    require(version == 280 and type(version) is int, "unsupported discovery schema")
    root = Path(root).absolute()
    require(root.is_dir() and root.resolve(strict=True) == root, "invalid receipt folder")
    for key in FILES:
        info = (root / key).lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and 0 < info.st_size <= 524288,
                "invalid observation file " + key)
    pair = DeskInventory(root, version)
    services = pair.inventory()
    host, pci = pair.initial, pair.read("before")
    require(identical(host, pair.read("after-link"), pair.read("after-window")) and
            identical(pci, pair.read("pci-after-window")), "changed while opening ScopeDesk")
    require("otherTunnelFunctions" not in host or identical(host["otherTunnelFunctions"], 0),
            "unexpected tunnel member")
    check(host, "cold state", probeOK=True, fpgaSignaturesOK=False, acquisitionSupported=False,
          inventoryOK=False, inventoryByCard={}, startupByCard={})
    check(pci, "cold inventory", probe_ok=True, adc_alignment_ok=False, acquisition_supported=False,
          fpga_signatures_ok=False, channels=4, inventory_ok=False, inventory_by_card={}, startup_by_card={})
    check_channels(host, pci)
    at_bind = dict(lastSignatureOK=False, observation="bind", rechecks=0, verifiedAtLoad=False)
    require(identical(host["fpgaByCard"], dict(A=at_bind, B=at_bind)), "unexpected FPGA activity")
    link = dict(entries=pair.ids, services=services, version=version, consumed=[False, False])
    require(identical(link, pair.read("link-cold"), pair.read("link-window")), "driver link changed")
    native = pair.read("desk-check")
    endpoints = [dict(port=port, registryID=rid, version=version)
                 for port, rid in enumerate(pair.ids, 2)]
    require(identical(native, dict(transport="inProcess", applicationVersion=version, installedHost=True,
                                   ready=True, endpoints=endpoints, adjusted=0, edgeWindows=0, reports=0,
                                   tables=0, screening=[], frontResponses=[])), "native host or endpoint changed")
    controller, = host["controllers"]
    check(controller, "controller", channels=0, lanes=1, generation=1, probe={}, barBytes=524288)
    ui = pair.read("window")
    check(ui, "native window", bundle="com.allegro.pxiehost", view="ScopeDesk", build=version)
    controls = ui["controls"]
    require(all(type(count) is int and 0 < count <= 5000 for count in controls.values()), "invalid label count")
    for key in ("auto", "scan", "panel", "front", "library", "bridge", "direct", "module",
                "cold", "mode", "clock", "smb", "scope", "trigger"):
        require(key in controls, "missing control " + key)
    require("offline" not in controls and controls["scope"] >= 2, "incomplete automatic connection")
    check(controls, "device controls", bridge=1, direct=1, auto=1, panel=1, scan=1, library=1,
          front=1, module=1, mode=1, clock=2, smb=2, trigger=2, cold=3)
    inputs = {f"desk.jack.{port}.{jack}": 1 for port in (2, 3) for jack in ("CH0", "CH1", "TRIG")}
    require(identical({k: n for k, n in controls.items() if k.startswith("desk.jack.")}, inputs),
            "invalid digitizer panel")
    observed = []
    cold_keys = {"BAR0Bytes", "BAR0Type", "BDF", "Channels", "ChassisPort", "ChipSignature",
                 "ChipSubsystem", "ConfigStatus", "CoreDescriptor", "DMABase", "DeviceControl",
                 "FPGAProbe", "FPGASignature", "IDStatus", "IOPortDescriptor", "LinkStatus",
                 "PCICommand", "ProbeVersion", "Revision", "Subsystem"}
    for key, card, bus in zip("AB", host["cards"], pci["cards"]):
        port = card["port"]
        check(bus, key, bdf=card["bdf"], tunnel=True, class_code="118000", revision=0,
              memory_bytes=262144, pxie5160_channels=2)
        p = card["probe"]
        require(set(p) == cold_keys and all(type(v) is int for v in p.values()), "unexpected driver fields")
        check(p, key, BAR0Type=0, FPGASignature=0, Revision=0, ChipSubsystem=0x76D01093)
        require(card["bdf"] == f"{p['BDF']>>8}:{(p['BDF']>>3)&31}:{p['BDF']&7}", "incorrect BDF")
        denied = pair.path(key+"-denied", ".log").read_text().strip().split()[-1]
        observed.append(dict(card=key, model="PXIe-5160", port=port, bdf=card["bdf"], channels=2,
                             driverVersion=p["ProbeVersion"], unprivilegedOpen=denied, signedQuery=True,
                             jacks=["CH0", "CH1", "TRIG"], configStatus=p["ConfigStatus"],
                             pciCommand=p["PCICommand"]))
    require(len({c["bdf"] for c in host["cards"]+[controller]}) == 3, "aliased PCI functions")
    return dict(build=version, app=ui["view"], host=ui["bundle"], transport=native["transport"],
                installedHost=native["installedHost"], targetRecognized=native["ready"],
                controller=dict(model="PXIe-8379", port=controller["port"], bdf=controller["bdf"]),
                digitizers=observed, state="cold", inventoryReaders=["pxie.py", "PXIeHost"],
                sameServicesAfterOpen=True, inventoryUnchanged=True, consumed=link["consumed"],
                nativeControls=controls)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("root", type=Path)
    print(json.dumps(snapshot(parser.parse_args().root), indent=2))
