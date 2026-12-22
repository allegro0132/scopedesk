"""Read the SD200 PCIe tree and negotiated links without opening a device.

A Thunderbolt tunnel can share BDF numbers with a different PCI domain.
Follow registry parent IDs, not bridge bus ranges, to find the common
upstream path. Export only the links of this chassis. No serial or UUID.
"""
import json
from pathlib import Path
import re
import subprocess
import sys

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pxie


def require(valid, msg):
    if not valid:
        raise ValueError(msg)


def registry_id(line):
    m = re.search(r'\bid (0x[0-9a-fA-F]+),', line)
    return int(m[1], 16) if m else None


def links(raw):
    devices = {}
    for block in re.split(r'(?m)^\+-o ', raw)[1:]:
        head = block.splitlines()[0]
        rid = registry_id(head)
        if not rid:
            continue
        require(rid not in devices, "duplicate PCI registry entry")
        devices[rid] = block
    return devices


def hop(block):
    def field(key):
        m = re.search(r'"'+key+r'" = <([\da-fA-F]{8})>', block)
        require(m, "missing PCI identifier")
        return int.from_bytes(bytes.fromhex(m[1]), "little")

    def pair(key):
        n = pxie._number(block, "IOPCIExpressLink"+key)
        require(n is not None and n & 15 in range(1, 7) and
                (n >> 4) & 63 in (1, 2, 4, 8, 12, 16, 32), "missing or invalid link")
        return [n & 15, (n >> 4) & 63]

    m = re.search(r'"pcidebug" = "(\d+:\d+:\d+)(?:\((\d+):(\d+)\))?"', block)
    require(m and pxie.bdf_tuple(m[1]), "invalid PCI address")
    actual, maximum = pair("Status"), pair("Capabilities")
    require(all(a <= b for a, b in zip(actual, maximum)), "inconsistent link capability")
    return dict(device=f"{field('vendor-id'):04x}:{field('device-id'):04x}",
                bdf=m[1], generation=actual[0], lanes=actual[1],
                maxGeneration=maximum[0], maxLanes=maximum[1])


def ancestry(tree, devices, endpoints):
    stack, found = [], {}
    for line in tree.splitlines():
        depth = line.find("+-o ")
        if depth < 0:
            continue
        while stack and stack[-1][0] >= depth:
            stack.pop()
        node = registry_id(line)
        stack.append((depth, node))
        if node in endpoints:
            require(node not in found, "repeated PCI endpoint")
            found[node] = [k for _, k in stack if k in devices]
    require(set(found) == set(endpoints), "PCI tree changed during enumeration")
    return [found[k] for k in endpoints]


def thunderbolt(items):
    for item in items:
        if item.get("device_name_key", "").strip() == "PXIe-8379":
            yield item
        yield from thunderbolt(item.get("_items", []))


def analyze(raw, tree, profile):
    items = profile["SPThunderboltDataType"]
    roots = list(thunderbolt(items))
    require(len(roots) == 1, "expected one Thunderbolt PXIe-8379")
    root = roots[0]
    require(int(root["vendor_id_key"], 16) == 0x39 and int(root["device_id_key"], 16) == 0x7605,
            "unexpected Thunderbolt root")
    rows = pxie.pci_devices(raw)
    result = pxie.check(dict(pci=rows, thunderbolt=list(pxie.thunderbolt(items))))
    require(result["routing_ok"], "unverified SD200 port assignment")
    targets = result["cards"] + [d for d in rows if d["via_8379"] and d["pci"] == "1093:727e"]
    require([d["port"] for d in targets] == [2, 3, 4], "unexpected slot layout")
    ids = [int(d["registry_id"], 16) for d in targets]
    devices = links(raw)
    paths = ancestry(tree, devices, ids)
    common = []
    for level in zip(*paths):
        if len(set(level)) != 1:
            break
        common.append(level[0])
    require(len(common) >= 2 and len(set(path[-2] for path in paths)) == 3,
            "separate controller and digitizer paths required")
    # Include only the switch uplink and its parent. PCI roots on Apple
    # Silicon can have placeholder link status values for internal buses.
    upstream = [hop(devices[rid]) for rid in common[-2:]]
    require(upstream[-1]["device"] == "10b5:8632", "missing common PLX switch")
    branches = {}
    for name, target, path in zip(("A", "B", "management"), targets, paths):
        require(len(path) == len(common)+2, "unexpected PCI topology")
        bridge, endpoint = [hop(devices[rid]) for rid in path[-2:]]
        port = pxie._bridge(devices[path[-2]])
        require(bridge["device"] == "10b5:8632" and port and
                port["port"] == target["port"] and port["switch_bus"] == target["switch_bus"] and
                port["secondary"] == pxie.bdf_tuple(endpoint["bdf"])[0] and
                endpoint["device"] == target["pci"] and endpoint["bdf"] == target["bdf"],
                "PCI parent disagrees with endpoint")
        branches[name] = dict(port=target["port"], bridge=bridge, endpoint=endpoint)
    for a, b in [upstream] + [[v["bridge"], v["endpoint"]] for v in branches.values()]:
        require((a["generation"], a["lanes"]) == (b["generation"], b["lanes"]),
                "opposite ends disagree on negotiated link")
    port = root.get("receptacle_upstream_ambiguous_tag", {})
    speed = port.get("current_speed_key")
    mode = root.get("mode_key")
    return dict(thunderbolt=dict(mode=mode if mode in ("thunderbolt_one", "thunderbolt_two",
                      "thunderbolt_three", "thunderbolt_four") else None,
                reportedSpeed=speed if isinstance(speed, str) and re.fullmatch(r'\d+(?:\.\d+)? Gb/s', speed) else None),
                switchUplink=upstream, branches=branches, payloadMeasured=False)


def inspect():
    def registry(*args):
        return subprocess.check_output(["/usr/sbin/ioreg", "-w", "0", *args], text=True)

    def pci():
        return registry("-r", "-c", "IOPCIDevice", "-l", "-d", "1")

    before = pci()
    tree = registry("-p", "IOService")
    profile = json.loads(subprocess.check_output(
        ["/usr/sbin/system_profiler", "SPThunderboltDataType", "-json"]))
    after = pci()
    require({d["registry_id"] for d in pxie.pci_devices(before) if d["via_8379"]} ==
            {d["registry_id"] for d in pxie.pci_devices(after) if d["via_8379"]},
            "device replaced during enumeration")
    result = analyze(before, tree, profile)
    require(result == analyze(after, tree, profile), "link changed during enumeration")
    return result


if __name__ == "__main__":
    try:
        print(json.dumps(inspect(), indent=2, sort_keys=True))
    except (ValueError, KeyError, OSError, subprocess.CalledProcessError) as exc:
        raise SystemExit(f"SD200 topology check failed: {exc}")
