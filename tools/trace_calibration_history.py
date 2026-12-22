"""Resolve the PXIe-5160 service fields with the pinned NI-SCOPE runtime.

Both records are synthetic. The only bus callback fills a private byte array.
Stop the calendar conversion before libc can normalize dates or apply a zone.
"""
import json
from pathlib import Path
import struct
import sys

from calibration_integrity import AREAS, LOGICAL_BYTES, compare
from trace_calibration import Expert, TOPAZ, STACK, regid, rax
from trace_calibration_read import Reader
from trace_dma import args, rsp

# Names, relative offsets, widths and native type IDs in field number order.
FIELDS = (
    ("CalCount", 16, 2, 2), ("CalTemperature", 18, 4, 7),
    ("Second", 0, 1, 3), ("Minute", 1, 1, 3), ("Hour", 2, 1, 3),
    ("Day", 3, 1, 3), ("Month", 4, 1, 3), ("Year", 5, 2, 2),
)
# count, temperature, second through year. The same examples are checked
# in tests/calibration.cpp and tests/CalibrationTest.swift.
EXAMPLES = ((83, 26.75, 42, 16, 9, 29, 2, 2024), (116, 26.875, 48, 17, 14, 30, 6, 2025))


class History(Reader):
    def typed(self, u, addr, *rest):
        super().typed(u, addr, *rest)
        key, offset, desc = (self.arg(n) for n in (1, 2, 3))
        field = self.get(key + 8, 4)
        if not 57 <= field <= 64:
            return
        assert self.get(key + 0x84, 1)
        area = self.get(key + 0x80, 4)
        if area == 2:  # No factory identity fields.
            return
        assert area in (0, 1) and (area, field) not in self.schema
        name, rel, width, tag = FIELDS[field - 57]
        text = bytes(u.mem_read(self.get(key + 0x10), 48)).split(b"\0")[0].decode()
        assert text == name + ";"
        assert struct.unpack("<III", u.mem_read(desc + 0x70, 12)) == (width, width, tag)
        assert offset == AREAS[4 - 2 * area].start + rel
        self.schema[area, field] = dict(field=field, name=name, offset=offset, width=width, tag=tag)

    def read_sample(self, u, addr, *rest):
        super().read_sample(u, addr, *rest)
        data = bytearray(self.expected)
        for index, (counter, temperature, *calendar) in enumerate(EXAMPLES):
            start = AREAS[4 - 2 * index].start
            struct.pack_into("<5BH", data, start, *calendar)
            struct.pack_into("<Hf", data, start + 16, counter, temperature)
        for a in AREAS:
            struct.pack_into("<H", data, a.word, sum(data[a.start:a.end]) & 0xffff)
        self.expected = bytes(data)
        assert all(row.matches for row in compare(self.expected))
        self.u.mem_write(self.arg(3), self.expected)

    def resolved_entry(self, u, addr, *_):
        node = u.reg_read(regid("r12"))
        assert not self.get(node + 0x340, 4)
        offset = self.get(node + 0x258, 4)
        width = self.get(node + 0x248, 4)
        assert self.get(node + 0x268, 4) == 86 - 2 * self.area
        assert self.get(node + 0x1d8, width) == int.from_bytes(self.expected[offset:offset + width], "little")
        self.seen.append((offset, width, self.get(node + 0x250, 4)))

    def dates(self, spec):
        self.schema = {}
        self.generate(spec)
        assert len(self.schema) == 16
        self.decode()
        assert self.get(self.obj + 8, 4) == 3
        # Reader.decode checks all 7,127 decoded fields. Model the loaded
        # in-memory state for the read-only date getter, as in trace_integrity.
        self.put(self.obj + 8, 4, 4)
        self.hook(0x941aa, self.resolved_entry)
        key, pair, value = self.allocate(0xb8), self.allocate(24), self.allocate(8)
        self.put(pair + 8, pair + 16)
        self.u.mem_write(pair + 16, b"field\0")
        rows = []
        for area in (1, 0):
            self.area = area
            offset = AREAS[4 - 2 * area].start
            entries = []
            for field in range(57, 65):
                item = self.schema[area, field]
                width, tag = item["width"], item["tag"]
                self.put(pair, field, 4)
                self.call(0x16eee0, key, pair)
                self.put(value, area, 4)
                self.call(0x16d7f0, key, value, self.status)
                self.seen = []
                slot = {2: 0xa0, 3: 0xa8, 7: 0xd0}[tag]
                self.call(self.get(self.get(self.obj) + slot), self.obj, key, self.status)
                assert self.seen == [(item["offset"], width, tag)]
                bits = self.u.reg_read(regid("xmm0") if tag == 7 else rax)
                result = bits & ((1 << (8 * width)) - 1)
                if tag == 7:
                    result, = struct.unpack("<f", result.to_bytes(4, "little"))
                assert result == EXAMPLES[area][field - 57]
                entries.append(dict(item, synthetic=result))

            # Run the actual date getter to immediately before mktime().
            fn = self.get(self.get(self.obj) + 0xf0)
            assert fn == 0x9b8b0 and self.plt[0x7b9c0][0] == "mktime"
            self.seen = []
            self.u.reg_write(rsp, STACK)
            for r, v in zip(args, (self.allocate(16), self.obj, area, self.status)):
                self.u.reg_write(r, v)
            self.run(fn, 0x9bc7b, count=1000000)
            tm = struct.unpack("<6i", self.u.mem_read(self.arg(0), 24))
            assert self.seen == [(offset+5, 2, 2)] + [(offset+i, 1, 3) for i in range(4, -1, -1)]
            second, minute, hour, day, month, year = EXAMPLES[area][2:]
            assert tm == (second, minute, hour, day, month - 1, year - 1900)
            rows.append(dict(section=AREAS[4 - 2 * area].name, calibrationType=area,
                             fields=entries, calendarBeforeMktime=tm))
        return dict(origin="synthetic", timeZoneVerified=False, decodedFields=len(self.nodes), areas=rows)


if __name__ == "__main__":
    root = Path(sys.argv[1]) / "files/usr/lib/x86_64-linux-gnu"
    vm = History((root / "libnihsdru.so.26.8.0").read_bytes())
    target = Expert((root / "libnihsdeu.so.26.8.0").read_bytes()).make(TOPAZ, True)
    print(json.dumps(vm.dates(target), indent=2, sort_keys=True))
