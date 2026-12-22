"""Topaz dual input mode on an isolated NI-SCOPE 26.8 virtual bus.

Exercise the actual x86-64 two-channel decimation table and the driver
alignment routines. No driver is installed or called by this script. A
selected mode does not establish the analog sample order or calibration.
"""
import hashlib
import json
from pathlib import Path
import struct
import sys

from unicorn import Uc, UC_ARCH_X86, UC_MODE_64, UC_PROT_READ, UC_PROT_EXEC, UC_PROT_WRITE
from trace_dma import args, rip, rsp, rax
from trace_capture import Board


def modes(root):
    lib = Path(root) / "files/usr/lib/x86_64-linux-gnu/libnihsdeu.so.26.8.0"
    data = lib.read_bytes()
    if hashlib.sha256(data).hexdigest() != "7b3aedbd3e28db8169d431a758f44171cab8c9de88fbec9830f50d7904e6fa00":
        raise ValueError("NI-SCOPE 26.8 expert mismatch")
    u = Uc(UC_ARCH_X86, UC_MODE_64)
    rw = UC_PROT_READ | UC_PROT_WRITE
    rx = UC_PROT_READ | UC_PROT_EXEC
    for page in (0x151000, 0x33c000, 0x36d000):
        u.mem_map(page, 4096, rx)
        u.mem_write(page, data[page:page + 4096])
    u.mem_map(0x4a9000, 4096, rw)
    u.mem_write(0x4a9000, data[0x4a9000:0x4aa000])
    u.mem_map(0x500000, 0x4000, rw)
    u.mem_map(0x600000, 4096, rx)
    # A read-only channel-enabled property. The pointed-to member is
    # the only data supplied to the expert when it builds the mask.
    u.mem_write(0x600000, b"\x48\x8d\x47\x08\xc3")  # lea 8(%rdi), %rax; ret
    stack, end = 0x503008, 0x600080
    table, status, channels, vec, vtable = 0x500000, 0x500100, 0x500200, 0x500300, 0x500400

    def save(p, *items):
        u.mem_write(p, struct.pack("<%dQ" % len(items), *items))

    def run(start, stop, *items):
        save(stack, end)
        u.reg_write(rsp, stack)
        for r, a in zip(args, items):
            u.reg_write(r, a)
        u.emu_start(start, stop, count=2000, timeout=100000)
        assert u.reg_read(rip) == stop
        assert not any(u.mem_read(status + 8, 4))
        return u.reg_read(rax)

    # Static initializer writes the 11 nonempty channel masks. Inspect the
    # expert output immediately before destruction of the local table.
    run(0x151a30, 0x151a9e)
    run(0x33c060, 0x33c0b4, 0, 2, table, status)
    assert struct.unpack("<QQ", u.mem_read(table+8,16)) == (0x4a9ca0,14)
    save(vtable + 0x20, 0x600000)
    save(channels, vec, vec + 16, vec + 16)
    save(vec, vec + 32, vec + 48)
    output = {}
    for mask in (1, 2, 3):
        save(vec+32, vtable, mask & 1, vtable, mask >> 1)
        for factor in (1, 2):
            p = run(0x36d690, end, table, factor, channels, status)
            assert p in range(0x4a9ca0, 0x4a9d80, 16)
            row = struct.unpack("<4I", u.mem_read(p,16))
            assert row == (factor, mask, (0 if factor == 1 else 4), (1,65,9)[mask-1])
            output[f"{mask}/{factor}"] = row
    return output


def alignment(mode):
    """Model the detected 0x41c with the two-input defaults and no trim.

    Only compare the prefix through the first normal-mode command. The
    subsequent per-core calibration transactions rely on synthetic readback
    and are intentionally not replayed on a card.
    """
    assert mode in (0, 4)
    q = Board()
    q.setup_board()
    q.call(7628, q.m, q.status)
    q.bus.update({0x20e5c:0x41c, 0x20108:0})
    adc = q.m + 0x710
    shadow = q.g(adc + 0x10)
    assert q.g(shadow + 0x28,2) == 0x100
    cfg = q.alloc(0x700)
    q.copyfill(cfg,q.m+0x8d0,0x5b8)
    q.p(cfg+0x6c, mode, 4)
    q.ops.clear()
    q.call(11778,adc,cfg+0x4f0,cfg+0x10,0,q.m+0xf6c,q.status)
    writes = [(a,v) for op,a,v in q.ops if op=="W"]
    assert q.g(shadow+0x28,2) == (0x180 | mode)
    prefix = writes[:writes.index((0x20e5c,0x810180|mode))+2]

    def command(value):
        return [(0x20e5c,value), (0x20e54,0x2021710)]

    expected = command(0x810100|mode) + [(0x20100,2)]
    expected += command(0x850001) + command(0x811180|mode)
    expected += [(0x20e5c,0), (0x20e54,0x2020f10), (0x20e54,0x2031710)]
    expected += [(0x20100,1), (0x20100,2)] * 100
    expected += [(0x20100,1), (0x20104,0x28040028), (0x20134,0x6801e848),
                 (0x20100,2), (0x20100,128), (0x20100,256), (0x20100,65536),
                 (0x20e28,1), (0x20e28,0x101)]
    expected += command(0x811180|mode) + command(0x810180|mode)
    assert prefix == expected, [(i,a,b) for i,(a,b) in enumerate(zip(prefix,expected)) if a!=b][:8]
    return prefix


def verify(root):
    if not __debug__:
        raise ValueError("run without -O")
    rows = modes(root)
    single = alignment(rows['3/1'][2])
    paired = alignment(rows['3/2'][2])
    assert len(single) == len(paired)
    assert [reg for reg,_ in single] == [reg for reg,_ in paired]
    changes = [(i,hex(a),hex(b)) for i,((_,a),(_,b)) in enumerate(zip(single,paired)) if a!=b]
    assert len(changes)==4 and all(int(a,16)^int(b,16)==4 for _,a,b in changes)
    return dict(table=rows,alignmentWrites=len(paired),changes=changes,
                sequence=[[hex(a),hex(b)] for a,b in paired])


if __name__=="__main__":
    print(json.dumps(verify(sys.argv[1]),indent=2))
