"""Verify the pinned Topaz local thermometer on an isolated virtual bus.

The mock returns explicitly supplied raw bytes. No package is loaded as a
driver. This trace does not access a card, configure a sensor, or set limits.
"""
from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
import sys

from trace_dma import DMA, k, base

ADDRESS = 0x20ff0
BUSY = 1 << 30
LOCAL_READ = 0x012a0000


class VirtualTemperature(DMA):
    def __init__(self):
        super().__init__()
        regs = self.alloc(0x2100)
        self.p(regs+0x1e90, self.io)
        self.p(regs+0x1ea0, 14, 4)
        table = self.alloc()
        self.p(regs+0x1488, table)
        self.p(table+0x18, self.syms[k(3839)])
        self.p(regs+0x1498, regs)
        adapter = self.alloc()
        lm83 = self.alloc()
        self.sensor = self.alloc()
        self.call(9440, adapter, regs, self.status)
        self.call(11002, lm83, adapter, self.status)
        self.p(self.sensor+0x18, lm83)
        self.p(self.sensor, self.syms[k(17455)]+0x18)
        # Confirm the virtual dispatch on both sides of the LM83 helper.
        topaz = self.g(self.sensor)
        assert self.g(topaz+0x10) == self.syms["_ZNK10nNIHSDR10023tTopazTemperatureSensor8getClassERi"]
        assert self.g(topaz+0x48) == self.syms[k(9448)]
        assert self.g(self.g(adapter)+0x10) == self.syms[k(9438)]
        assert self.g(lm83+8) == adapter
        assert self.g(base[6]+0x60748, 1) == 0  # LM83 register 00, local channel

    def counter(self):
        # Synthetic time only. Model multiple polls within one timer tick.
        self.count += 1
        return self.count//16

    def read(self):
        if self.arg(2) != ADDRESS:
            return super().read()
        assert self.arg(0) == self.io and self.arg(1) == 14
        value = self.words.pop(0)
        self.log("R", ADDRESS, value)
        return value

    def write(self):
        if self.arg(2) != ADDRESS:
            return super().write()
        assert self.arg(0) == self.io and self.arg(1) == 14
        assert self.arg(3) == self.command
        self.log("W", ADDRESS, self.arg(3))

    def measure(self, raw, before=0, after=0, echo=0, initial=0):
        self.command = LOCAL_READ | initial
        self.ops.clear()
        self.words = [BUSY]*before + [initial] + [BUSY]*after + [raw|echo, raw|echo]
        result = self.call(9448, self.sensor, self.status)
        ref = [("R", ADDRESS, BUSY)]*before + [("R", ADDRESS, initial), ("W", ADDRESS, self.command)]
        ref += [("R", ADDRESS, BUSY)]*after + [("R", ADDRESS, raw|echo)]*2
        assert self.ops == ref and not self.words and result == raw*4
        return self.ops


def verify():
    with redirect_stdout(StringIO()):
        b = VirtualTemperature()
        for code in range(256):
            b.measure(code)
        for initial in (0x812a0000, 0x812a0025, 0x012a0025, 0x25):
            for echo in (LOCAL_READ, 0x812a0000):
                b.measure(39, after=1, echo=echo, initial=initial)
        trials = 0
        for echo in (0, LOCAL_READ):
            for before in (0, 1, 3):
                for after in (0, 1, 2, 8):
                    b.measure(38, before, after, echo)
                    trials += 1
    return dict(hardwareAccess=False, localRegister=0, virtualBytes=256,
                busyAndEchoCases=trials, exampleCelsius=38, driverUnits=152,
                operations=b.measure(38, 1, 2))


if __name__ == "__main__":
    if not __debug__ or len(sys.argv) != 2 or not Path(sys.argv[1]).is_dir():
        raise SystemExit("usage: python3 -B tools/trace_temperature.py NI_LINUX_DIRECTORY")
    print(json.dumps(verify(), indent=2))
