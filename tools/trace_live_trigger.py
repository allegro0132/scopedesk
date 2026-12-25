"""Audit the PXIe-5160 comparator and TDC routes in the pinned NI kernel package.

Offline only. A route between terminals does not establish electrical propagation,
event generation, or the ability to read timestamps while the ADC is running.
"""
from argparse import ArgumentParser
from collections import deque
from pathlib import Path
import io
import json
import zlib

from elftools.elf.elffile import ELFFile
from inspect_niscope import PACKAGES, read_pinned_members
from trace_routes import Reader, check, object_tables, vertices


def audit(directory):
    packages = {k: v for k, v in PACKAGES.items() if 'driver' in v[2]}
    raw = read_pinned_members(directory, packages)['driver']
    names, edges, rows = object_tables(raw)
    ro = ELFFile(io.BytesIO(raw)).get_section_by_name('.rodata').data()
    _, flags = vertices(Reader(zlib.decompress(ro[0x3dc60:0x3dc60 + 0xd3c])))

    def paths(source):
        # Only nodes with the MRU intermediate flag can forward a signal.
        # Minimize hops, not NI route cost. No link is inferred across the TDC.
        pending = deque([source])
        found = {source: [source]}
        while pending:
            node = pending.popleft()
            for src, dst, _, _ in edges:
                if src != node or dst in found:
                    continue
                found[dst] = found[src] + [dst]
                if flags[dst] & 32:
                    pending.append(dst)
        del found[source]
        return found

    fem = paths(names['AnalogFEMTrigger'])
    check(fem == {names['TDCInput']: [41, 43]}, 'comparator input')
    out = paths(names['TDCOutputEnabled'])
    controls = {k: out[names[k]] for k in
                ('StartTrigger', 'ArmTrigger', 'ReferenceTrigger', 'RecordAdvanceTrigger', 'TDCArm')}
    check(controls['StartTrigger'] == [37, 68, 39], 'local start')
    check(controls['ReferenceTrigger'] == [37, 69, 40], 'local reference')
    check(controls['TDCArm'] == [37, 62, 52], 'TDC arm via PXI star')
    check(not paths(names['TDCArm']), 'TDC arm sink')
    labels = {node: sorted(k for k, v in names.items() if v == node) for node in out}
    return dict(hardwareAccess=False, selectors=len(rows), directedEdges=len(edges),
                comparator=fem[43], controls=controls, reachable=labels)


if __name__ == '__main__':
    parser = ArgumentParser(description=__doc__)
    parser.add_argument('directory', type=Path)
    print(json.dumps(audit(parser.parse_args().directory), indent=2))
