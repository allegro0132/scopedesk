"""Find the PXIe-5160 CableSense calibration evidence without an instrument.

Use the checked, original NI 26.8 map and the map-revision branch only.
This diagnostic never requests the option, drives a line, or interprets a
positive voltage as an entitlement. No calibration payload is exported.
"""
import json
from pathlib import Path
import struct
import sys

from trace_calibration import Expert, Runtime, TOPAZ, rax


class CableKeys(Runtime):
    def __init__(self, data):
        self.found = {}
        super().__init__(data)

    def typed(self, cpu, pc, *args):
        super().typed(cpu, pc, *args)
        k, offset, desc = (self.arg(i) for i in range(1, 4))
        field = self.get(k + 8, 4)
        if field not in (42, 136):
            return
        size, width, kind = struct.unpack('<III', cpu.mem_read(desc + 0x70, 12))
        assert (size, width, kind) == ((1, 1, 3) if field == 42 else (4, 4, 7))
        ch = self.get(k + 0x38, 4) if field == 136 else None
        slot = field, ch
        assert slot not in self.found
        self.found[slot] = offset


def trace(directory):
    lib = directory / 'files/usr/lib/x86_64-linux-gnu'
    e = (lib / 'libnihsdeu.so.26.8.0').read_bytes()
    model = Expert(e)
    m = CableKeys((lib / 'libnihsdru.so.26.8.0').read_bytes())
    m.generate(model.make(TOPAZ, True))
    assert m.found == {(42, None): 24, **{(136, i): 128+4*i for i in range(4)}}
    for instruction, name, offset, key in (
        (0x344d6d, b'EEPROMMapRevision;', 0x344d7b, 42),
        (0x344dfb, b'kFieldCableSenseVoltage;', 0x344e14, 136),
    ):
        pos = instruction+7+struct.unpack_from('<i', e, instruction+3)[0]
        assert e[pos:pos+len(name)+1] == name + bytes(1)
        assert struct.unpack_from('<I', e, offset)[0] == key
    # Execute just the revision comparison and branch. The two destinations
    # are respectively past the whole loop and at its channel-count test.
    for revision in range(256):
        model.u.reg_write(rax, revision)
        model.run(0x344da8, 0x344ea1 if revision <= 2 else 0x344db0, count=2)
    return dict(mapRevisionOffset=24, minimumRevision=3, voltageKey=136,
                floatOffsets=[m.found[136, i] for i in range(4)], dualChannelSlots=[0, 1],
                checksumArea=[128, 160], revisionsCompared=256, hardwareAccess=False)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('usage: python3 -B tools/trace_cablesense.py NI_LINUX_DIRECTORY')
    print(json.dumps(trace(Path(sys.argv[1])), indent=2))
