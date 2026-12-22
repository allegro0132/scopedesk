"""Cross-check NI-SCOPE's Tomic read offset and field decoding in private RAM.

No host, EEPROM or physical bus. Only a synthetic byte pattern can be passed
to the read callback. The driver proxy has no OS session. No write callback
or code path is used. This is a format test, not a calibration certificate.
"""
from collections import Counter
from hashlib import sha256
from pathlib import Path
import sys

from calibration_integrity import AREAS, LOGICAL_BYTES
from trace_calibration import Expert, Runtime, TOPAZ, regid


class Reader(Runtime):
    def decode(self):
        assert self.get(self.obj + 8, 4) == 3
        assert self.get(self.obj + 0x20, 4) == 0
        assert self.get(self.obj + 0xd4, 4) == 1
        self.proxy = self.allocate(0x30)
        self.call(0x16fad0, self.proxy, 0, self.status)
        assert self.get(self.proxy) == 0x1dbf48 and self.get(self.proxy + 8) == 0
        self.put(self.obj + 0x18, self.proxy)
        self.hook(0x16a320, self.allocated)
        self.hook(0x9e970, self.read_sample)
        self.hook(0x91d60, self.capture)
        self.hook(0x923c3, self.check_decoded)
        self.nodes = []
        self.expected = None
        self.finished = False
        self.call(0x92320, self.obj, self.status)
        assert self.finished and self.get(self.status + 8, 4) == 0

    def read_sample(self, u, addr, *_):
        assert self.arg(0) == self.proxy and self.expected is None
        assert self.arg(1) == 0 and self.arg(2) == LOGICAL_BYTES
        assert self.arg(3) == self.get(self.obj + 0x10) and self.arg(4) == self.status
        # The deliberately non-symmetric bytes expose byte swaps and shifts.
        self.expected = bytes((73*i + 11) & 255 for i in range(LOGICAL_BYTES))
        self.u.mem_write(self.arg(3), self.expected)
        self.ret()

    def capture(self, u, addr, *_):
        node = self.arg(0) - 0x158
        off = self.get(node + 0x258, 4)
        assert self.arg(1) == self.get(self.obj + 0x10) + off
        self.nodes.append((node, off))

    def check_decoded(self, u, addr, *_):
        counts = Counter()
        coverage = set()
        for node, off in self.nodes:
            width = self.get(node + 0x248, 4)
            code = self.get(node + 0x250, 4)
            assert width in (1, 2, 4, 8) and off + width <= LOGICAL_BYTES
            raw = self.expected[off:off+width]
            assert raw == self.u.mem_read(node + 0x1d8, width)
            counts[code, width] += 1
            coverage.update(range(off, off+width))
        assert counts == {(7, 4): 2241, (1, 4): 4840, (2, 2): 19,
                          (3, 1): 21, (9, 8): 2, (4, 4): 4}
        for area in AREAS:
            assert all(i in coverage for i in range(area.start, area.end))
            assert area.word in coverage and area.word + 1 in coverage
        assert not self.finished
        self.finished = True
        # Exit via the routine's own epilogue before integrity processing.
        # The separate trace_integrity exercises all six checksums.
        u.reg_write(regid("rip"), 0x923fe)


def main(path):
    root = path / "files/usr/lib/x86_64-linux-gnu"
    q = Reader((root / "libnihsdru.so.26.8.0").read_bytes())
    spec = Expert((root / "libnihsdeu.so.26.8.0").read_bytes()).make(TOPAZ, True)
    q.generate(spec)
    q.decode()
    print("Tomic runtime: read at logical 0, length 28672,",
          len(q.nodes), "decoded fields byte-exact, synthetic SHA256",
          sha256(q.expected).hexdigest())


if __name__ == "__main__":
    main(Path(sys.argv[1]))
