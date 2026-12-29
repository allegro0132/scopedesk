"""Find the PXIe-5160 CableSense calibration evidence without an instrument.

Use the checked, original NI 26.8 map and attribute initialization code.
This diagnostic never requests the option, drives a line, or interprets a
positive voltage as an entitlement. No calibration payload is exported.
"""
import json
from pathlib import Path
import struct
import sys

from trace_calibration import Expert, Runtime, TOPAZ, READ_EXEC, STACK, regid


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


class Voltage(Expert):
    """Exercise the default initializer and the actual two-channel loop.

    The stubs only construct a field handle and supply synthetic float32
    values when the expert requests them. Do not call a real initializer.
    """
    def __init__(self, blob):
        super().__init__(blob)
        for base in (0x150000, 0x1b6000, 0x1b7000, 0x1c3000, 0x376000, 0x377000):
            self.u.mem_map(base, 4096, READ_EXEC)
            self.u.mem_write(base, blob[base:base+4096])
        self.board = self.allocate(0x5200)
        self.inputs = self.allocate(16)
        self.slots = [self.allocate(0x4100) for _ in range(2)]
        self.reader = self.allocate(8)
        self.methods = self.allocate(0x100)
        self.put(self.board+0x30, self.inputs)
        self.put(self.board+0x4bf0, self.inputs)
        self.put(self.board+0x4bf8, self.inputs+16)
        for i, base in enumerate(self.slots):
            self.put(self.inputs+8*i, base)
        self.put(self.board+0x50, self.reader)
        self.put(self.reader, self.methods)
        self.put(self.methods+0xd0, 0x150800)
        self.hook(0x1505a0, self.channel)
        self.hook(0x150310, self.field)
        self.hook(0x14fec0, self.combine)
        self.hook(0x150800, self.value)

    def reg(self, key, x):
        self.u.reg_write(regid(key), x)

    def channel(self, *args):
        assert self.arg(2) == self.status and self.arg(3) == 0
        assert self.arg(1) == len(self.asks) < 2
        self.put(self.arg(0), self.arg(1))
        self.ret()

    def field(self, *args):
        assert self.get(self.arg(1), 4) == 136
        self.put(self.arg(0), 136)
        self.ret()

    def combine(self, *args):
        assert self.get(self.arg(1)) == 136
        self.put(self.arg(0), self.get(self.arg(2)))
        self.ret()

    def value(self, *args):
        assert self.arg(0) == self.reader and self.arg(2) == self.status
        i = self.get(self.arg(1))
        assert i == len(self.asks) < 2
        self.asks.append(i)
        self.reg("xmm0", struct.unpack("<I", struct.pack("<f", self.synthetic[i]))[0])
        self.ret()

    def fields(self, base):
        return struct.unpack("<ddd", self.u.mem_read(base+0x3fa0, 24))

    def initial(self, i):
        base = self.slots[i]
        self.u.mem_write(base+0x3f70, b"\xa5"*0x48)
        self.reg("rbx", self.board)
        self.reg("r13", 8*i)
        self.reg("r12", self.status)
        self.reg("xmm0", 0x3ff0000000000000)
        self.reg("rsp", STACK-0x200)
        # The generic attribute at 0x3f70 is explicitly passed +0.0.
        self.run(0x1c33fa, 0x1b7036)
        assert self.get(base+0x3f78, 4) == 0x1a94
        assert self.fields(base) == (0., 0., 0.)

    def compare(self, revision):
        self.synthetic = (.375, .8125)
        self.asks = []
        for i in range(2):
            self.initial(i)
        self.reg("rsp", STACK-0x200)
        self.put(STACK-0x200, self.allocate(16))
        self.put(STACK-0x1f8, self.allocate(16))
        self.reg("rbx", self.status)
        self.reg("rbp", self.board)
        self.reg("rax", revision)
        self.run(0x344da8, 0x344ea1)
        assert self.asks == ([] if revision <= 2 else [0, 1])
        for i, base in enumerate(self.slots):
            value = 0. if revision <= 2 else self.synthetic[i]
            assert self.fields(base) == (value,)*3
        return len(self.asks)

    def task_error(self):
        for running in (0, 1):
            for enable in (0, 1):
                self.reg("rax", running)
                self.reg("rbx", enable)
                self.reg("r12", self.status)
                self.run(0x376e79, 0x377019 if enable and not running else 0x376e85)
                if enable and not running:
                    assert self.arg(1) == 0xfffcf0e5
        return -200475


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
    voltage = Voltage(e)
    reads = sum(voltage.compare(revision) for revision in range(256))
    assert reads == 506
    return dict(mapRevisionOffset=24, minimumRevision=3, voltageKey=136,
                floatOffsets=[m.found[136, i] for i in range(4)], dualChannelSlots=[0, 1],
                checksumArea=[128, 160], revisionsCompared=256, hardwareAccess=False,
                voltageAttribute=0x1a94, defaultVoltage=0., simulatedVoltageReads=reads,
                notRunningError=voltage.task_error(), optionProven=False)


if __name__ == '__main__':
    if not __debug__ or len(sys.argv) != 2:
        raise SystemExit('usage: python3 -B tools/trace_cablesense.py NI_LINUX_DIRECTORY')
    print(json.dumps(trace(Path(sys.argv[1])), indent=2))
