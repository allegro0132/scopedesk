"""Reproduce the NI runtime's six logical checksums on a virtual CPU.

Use only a private RAM image and constructor defaults or a synthetic pattern.
No physical calibration image, bus, kernel service or device is used.
"""
import json
from pathlib import Path
import sys

from calibration_integrity import AREAS, LOGICAL_BYTES, compare
from trace_calibration import Expert, Runtime, TOPAZ, regid, rax


class FieldSums(Runtime):
    def begin_area(self, u, addr, *_):
        assert self.arg(0) == self.obj and self.arg(2) == 0
        assert self.arg(3) == self.status and not self.get(self.status + 8, 4)
        field = self.get(self.arg(1) + 8, 4)
        assert field == 82 + len(self.sums)
        self.area = AREAS[field - 82]
        self.ranges = []

    def include(self, u, addr, *_):
        # Mode 0 sums bytes of the decoded fields in the runtime tree.
        # The order is by key, so verify coverage by offset separately.
        node = u.reg_read(regid("rbx"))
        size = self.get(node + 0x248, 4)
        width = self.get(node + 0x24c, 4)
        kind = self.get(node + 0x250, 4)
        offset = self.get(node + 0x258, 4)
        assert kind in (1, 2, 3, 4, 7, 9) and size == width and size in (1, 2, 4, 8)
        assert self.area.start <= offset and offset + size <= self.area.end
        self.ranges.append((offset, size))
        data = node + 0x1d8
        if self.pattern is None:
            self.image[offset:offset + size] = u.mem_read(data, size)
        else:
            u.mem_write(data, self.pattern[offset:offset + size])

    def end_area(self, u, addr, *_):
        assert self.area.fields == len(self.ranges)
        cursor = self.area.start
        for offset, size in sorted(self.ranges):
            assert cursor == offset
            cursor += size
        assert cursor == self.area.end
        accumulator = u.reg_read(rax)
        assert accumulator == sum(self.image[self.area.start:self.area.end])
        self.sums.append(accumulator)

    def prepare(self):
        assert self.get(self.obj + 8, 4) == 3
        assert not self.get(self.obj + 0x10) and not self.get(self.obj + 0x18)
        self.buffer = self.allocate(LOGICAL_BYTES)
        # Model the in-memory, initialized state. No external cache object,
        # flush callback, low-level transport or persistent media are present.
        self.put(self.obj + 0x10, self.buffer)
        self.put(self.obj + 8, 4, 4)
        self.hook(0x8dd90, self.begin_area)
        self.hook(0x8de97, self.include)
        self.hook(0x9130d, self.end_area)

    def check(self, pattern):
        self.pattern = pattern
        self.sums = []
        self.image = bytearray(pattern if pattern is not None else bytes(LOGICAL_BYTES))
        # The only changes to this virtual buffer must be the six 16-bit fields.
        sentinel = bytes([0xa5]) * LOGICAL_BYTES
        self.u.mem_write(self.buffer, sentinel)
        fn = self.get(self.get(self.obj) + 0x1b0)
        assert fn == 0x912c0
        self.call(fn, self.obj, self.status)
        assert not self.get(self.status + 8, 4)
        assert len(self.sums) == len(AREAS)
        actual = bytes(self.u.mem_read(self.buffer, LOGICAL_BYTES))
        expected = bytearray(sentinel)
        for area, value in zip(AREAS, self.sums):
            i = area.word
            expected[i:i + 2] = (value & 0xffff).to_bytes(2, "little")
            self.image[i:i + 2] = actual[i:i + 2]
        assert actual == expected
        assert all(row.matches for row in compare(bytes(self.image)))
        return sum(v > 0xffff for v in self.sums)


def main(path):
    root = path / "files/usr/lib/x86_64-linux-gnu"
    oracle = FieldSums((root / "libnihsdru.so.26.8.0").read_bytes())
    spec = Expert((root / "libnihsdeu.so.26.8.0").read_bytes()).make(TOPAZ, True)
    oracle.generate(spec)
    oracle.prepare()
    # Check both a constructor-only layout and varied bytes at each offset.
    overflow = oracle.check(None)
    assert overflow == 2
    pattern = bytes((i * 29 + i // 251 + 71) & 255 for i in range(LOGICAL_BYTES))
    overflow += oracle.check(pattern)
    assert overflow == 4
    print(json.dumps(dict(sections=len(AREAS), testImages=2, overflows=overflow,
                          fields=sum(a.fields for a in AREAS),
                          coveredBytes=sum(a.size for a in AREAS), physical=False)))


if __name__ == "__main__":
    if len(sys.argv) != 2 or not __debug__:
        sys.exit("usage: python3 tools/trace_integrity.py NI_LINUX_DIRECTORY")
    main(Path(sys.argv[1]))
