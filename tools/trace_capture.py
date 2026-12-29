"""Tomic finite-record and waveform readout trace on a synthetic bus.

Runs selected NI 26.8 x86-64 functions in Unicorn with simulated register
reads. Never loads a driver. The input is the same pinned package directory
as trace_dma.py. Clock configuration, front-end calibration, timeouts,
notifications, P2P and host DMA mapping are not hardware observations.
"""
import json
import struct
import sys
from trace_dma import VirtualScope, RAM, STUB, base, DMA


class Board(VirtualScope):
    def __init__(self):
        super().__init__()
        self.bus.update(
            {
                0x21030: 3,
                0x2000C: 0,
                0x20010: 0x728,
                0x20100: 0x10805,
                0x20E08: 0x800004C0,
            }
        )
        self.chuck = RAM + 0xB000
        self.timing = RAM + 0xD000
        self.cross = RAM + 0xE000
        self.dma = RAM + 0x10000
        self.p(self.dma + 0x18, self.dummy)
        self.m = RAM + 0x11000
        self.evt = RAM + 0x15000
        self.p(self.evt, self.evt + 0x80)
        self.p(self.evt + 0x90, STUB + 0x8010)
        self.p(self.evt + 0xA0, STUB + 0x8010)
        self.handlers[STUB + 0x8010] = lambda: 0
        self.hook(3752, self.timer)
        self.hook(5596, lambda: self.log("t", self.arg(0), self.arg(1)))
        for a in (19108, 19097, 13122):
            self.hook(a, lambda: self.alloc(self.arg(0) & 0xFFFFFFFF))
        for a in (13050, 19093, 19073, 8852, 8848):
            self.hook(a, lambda: 0)
        self.hook(11339, lambda: self.dma)
        for stub, name in self.ext.items():
            if name in (
                "_ZN9nNIORB1007tObjectC2Ev",
                "_ZN9nNIMRL10018tPrimitiveSettingsC2Ev",
                "_ZN9nNIMRL10018tPrimitiveSettingsD2Ev",
                "_ZN9nNIMRL10018tPrimitiveSettingsaSERKS0_",
            ):
                self.handlers[stub] = lambda: 0
            if name == "_Z8syncOpenRKN5iSync6tParamEPi":
                self.handlers[stub] = lambda: self.evt
        self.hook(19133, self.copy)
        self.hook(19134, self.zero)

    def timer(self):
        self.log("T", self.arg(1), self.arg(2))
        return 0x30000

    def zero(self):
        target, byte, n = [self.arg(i) for i in range(3)]
        assert n <= 0x100000 and RAM <= target <= RAM + 0x800000 - n
        if n:
            self.u.mem_write(target, bytes([byte & 255]) * n)
        return target

    def copy(self):
        target, src, n = [self.arg(i) for i in range(3)]
        assert n <= 0x10000
        if n:
            self.u.mem_write(target, bytes(self.u.mem_read(src, n)))
        return target

    def setup_board(self):
        self.setup()
        self.call(7130, self.chuck, self.ser, self.status)
        self.call(10277, self.timing, self.io, 0, self.status)
        self.call(9909, self.cross, self.io, 0, self.status)
        self.call(
            7654,
            self.m,
            0,
            self.dma,
            self.timing,
            self.cross,
            self.dsf,
            self.chuck,
            self.pll,
            self.ser,
            self.evt,
            0,
            0,
            0,
            400000000,
            2,
            0,
            3,
            self.dummy,
            0,
            0,
            self.status,
        )
        for n in range(4):
            self.p(
                self.chuck + 0x208 + n * 0x28, 2, 4
            )  # k1132 .text cf4eb..cf578 Tomic
        self.log("M", 0, 0)

    def address(self):
        assert self.arg(0) == self.io
        space, offset = self.arg(1) & 0xFFFFFFFF, self.arg(2) & 0xFFFFFFFF
        if space == 0:
            assert 0x20000 <= offset < 0x40000
            return offset
        assert space == 0x46 and offset in (0x1054, 0x1058, 0x105C, 0x1060)
        return offset + self.origin

    def read(self):
        off = self.address()
        v = self.bus.get(off)
        if callable(v):
            v = v()
        if v == None:
            raise RuntimeError("unmapped virtual read %x" % off)
        self.log("R", off, v)
        return v

    def write(self):
        off = self.address()
        val = self.arg(3) & 0xFFFFFFFF
        self.log("W", off, val)
        self.onwrite(off, val)
        return 0

    def setup(self):
        self.origin = struct.unpack("<I", self.u.mem_read(base[2] + 0xD7DF4, 4))[0]
        assert self.origin == 0x1FE00
        self.bus.update({0x20E58: 1, 0x20E14: 13})
        self.call(5438, self.dsf, self.io, 0, self.status)
        self.call(
            "_5cb649f32c8a1a6126a769cc0d9d32a7", self.ser, self.io, 0x46, self.status
        )
        assert self.g(self.ser + 0x10, 4) == 0x46
        self.call(2366, self.pll, self.ser, self.status)
        self.call(
            3600,
            self.clk,
            0,
            self.pll,
            self.dsf,
            0,
            0,
            0,
            0,
            0,
            self.dummy,
            self.status,
        )

    def boot(self):
        self.setup_board()
        self.call(7628, self.m, self.status)
        self.bus.update({0x20E5C: 0x41C, 0x20108: 0})
        self.call(11777, self.m + 0x710, self.status)
        self.chs = self.g(self.m + 0x530)
        self.cfg = self.alloc(3 * 0x74 + 16)
        d = self.desc = self.alloc(0x18)
        self.p(d, self.cfg)
        self.p(d + 8, self.cfg + 3 * 0x74)
        self.p(d + 16, self.cfg + 3 * 0x74)
        self.general = self.alloc(0x200)
        for j in range(3):
            self.copyfill(self.cfg + 0x74 * j, self.chs + 0x158 * j + 0x20, 0x74)
        self.points = []
        self.ops.clear()

    def copyfill(self, to, src, n):
        self.u.mem_write(to, bytes(self.u.mem_read(src, n)))

    def err(self):
        raise RuntimeError(
            "NI status %x src=%x line=%x"
            % (self.arg(1) & 0xFFFFFFFF, self.arg(3), self.arg(4))
        )

    def count(self):
        self.ticks += 1
        return self.ticks

    def initialize(self):
        self.boot()
        self.ticks = 0
        self.bus.update({0x20100: 0x8E0, 0x20E14: 0, 0x20E08: 0x80000440})
        for stub, name in self.ext.items():
            if name.startswith("_8eb69375"):
                self.handlers[stub] = self.err
            if "getResolutionTimeUnit" in name:
                self.handlers[stub] = lambda: 2
            if "getResolutionValue" in name:
                self.handlers[stub] = lambda: 1
            if "getCounterValue" in name:
                self.handlers[stub] = self.count
            if "tTimerUtility7convert" in name:
                self.handlers[stub] = lambda: self.arg(0)
        self.t = self.m + 0x1A0
        self.s = self.m + 0xFD0
        self.ts = self.g(self.t + 0x258)
        self.hook(8845, lambda: self.log("StopStamp", 0, 0))
        self.hook(8846, lambda: self.log("StartStamp", 0, 0))
        self.hook(8847, lambda: self.log("ConfigStamp", 0, 0))
        self.hook(8849, lambda: 0)
        self.setupcfg = self.m + 0x8D0
        self.b = self.alloc(0x700)
        self.copyfill(self.b, self.setupcfg, 0x5B8)
        self.tcfg = self.b + 0x1B0
        self.cli = self.b + 0x10
        self.bus.update(
            {
                0x21030: 0xD3,
                0x2102C: 0,
                0x20420: 0,
                0x20184: 0,
                0x201A0: 1,
                0x2103C: 0,
                0x21060: 0,
                0x21070: 0,
                0x2108C: 0,
            }
        )

    def defaults(self):
        self.bus.update({0x20E0C: 0x20002C, 0x20104: 0, 0x20134: 0, 0x31004: 0})
        for method in [10760, 8832, 5451, 5445, 8822, 10751, 10753]:
            self.hook(method, lambda: 0)
        self.p(self.m + 0x60, self.evt)  # trigger observer normally provided by kernel
        self.hook(3599, lambda: 0)  # retain the already initialized clock in this trace
        self.hook(7645, lambda: 0)  # skip redundant reconfiguration
        self.hook(6500, lambda: self.copyfill(self.arg(0), self.arg(1), 0x5C0))
        self.p(self.b + 0x5B8, self.alloc(0x100))
        self.p(self.b + 0x4D0, self.cfg)
        self.p(self.b + 0x4D8, self.cfg + 0x74 * 3)
        self.p(self.b + 0x4E0, self.cfg + 0x74 * 3)
        self.p(self.cfg + 0x1C, 1, 4)
        self.p(self.cli + 0xA0, self.g(self.tcfg + 0x18), 4)
        self.p(self.cli + 0xA4, getattr(self,'slot_bytes',16384)//2, 4)
        self.p(self.cli + 0xA8, 2, 4)
        self.p(self.cfg + 0x74 + 0x1C, 1, 4)
        self.p(self.cli + 0xAC, 2, 4)
        self.call(7651, self.m, self.b, self.status)

    def onwrite(self, off, val):
        if off == 0x20E14:
            self.bus[off] = {1: 13, 2: 1, 4: 1}[val]
            if val == 2 and hasattr(self, "t"):
                self.bus[off] = 0
        if off == 0x20100:
            if val & 3 == 1:
                self.bus[off] = 0x10805
            if val & 3 == 2:
                self.bus[off] = 0x10860
            if val & 0x10000:
                self.bus[off] &= 0xFFFEFFFF

    def section(self):
        values = self.ops
        self.ops = []
        return values

    def sample(self, records=1, decimation=1, state=1, points=1024, slot_bytes=16384, intervals=None, factor=1):
        assert slot_bytes in (16384,262144)
        self.slot_bytes=slot_bytes
        assert points in (1024,2048)
        self.initialize()
        self.p(self.tcfg + 0x20, points//2, 4)
        self.p(self.tcfg + 0x24, points//2, 4)
        self.p(self.tcfg + 0x18, records)
        self.p(self.tcfg, decimation, 4)
        assert factor in (1,8,16)
        self.p(self.tcfg+0x70,factor,4)
        if intervals is not None:
            assert len(intervals)==3 and all(0 <= x <= 4112 for x in intervals)
            for offset, value in zip((0x48,0x50,0x110),intervals):
                self.p(self.tcfg+offset, value)
        self.defaults()
        config = self.section()
        self.call(7650, self.m, self.status)
        start = self.section()
        self.bus.update({0x201F8: 0, 0x2109C: points*2 + 64, 0x210A0: 0, 0x210A4: 1, 0x210A8: 0})
        self.hook(8844, lambda: 0)
        a, b = self.alloc(), self.alloc()
        self.call(9946, self.ts, a, b, self.status)
        assert (self.g(a), self.g(b)) == (1, points)
        counts = self.section()
        # On completion k9947 calls k9944 and then waits for state 1.
        # Supply a new idle response only after the completion latch.
        response = iter([state, 1])
        self.bus[0x201A0] = lambda: next(response, 1)
        self.call(9947, self.ts, self.status)
        self.bus[0x201A0] = 1
        status = self.section()
        self.call(1225, self.t, self.status)
        stop = self.section()
        out = self.alloc(8)
        self.call(1177, self.s, 0, 0, 0, out, self.status)
        seek = self.section()
        self.call(1177, self.s, 1, 255, records - 1, out, self.status)
        assert self.g(out, 4) == 126
        seek_last = self.section()
        return dict(
            setup=config,
            arm=start,
            counts=counts,
            state=status,
            stop=stop,
            seek=seek,
            seekLast=seek_last,
        )


def reads(ops):
    return [b for op, a, b in ops if op == "R"]


def writes(ops):
    return [(a, b) for op, a, b in ops if op == "W"]


def verify(records, divisor, state, points=1024, slot_bytes=16384):
    q = Board()
    e = q.sample(records, divisor, state, points, slot_bytes)
    stopped = [(0x20184, 4), (0x20184, 0x24), (0x20184, 4)]
    setup = [
        (a, b)
        for a, b in writes(e["setup"])
        if a
        in {
            0x2104C,
            0x20780,
            0x20184,
            0x2024C,
            0x20424,
            0x20420,
            0x2042C,
            0x20290,
            0x20294,
            0x20298,
            0x2029C,
            0x201CC,
            0x201C8,
            0x201D0,
        }
    ]
    assert setup == [
        (0x2104C, 0x40000000),
        (0x20780, 0x13),
        (0x20184, 0),
        (0x2024C, 0x10),
    ] + stopped + [
        (0x20424, 0),
        (0x20420, 0x30000000 | divisor),
        (0x2042C, 1),
        (0x20290, points//2 * divisor),
        (0x20294, 0),
        (0x20298, (points//2 + 64) * divisor + 1),
        (0x2029C, 0),
        (0x201CC, 0),
        (0x201C8, 0),
        (0x201D0, 0),
    ]
    assert writes(e["arm"]) == [
        (0x21088, 1),
        (0x21088, 2),
        (0x21038, 0),
        (0x21014, slot_bytes),
        (0x21010, slot_bytes * records),
        (0x2102C, 1),
        (0x31054, 1),
        (0x31000, 1),
        (0x2104C, 0x40000000),
    ] + stopped + [
        (0x20420, 0x08000000 | divisor),
        (0x21098, 16),
        (0x202A0, records),
        (0x202A4, 0),
        (0x20184, 1),
        (0x20184, 8),
    ]
    assert reads(e["arm"]) == [0, 0] + [0xD3] * 4 + [0, 0, 1, 0, 0]
    assert e["counts"] == [
        ("W", 0x21098, 1),
        ("R", 0x2109C, points*2 + 64),
        ("R", 0x210A0, 0),
        ("R", 0x210A4, 1),
        ("R", 0x210A8, 0),
    ]
    assert writes(e["state"]) == [(0x20184, 0x28)] + (
        [(0x20184, 0x24), (0x20184, 4)] if state in (1, 10) else [(0x20184, 8)]
    )
    assert writes(e["stop"])[-3:] == stopped
    for k, n, offs in [("seek", 0, 0), ("seekLast", records - 1, 384)]:
        assert writes(e[k]) == [
            (0x2101C, n * slot_bytes),
            (0x21020, (n + 1) * slot_bytes),
            (0x21018, n * slot_bytes + offs),
        ]
        assert reads(e[k]) == [0xD3, 0xD3]
    return dict(
        records=records,
        decimation=divisor,
        points=points,
        slotBytes=slot_bytes,
        fakeState=state,
        filteredTiming=setup,
        arm=e["arm"],
        counts=e["counts"],
        state=e["state"],
        stop=e["stop"],
        seek=e["seek"],
        seekLast=e["seekLast"],
    )


def decode_record(words, unit=2, stride=1, mode=0, tdc=False, index=0, *, capacity=2):
    """NI k8844 normal acquisition format, with or without TDC, one record."""
    from trace_dma import UC_PROT_READ, UC_PROT_WRITE

    # Additional capacities are for the isolated resident-memory trace.
    assert capacity in (1,2,4,8,16,25,32,50,64,101) and 0<=index<capacity
    assert 0<len(words)<=8*capacity
    buffer_bytes=max(0x100,capacity*64)
    slot_bytes=48*capacity
    q = DMA()
    q.u.mem_map(base[13], 0x4000, UC_PROT_READ | UC_PROT_WRITE)
    q.call(117)
    q.hook(677, lambda: len(words))
    t, buf, dest = q.alloc(0x200), q.alloc(buffer_bytes), q.alloc(max(0x100,slot_bytes))
    idx = q.alloc()
    for i, raw in enumerate(words):
        q.p(buf + i * 8, raw)
    q.p(t + 0x58, buf)
    q.p(t + 0x60, buf + buffer_bytes)
    q.p(t + 0xD8, q.alloc())
    q.p(t + 0x80, dest)
    q.p(t + 0x88, dest + slot_bytes)
    q.p(t + 0xF0, int(tdc), 1)
    q.p(t + 0x100, unit, 4)
    q.p(t + 0x104, stride, 4)
    q.p(t + 0x108, mode, 4)
    q.p(idx, index)
    q.call(8844, t, idx, q.status)
    counters = [q.g(t + 0xA0 + 8 * i) for i in range(6)]
    slots = [q.g(dest + 0x30 * index + 8 * i) for i in range(6)]
    rc = q.call(15231, t, idx, q.status)
    return dict(counters=counters, slots=slots, status=rc, ready=rc == 0)

def normal_records():
    # Capture the actual k8847 parameters selected by k7651. k8844
    # scales the stop count in mode zero. k15231 then requires *three*
    # slots, including StartOrAdvTrig. No tags here are hardware data.
    q = Board()
    q.initialize()
    q.p(q.tcfg + 0x18, 1)
    config = []

    def stamp_config():
        timing, layout = q.arg(1), q.arg(2)
        assert timing == q.tcfg and layout == q.cli
        config.extend(q.g(timing + off, 4) for off in (4, 0x18, 0x58, 0x9C))
        config.append(q.g(layout + 0x98, 4))

    q.hook(8847, stamp_config)
    q.defaults()
    assert config == [0, 1, 2, 1, 0]
    q.ops.clear()
    q.call(7650, q.m, q.status)
    start = q.ops.index(("StartStamp", 0, 0))
    assert q.ops[start - 1] == ("StopStamp", 0, 0)
    assert q.ops[start + 1] == ("W", 0x20420, 0x08000001)
    assert q.ops[-2:] == [("W", 0x20184, 1), ("W", 0x20184, 8)]
    cases = []
    for mask in range(1, 16):
        tags = [k for k in range(1, 5) if mask & (1 << (k - 1))]
        items = [(k << 61) + 64 * k for k in tags]
        decoded = decode_record(items, *config[2:])
        assert decoded["ready"] == ({2, 3, 4} <= set(tags))
        assert decoded["slots"][5] == (8192 if 4 in tags else 0)
        cases.append(dict(tags=tags, **decoded))
    return dict(config=config, cases=cases)


def tdc_records():
    """Replay the v30 A payload and every nonempty tag subset in k8844 and k15231."""
    words = (0x4000000156BF1A2C, 0x6000000156BF1C4B, 0xE000000156BF1C4B,
             0xA000156BF1C4E572, 0x8000000000000462)
    cases = []
    for mask in range(1, 32):
        items = [word for i, word in enumerate(words) if mask & (1 << i)]
        decoded = decode_record(items, tdc=True)
        assert decoded["ready"] == (mask == 31)
        cases.append(dict(mask=mask, **decoded))
    assert cases[-1]["counters"] == [0, 1, 1, 1, 1, 1]
    assert cases[-1]["slots"] == [0, 5750332491, 23553361896818, 5750331948,
                                 5750332491, 35904]
    return cases


def segmented_records():
    """Two synthetic records. Late StopCount can follow the next start."""
    tags = [2, 3, 7, 5, 4] * 2
    values = [100,1155,1155,(1158<<12)|20,2146,2410,3465,3465,(3468<<12)|100,2146]
    words = [(k<<61) | v for k,v in zip(tags,values)]
    observations = []
    for interleaved in (False, True):
        if interleaved:
            words[4], words[5] = words[5], words[4]
        for i in (0, 1):
            result = decode_record(words,tdc=True,index=i)
            a,b,c,d,e = values[i*5:i*5+5]
            assert result["ready"] and result["slots"] == [0,c,d,a,b,e*32]
            assert result["counters"][3] == (2 if interleaved else i+1)
            observations.append(dict(interleaved=interleaved,index=i,**result))
    for dropped in range(10):
        assert not decode_record(words[:dropped]+words[dropped+1:],tdc=True,index=1)["ready"]
    return observations


def clock_factors():
    """The timing scale and hardware divisor are independent NI inputs."""
    result=[]
    opts=dict(points=2048,slot_bytes=262144,intervals=(0,0,4112))
    baseline=Board().sample(2,1,10,**opts)
    for n,d in [(8,1),(16,1),(8,125),(16,2)]:
        actual=Board().sample(2,d,10,factor=n,**opts)
        before=(1024*d+n-1)//n
        after=before+1+64*d//n
        values={0x20290:before,0x20298:after,0x20420:d}
        modified=[]
        for phase in actual:
            ref=writes(baseline[phase])
            seq=writes(actual[phase])
            assert len(seq)==len(ref)
            for (a,x),(addr,v) in zip(ref,seq):
                assert a==addr
                if a in values:
                    assert v==(x&~65535|d if a==0x20420 else values[a])
                else:
                    assert v==x
                if x!=v:
                    modified.append([addr,v])
        assert len(modified)==(2 if d==1 else 4)
        result.append(dict(factor=n,divisor=d,preTicks=before,postTicks=after,changes=modified))
    return result


def timing_intervals():
    """Isolate k3606 timing fields using the actual NI setup and arm path."""
    args = (2,1,10,2048,262144)
    reference = Board().sample(*args)
    cases = []
    for intervals, expected in [((1024,2048,3072),(64,128,192)),
                                ((1,17,33),(1,2,3)),
                                ((0,0,4096),(0,0,256)),
                                ((0,0,4112),(0,0,257))]:
        actual = Board().sample(*args,intervals=intervals)
        patch = dict(zip((0x201cc,0x201c8,0x201d0),expected))
        adjusted = dict(reference)
        adjusted['setup'] = [
            (op,addr,patch.get(addr,data) if op=='W' else data)
            for op,addr,data in reference['setup']
        ]
        assert [(a,d) for a,d in writes(actual['setup']) if a in patch] == list(patch.items())
        assert actual == adjusted
        cases.append(dict(timing=intervals, writes=list(patch.items())))
    return cases


def partial_pair():
    """Use the original v33 A words. Leave the missing second stop empty."""
    words=[0x400000015A8C1768,0x600000015A8C1B87,0xE00000015A8C1B87,0xA00015A8C1B89DA5,
           0x400000015A8C1FE1,0x8000000000000862,0x600000015A8C2400,0xE00000015A8C2400,
           0xA00015A8C2403359]
    first,second=[decode_record(words,tdc=True,index=i) for i in (0,1)]
    assert first['ready'] and first['counters']==[0,1,1,2,1,1]
    assert not second['ready'] and second['counters']==[0,2,2,2,2,1]
    q=Board()
    q.initialize()
    q.p(q.tcfg+0x18,2)
    q.p(q.tcfg+0x20,1024,4)
    q.p(q.tcfg+0x24,1024,4)
    q.slot_bytes=262144
    q.defaults()
    q.ops.clear()
    assert q.g(q.m+0x23a8+0x40,4)==0
    q.call(10166,q.m+0x23a8,q.status)
    disabled=q.section()
    assert disabled==[('W',0x31054,1),('W',0x31000,1),('W',0x2104c,0x40000000)]
    q.call(7650,q.m,q.status)
    s=q.ts
    q.bus.update({0x201f8:0xc03,0x2109c:64,0x210a0:0,0x210a4:1,0x210a8:0})
    t=q.g(s+0x18)
    it=iter([10,1])
    q.bus[0x201a0]=lambda:next(it,1)
    q.hook(8844,lambda:0)
    dest=q.alloc(96)
    q.p(t+0x80,dest)
    q.p(t+0x88,dest+96)
    q.p(t+0xf0,1,1)
    q.p(t+0x108,0,4)
    for j,row in enumerate((first,second)):
        for i,v in enumerate(row['slots']):
            q.p(dest+48*j+8*i,v)
    for i,v in enumerate(second['counters']):
        q.p(t+0xa0+8*i,v)
    q.call(9953,s,q.status)
    p=q.alloc()
    q.call(1210,q.t,p,q.status)
    state,n,current=q.g(p,4),q.g(s+0x20),q.g(s+0x28)
    assert (state,n,current)==(3,1,0)
    return dict(disabledP2P=disabled,first=first,second=second,state=state,completed=n,progress=current)


def completion(reference, stop_count):
    """Replay v26A with synthetic metadata, never fabricate a real tag.

    Use direct (k15231) reference/stop slots and leave the timestamp DMA
    routine stubbed. No assertion about physical data availability.
    """
    q = Board()
    q.initialize()
    q.p(q.tcfg + 0x18, 1)
    q.defaults()
    q.call(7650, q.m, q.status)
    s = q.ts
    t = q.g(s + 0x18)
    q.bus.update({0x201F8: 0xC03, 0x2109C: 0, 0x210A0: 0, 0x210A4: 1, 0x210A8: 0})
    replies = iter([10, 1])
    q.bus[0x201A0] = lambda: next(replies, 1)
    q.hook(8844, lambda: 0)
    q.p(t + 0x80, q.alloc(48 * 2))
    q.p(t + 0x88, q.g(t + 0x80) + 96)
    q.p(t + 0x108, 1, 4)
    q.p(t + 0xC0, reference)
    q.p(t + 0xC8, stop_count)
    q.ops.clear()
    q.call(9953, s, q.status)
    p = q.alloc()
    q.call(1210, q.t, p, q.status)
    state, n, current = q.g(p, 4), q.g(s + 32), q.g(s + 40)
    assert (state, n, current) == (
        (10, 1, 0) if reference and stop_count else (3, 0, 0)
    )
    return dict(
        fakeReference=reference,
        fakeStopCount=stop_count,
        reportedState=state,
        records=n,
        currentPoints=current,
    )


def software_events():
    """Exercise three software commands with artificial states.

    Supplied states 2/4/5 are test stimuli, not evidence of their meaning.
    k1203 specifically waits for 5. k9943 must unlock between idle polls.
    """
    q = Board()
    q.initialize()
    q.p(q.tcfg + 0x18, 1)
    assert all(
        [q.g(q.b + 0xC0 + 20 * i + 4 * j, 4) for j in range(5)] == [0, 0, 2, 3, 0]
        for i in range(4)
    )
    # Use the router path for private reference command 3.
    q.p(q.b+0x3c0,0,4)
    q.defaults()
    selectors = [0x20A5C, 0x20A54, 0x20A50, 0x20A58]
    init = [x for x in q.section() if 0x20A00 <= x[1] < 0x20B00]
    assert init == [("W", a, 0x4000) for a in selectors]
    q.call(7650, q.m, q.status)
    q.section()
    events = []
    for i, state in zip((2,1,3), (2,4,5)):
        q.bus[0x201A0] = state
        q.call(9947, q.ts, q.status)
        q.call(7674, q.m, i, q.status)
        observed = q.section()
        assert observed == [
            ("W", 0x20184, 0x28),
            ("R", 0x201A0, state),
            ("W", 0x20184, 8),
            ("W", selectors[i], 0x8000),
            ("W", selectors[i], 0x4000),
        ]
        events.extend(observed)
    replies = iter([10, 10, 1])
    q.bus[0x201A0] = lambda: next(replies, 1)
    q.call(9947, q.ts, q.status)
    stop = q.section()
    assert stop == [
        ("W", 0x20184, 0x28),
        ("R", 0x201A0, 10),
        ("W", 0x20184, 0x24),
        ("R", 0x201A0, 10),
        ("W", 0x20184, 4),
        ("W", 0x20184, 0x24),
        ("R", 0x201A0, 1),
        ("W", 0x20184, 4),
    ]
    return dict(
        init=init, privateCommands=[2,1,3], artificialStates=[2, 4, 5, 10, 10, 1], events=events, stop=stop
    )


def waveform(length):
    q = DMA()
    q.init(0)
    q.p(q.channel + 0x160, length, 4)
    q.invoke(11301)
    q.invoke(11298)
    seq = [
        ("W", 0x24818, 512),
        ("r", 12, 0x50489030),
        ("r", 28, 0x2000),
        ("w", 0x2154, 1),
        ("w", 0x2158, 2),
        ("w", 0x2154, 2),
        ("W", 0x24800, 1),
        ("w8", 0x2148, 0x123410000),
        ("w", 0x2150, 32),
        ("w", 0x2158, 5),
        ("W", 0x24800, 4),
        ("W", 0x24800, 0),
        ("W", 0x24810, length),
        ("W", 0x24800, 0x100),
        ("W", 0x24800, 0),
        ("W", 0x24800, 0x200),
        ("R", 0x24800, 0x400),
        ("R", 0x24800, 0x400),
        ("w", 0x2158, 2),
    ]
    assert seq == q.ops
    return dict(role=0, engine=1, bytes=length, ops=seq)


def fetch(block, seek_status=0xD3, points=1024, records=1, index=0, slot_bytes=16384, busy=(), window=None, acquiring=False, seek_confirm=None, *, columns=4, resident=None, bulk_turn=False, rolling_turn=False):
    """Run actual k734 and k717 against a stub memory/clock service.

    Bridge their input channel calls to NI k682/k683/k681 in an isolated
    DMA emulator. Fake only host resources, transfer count and wait. All
    offsets, the seek and the two controller strobes are emitted by NI.
    """
    from trace_dma import k

    d = DMA()
    d.init(0)

    def mapped():
        assert d.arg(1) == block
        d.p(d.channel + 0x160, block, 4)

    d.handlers[d.syms[k(11284) + ".part.0"]] = mapped
    buf = d.alloc(block)
    for stub, name in d.ext.items():
        if "getPointerEPi" in name or "getPageLockedPointer" in name:
            d.handlers[stub] = lambda: buf
        if "getBlockSize" in name:
            d.handlers[stub] = lambda: block

    d.hook(13088, lambda: 0)
    d.hook(11492, lambda: 0)
    d.hook(1055, lambda: 0)
    c = d.alloc()
    d.call(688, c, d.channel, d.status)
    d.p(c + 0x10, 2, 4)
    b = d.alloc()
    d.p(b, 3, 4)
    assert 0<=index<records
    if resident is None:
        assert records in (1,2,4,8,16)
        if records>2 or (window is not None and records==1):
            assert window is not None and not acquiring and records*slot_bytes==1<<29
    else:
        # The resident-memory experiment supplies an independently calculated
        # slot count. It must match the complete virtual kernel settings image.
        assert window is not None and not acquiring and columns==2
        q=window[0]
        count, words, capacity=resident
        assert capacity in (1<<29,1<<30,1<<31) and slot_bytes==words*2
        assert block<=slot_bytes and slot_bytes%128==0 and records<=count==capacity//slot_bytes
        assert [q.g(q.b+offset,4) for offset in (0xb0,0xb4,0xb8,0xbc)]==[count,words,2,capacity]
        assert q.g(q.tcfg+0x18)==records
    if rolling_turn:
        assert bulk_turn and (points, columns, block) == (1966080, 2, 7864576)
    if bulk_turn:
        assert window is not None and acquiring
        assert (points, columns, block) in ((122880, 2, 491776), (491520, 2, 1966336), (1966080, 2, 7864576))
    if window is None:
        q = Board()
        assert columns==4
        q.sample(records=records, points=points, slot_bytes=slot_bytes)
        position, end, channels_per_group, sample_bytes, requested=0, points, 1, 1, block//2
    else:
        q, position, end=window
        # An aligned two-input fetch uses two 16-bit samples per point.
        # The same payload can be addressed as four raw words per group.
        double_window = (points, columns, block) == (7680, 4, 61696)
        eight = (points, columns, block) == (1966080, 2, 7864576)
        large = eight or (points, columns, block) == (491520, 2, 1966336)
        bulk_window = (points, columns, block) == (122880, 2, 491776) or (large and bulk_turn)
        pair_window = (points, columns, block) == (880000, 4, 7040256)
        completed_bulk = (points, columns, block) == (61440, 4, 491776)
        if (points, columns, block) in ((8192, 4, 65792), (32768, 4, 262400)):
            assert not acquiring and ((records == 1 and index == 0) or
                                      (records == 2 and index in (0, 1)))
            assert records*slot_bytes == 1 << 29
            assert resident is None and not bulk_turn and not rolling_turn
            assert position >= 0 and position % 16 == 0 and position*8 % slot_bytes <= slot_bytes-block
        elif completed_bulk or pair_window:
            assert not pair_window or records == 2
            assert not acquiring and records in (2, 4, 8, 16) and records*slot_bytes == 1 << 29 and resident is None
            assert 0 <= position <= (slot_bytes-block)//8 and position % 16 == 0
        elif double_window or bulk_window:
            assert acquiring and records == 2 and index == 0 and slot_bytes == 1 << 28
            if bulk_turn:
                start = position * 4
                assert bulk_window and resident is None and 0 <= start < (255 if eight else 1018 if large else 1628) * (block-256)
                assert not start % 128 and start % slot_bytes <= slot_bytes - block
                if rolling_turn:
                    # Live restarts its transfer grid at the start of each slot.
                    local = start % slot_bytes
                    assert local == slot_bytes - block or local % (block - 256) == 0
                else:
                    assert not position % points or start % slot_bytes in (0, slot_bytes - block)
            else:
                limit = 407 if bulk_window else 326
                assert resident is None and position % points == 0 and 0 <= position < limit * points
        else:
            assert columns in (2,4) and (points*columns,block) in ((8192,16640),(15360,30976))
        assert resident is not None or records!=2 or slot_bytes in (262144,1048576,16777216,268435456)
        assert q.g(q.s+0xb8,4)==columns and end==position+points
        channels_per_group, sample_bytes, requested=columns, 2, points
    q.ops.clear()
    f = q.alloc(0x180)
    desc = q.alloc()
    time = q.alloc()
    channels = q.alloc()
    ch = q.alloc()

    def vt(obj, table):
        v = q.alloc()
        q.p(obj, v)
        for off, fn in table.items():
            addr = STUB + 0x9200 + (0 if obj == time else 0x200) + off
            q.p(v + off, addr)
            q.handlers[addr] = fn

    def running_status():
        q.p(q.arg(1),5,4)
        q.p(q.arg(2),0,4)

    def progress():
        for j,val in enumerate([1,end,0,position,0,0]):
            q.p(q.arg(5+j),val)

    vt(time, {0x20: lambda: records, 0x88: lambda: q.p(q.arg(2), end),
              **({0x48:running_status,0x58:progress} if acquiring else {})})

    def poll():
        q.p(q.arg(1), requested)
        q.p(q.arg(2), 0)
        return 1

    vt(
        ch,
        {
            0x48: poll,
            0x80: lambda: 0,
            0x30: lambda: bridge(0x30, 683),
            0x38: lambda: bridge(0x38, 681),
        },
    )
    q.p(channels, ch)
    q.p(f + 0x28, channels)
    q.p(f + 0x38, time)
    q.p(f + 0x40, q.s)
    q.p(f + 0xD8, 1, 4)
    q.p(desc + 4, requested, 4)
    q.p(desc + 8, sample_bytes, 4)
    q.p(desc + 12, channels_per_group, 4)
    q.p(desc + 0x18, index)
    q.p(desc + 0x20, 1, 4)
    q.p(desc + 0x40, 5 if acquiring else 10, 4)
    q.p(desc + 0x44, 0 if acquiring else records - 1)  # last available record, zero-based
    q.p(desc + 0x50, end)
    q.p(desc + 0x60, position)
    q.p(desc + 0x88, 1, 4)

    def bridge(slot, num):
        assert d.g(d.g(c) + slot) == d.syms[k(num)]
        if num == 682:
            assert not q.arg(1) and q.arg(2) == requested
            d.call(682, c, 2, channels_per_group, b, 2, d.status)
        else:
            d.call(num, c, d.status)
        q.ops.extend(d.ops)
        d.ops.clear()

    # k1186 requests FIELD 3. k4241's field numbering is one-based.
    # 0xc7 is the v35 second-slot observation. Supply subsequent samples
    # so that the NI code must wait on bit 2 and read twice after it clears.
    assert all(s & 4 for s in busy) and not seek_status & 4
    if seek_confirm is None:
        seek_confirm = seek_status
    assert not seek_confirm & 4
    readouts=iter((*busy,seek_status,seek_confirm))
    q.bus[0x21030] = lambda: next(readouts)
    q.hook(730, lambda: bridge(0x20, 682))
    q.call(734, f, desc, q.dummy, q.status)
    q.p(f + 0x100, q.alloc())
    q.p(f + 0xE8, q.evt)
    q.call(717, f, 0, q.alloc(), q.alloc(), q.status)
    seq = waveform(block)["ops"]
    expected = (
        seq[:7]
        + [
            ("W", 0x24800, 0x200),
            ("R", 0x24800, 0x400),
            ("R", 0x24800, 0x400),
            ("W", 0x2101C, index * slot_bytes),
            ("W", 0x21020, (index + 1) * slot_bytes),
            ("W", 0x21018, index * slot_bytes + (position * channels_per_group * sample_bytes // 128 * 128) % slot_bytes),
            *(("R", 0x21030, s) for s in busy),
            ("R", 0x21030, seek_status),
            ("R", 0x21030, seek_confirm),
        ]
        + seq[7:14]
        + [("W", 0x21088, 0x10)]
        + seq[14:]
        + [("W", 0x21088, 0x20)]
    )
    assert q.ops == expected, q.ops
    return dict(block=block, points=points, records=records, index=index, slotBytes=slot_bytes, seekStatus=seek_status, ops=q.ops)


def reject_oversize():
    import contextlib
    import io

    # trace_dma prints the call stack on exceptions. Keep the JSON stream clean.
    diagnostic = io.StringIO()
    try:
        with contextlib.redirect_stdout(diagnostic):
            fetch(4096, points=1024)
    except RuntimeError as error:
        assert 'NI status fffc8224 ' in str(error) and 'line=238' in str(error)
        assert 'nihsdrk0001175' in diagnostic.getvalue()
        return dict(points=1024, block=4096, status='0xfffc8224')
    raise AssertionError('NI accepted an oversized read')


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2:
        sys.exit("Usage: python3 tools/trace_capture.py build/ni-linux (without -O)")
    print(
        json.dumps(
            dict(
                virtual=True,
                software=software_events(),
                normalRecords=normal_records(),
                tdcRecords=tdc_records(),
                segmentedRecords=segmented_records(),
                partialPair=partial_pair(),
                secondSeek=[fetch(4096,s,2048,2,1,262144,busy=busy) for busy in
                            ((0xc7,),(0xc7,0xc7,0x17)) for s in (0x13,0xd3)],
                timingIntervals=timing_intervals(),
                clockFactors=clock_factors(),
                segmentedFetch=[fetch(4096,state,2048,2,index,size) for size in (16384,262144)
                                for state in (0xD3,0x13) for index in (0,1)],
                completion=[completion(a, b) for a in (0, 1) for b in (0, 1)],
                rejected=reject_oversize(),
                fetch=[fetch(n, state, max(n//2,1024)) for state in (0xD3, 0x13) for n in (1024, 2048, 4096)],
                captures=[verify(1, 1, 1), verify(1, 1, 10, 2048), verify(2, 1, 10, 2048), verify(2, 1, 10, 2048, 262144), verify(2, 125, 10, 2048), verify(4, 125, 7), verify(8, 1, 10)],
                waveform=[waveform(n) for n in (1024, 4096, 16384, 16640)],
            ),
            indent=2,
        )
    )
