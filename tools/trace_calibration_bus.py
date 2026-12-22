"""Trace the Tomic EEPROM aperture with pinned NI x86-64 routines.

All objects, capability tables, registers and bus responses are synthetic.
No DriverKit, physical device, real calibration dump or write opcode.
"""
import struct

from trace_dma import VirtualScope, STUB, k


def crc(data):
    state = 0
    for b in data:
        state ^= b
        for _ in range(8):
            state = (state >> 1) ^ (0xa001 if state & 1 else 0)
    return state


class Memory(VirtualScope):
    def __init__(self):
        super().__init__()
        self.spi = self.alloc()
        self.ports = self.alloc()
        self.ctl = self.alloc(0x500)
        self.caps = self.alloc()
        self.page = 0
        self.data = bytearray((73*i + 11) & 255 for i in range(65536))
        self.pages = []
        self.reads = []
        self.hook(13122, lambda: self.alloc(self.arg(0)))
        self.hook(19134, self.zero)
        self.hook(13050, lambda: 0)

        # Minimal read-only Topaz SPI object and 4 KiB production geometry.
        # Only the ABI for byte reads and page selection is stubbed.
        self.p(self.spi, self.ports)
        self.p(self.ports, self.syms[k(1151)])
        self.p(self.ports + 8, self.syms[k(1163)])
        self.p(self.spi + 8, 0x5000, 4)
        self.p(self.spi + 12, 0x1000, 4)
        self.p(self.spi + 0x10, self.io)
        self.p(self.spi + 0x20, self.ctl)
        self.p(self.spi + 0x31, 3, 1)
        self.p(self.io + 0x180, STUB + 0x8100)
        self.handlers[STUB + 0x8100] = self.octet
        self.p(self.ctl + 0x448, self.ports + 0x80)
        self.p(self.ports + 0x90, STUB + 0x8110)
        self.handlers[STUB + 0x8110] = self.select

    def write(self):
        raise AssertionError("Unexpected MMIO write")

    def read(self):
        raise AssertionError("Unexpected MMIO read")

    def zero(self):
        addr, value, count = (self.arg(i) for i in range(3))
        assert value == 0 and count < 1024
        self.u.mem_write(addr, bytes(count))
        return addr

    def octet(self):
        assert self.arg(0) == self.io and self.arg(1) == 0
        offset = self.arg(2) - 0x5000
        assert 0 <= offset < 4096 and self.arg(3) == 0xc0000000
        address = self.page + offset
        self.reads.append(address)
        return self.data[address]

    def select(self):
        assert self.arg(0) == self.ctl + 0x448 and self.arg(1) == self.status
        page = self.g(self.ctl + 0x458, 4)
        assert page % 4096 == 0 and page < 65536
        assert (self.arg(2) & 1) == int(page != self.page)
        if page != self.page:
            self.pages.append(page)
        self.page = page

    def directory(self, code):
        data = self.data
        selector = code and 1 or 0
        struct.pack_into("<IIII", data, 12, 24, 32, 64, selector)
        block = 64 if selector else 32
        tags = [(1,1), (0x40, 0x300), (0x42, 0x680), (0x100, 0x101)]
        if code is not None:
            tags.insert(2, (0x46, code))
        payload = struct.pack("<I", 1) + b"".join(struct.pack("<HH", v,t) for t,v in tags)
        struct.pack_into("<II", data, block, 0x10001, len(payload) + 4)
        data[block + 8:block + 8 + len(payload)] = payload
        struct.pack_into("<I", data, block + 8 + len(payload), crc(payload))
        self.call(9937, self.caps, self.spi, self.status)
        # k1140 calls the 0x18 method on the capabilities object followed
        # by k1160 on the same SPI device. The other two tags are decoys.
        getter = self.g(self.g(self.caps) + 0x18)
        assert getter == self.syms[k(9922)]
        out = self.alloc(4)
        self.call(9922, self.caps, out, self.status)
        offset = self.g(out, 4)
        assert offset == (0xdeadbeef if code is None else code)
        if code is not None:
            self.call(1160, self.spi, offset, self.status)
            assert self.g(self.spi + 0x34, 4) == code
        return offset

    def read_logical(self, pos, count):
        self.reads.clear()
        self.pages.clear()
        data = self.alloc(count)
        start = self.g(self.spi + 0x34, 4) + pos
        assert 0 <= pos < 0x7000 and 0 < count <= 0x7000-pos and start+count <= 65536
        self.call(1163, self.spi, pos, count, data, self.status)
        assert self.reads == list(range(start,start+count))
        assert self.u.mem_read(data,count) == self.data[start:start+count]
        return self.pages


def main():
    bytes_read = 0
    for code in [0x1000,0x8000,0x9000,0x124,0,None]:
        q = Memory()
        q.directory(code)
        if not code:
            continue
        for pos,count in [(0,16),(123,8),(256,8),(384,8),(4076,32),(7820,8),(8036,16),
                          (8256,12),(10176,12),(12096,12),(14016,12),(16656,12),(28656,16)]:
            q.read_logical(pos,count)
            bytes_read += count
    q = Memory()
    assert q.directory(0x500) == 0x500
    transitions = []
    # Exercise every byte in unaligned chunks, including all seven seams.
    for pos in range(0, 0x7000, 251):
        count = min(251, 0x7000 - pos)
        transitions += q.read_logical(pos, count)
        bytes_read += count
    assert transitions == list(range(4096, 32768, 4096)), transitions
    print("Tomic SPI on virtual bus: 7 synthetic directories, 0x46 via k9922,",
          bytes_read, "checked logical bytes, absent tag and zero distinguished")


if __name__ == "__main__":
    main()
