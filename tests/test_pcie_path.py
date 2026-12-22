import copy
import json
import unittest
from unittest.mock import patch

from tests import test_pxie
from tools.verify_pcie_path import analyze, inspect


class Transport(unittest.TestCase):
    def setUp(self):
        chassis = dict(device_name_key='PXIe-8379', vendor_id_key='0x0039', device_id_key='0x7605',
                       switch_uid_key="PRIVATE-TUNNEL-ID", mode_key="thunderbolt_one",
                       receptacle_upstream_ambiguous_tag=dict(current_speed_key="10 Gb/s"))
        self.profile = {"SPThunderboltDataType": [{"_items": [chassis]}]}
        self.raw = ''
        self.tree = ''

        def add(block, depth, actual, cap=None):
            self.raw += block + f'    "IOPCIExpressLinkStatus" = {actual}\n'
            if cap is not None:
                self.raw += f'    "IOPCIExpressLinkCapabilities" = {cap}\n'
            self.tree += '  '*depth + block.splitlines()[0]+'\n'

        def bridge(node, bdf, dev):
            return f'''+-o bridge  <class IOPCIDevice, id 0x{node:x}, registered>
    "pcidebug" = "{bdf}"
    "vendor-id" = <{dev}>
    "device-id" = <32860000>
    "class-code" = <00040600>
'''
        # Two PCI domains may use the same BDF. Filter by actual parent ID.
        add(bridge(17, "2:3:0(3:10)", "86800000"), 0, 17, 17)
        add(bridge(18, "2:3:0(3:10)", "86800000"), 0, 66, 66)
        add(bridge(19, "3:0:0(4:10)", "b5100000"), 1, 66, 66)
        for port, bus in ((3, 6), (4, 5), (2, 7)):
            fixture = test_pxie.Dual5160
            link = 17 if bus == 5 else 65
            add(fixture.bridge(bus, port), 2, link)
            end = fixture.endpoint(bus, bus != 5).split("  +-o PXIeProbe")[0]
            add(end.replace('    "IOPCIExpressLinkStatus" = 4161\n', ''), 3, link, link)

    def test_distinct_links(self):
        report = analyze(self.raw, self.tree, self.profile)
        self.assertEqual([p["generation"] for p in report["switchUplink"]], [2, 2])
        self.assertEqual([v["endpoint"]["lanes"] for v in report["branches"].values()], [4, 4, 1])
        self.assertEqual(report["branches"]["A"]["endpoint"]["bdf"], "7:0:0")
        self.assertFalse(report["payloadMeasured"])
        self.assertNotIn("PRIVATE", json.dumps(report))
        self.assertEqual(report["thunderbolt"]["reportedSpeed"], "10 Gb/s")

    def test_inconsistent_links(self):
        for value in (0, 17, 66, 65535):
            with self.subTest(value=value), self.assertRaises(ValueError):
                analyze(self.raw.replace('Status" = 65', f'Status" = {value}', 1), self.tree, self.profile)
        for old, new in (('0x100000007', '0x100000008'), ('0x100000006', '0x100000007'),
                         ('0x3ea', '0x3ed'), ('0x13,', '0x11,')):
            with self.subTest(old=old), self.assertRaises(ValueError):
                analyze(self.raw, self.tree.replace(old, new), self.profile)
        with self.assertRaises(ValueError):
            analyze(self.raw + self.raw, self.tree, self.profile)
        changed = copy.deepcopy(self.profile)
        changed['SPThunderboltDataType'] *= 2
        with self.assertRaises(ValueError):
            analyze(self.raw, self.tree, changed)

    def test_change_during_snapshot(self):
        for last in (self.raw.replace("0x100000007", "0x100000009"),
                     self.raw.replace('Status" = 65', 'Status" = 33')):
            with self.subTest(), patch('subprocess.check_output', side_effect=[
                    self.raw, self.tree, json.dumps(self.profile), last]), self.assertRaises(ValueError):
                inspect()
