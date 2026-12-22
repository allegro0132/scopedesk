"""Compare two independent virtual DMA runs and their complete ADC payloads."""
from hashlib import sha256
from io import BytesIO
from pathlib import Path
import struct
import json
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from tools.verify_buffer_pages import read_buffer, PAIR_BYTES, PAIR_PAGES, PAIR_SIZE, LAST_BUFFER_API
from tools.verify_full_analog import geometry, FRAME, PAGE, SHORT, PRE, TOTAL, WORDS


def positions(receipt):
    def counter(i, t):
        assert receipt[i] >> 61 == t
        return receipt[i] & ((1 << 61)-1)
    slots = []
    for i in (48, 52):
        start, ref = counter(i, 2), counter(i+1, 3)
        assert ref == counter(i+2, 7) and ref-start >= 160000
        slots.append(((8*(ref-start)-PRE)*8, counter(i+3, 4)*64))
    return slots


def verify_old(file, raw, slots, sections):
    count = 0
    for slot, (first, written) in enumerate(slots):
        base = first//128*128
        retained = bytearray()
        # Rebuild the measured extent from the independent, variable-size
        # frames, including both endpoints excluded from the final ADC data.
        start = slot*(PAIR_BYTES//2)+448
        witness = raw[start:start+SHORT]
        full = bytearray()
        for i, seam in enumerate((0, 256, 896)):
            pos = start+SHORT+i*(448+PAIR_SIZE)+448
            part = raw[pos:pos+PAIR_SIZE]
            assert len(part) == PAIR_SIZE and (not seam or full[-seam:] == part[:seam])
            full.extend(part[seam:])
        assert len(full) == TOTAL+128
        for i in range(53):
            page = file.read(PAGE)
            assert len(page) == PAGE and WORDS.unpack_from(page)[3] == 13
            for j in range(13):
                local = i*13+j
                logical, size, skip, keep, reads = geometry(first, written, local)
                assert reads == [(logical, 0, size)]
                at = 128 + j*FRAME
                header = struct.unpack_from("<8Q", page, at)
                assert header[0] >> 32 == 0x5160f107 and header[4] == logical
                assert header[5] == (size << 32) | logical and header[6] == (keep << 32) | skip
                old = page[at+320:at+320+size]
                # Some of the old frames cross a seam in the new layout.
                offset = logical-base
                assert (full[offset:offset+size] if local else witness) == old
                count += size
                if local:
                    retained += old[skip:skip+keep]
        assert retained == sections[slot] and len(retained) == TOTAL
    return count


def tamper(raw, args):
    n = 0
    head = 448+SHORT
    middle = head+448+PAIR_SIZE
    last = middle+448+PAIR_SIZE
    # Publication, address, length, reserved, slot, sequence, incomplete
    # transfer, master status, invalid alignment, ordinary and final seams.
    for offset, bits in [(0, 1), (8, 1), (16, 1), (24, 1), (32, 1), (40, 1), (48, 1), (56, 1), (64, 1),
                         (72, 1), (80, 1), (88, 1), (96, 1), (104, 1), (112, 1), (120, 1),
                         *[(128+i*8, 1) for i in range(8)], (192, 1), (192+28, 1), (320, 1),
                         (head+320+48+1, 0x80), (448, 1), (448, 64), (head-2, 1), (middle+448, 64),
                         (head+448+PAIR_SIZE-2, 1), (last+448+894, 64), (PAIR_BYTES//2+128+56, 1),
                         (PAIR_BYTES-448-PAIR_SIZE+72, 1), (PAIR_BYTES-2, 1), (head+440, 1),
                         (head+444, 1), (head+168, 128), (head+172, 1), (middle+448+254, 64)]:
        raw[offset] ^= bits
        try:
            read_buffer(BytesIO(raw), *args)
        except ValueError:
            n += 1
        else:
            raise AssertionError(("undetected", offset))
        finally:
            raw[offset] ^= bits
    try:
        read_buffer(BytesIO(raw[:-1]), *args)
    except ValueError:
        return n+1
    raise AssertionError("truncated last page")


def replay_planner(executable, receipt, sections, source):
    """Reconstruct only each measured byte interval, preserving end padding.
    The mock C++ bus cannot read zero-filled holes or a second copy of a seam.
    """
    assert executable.is_file() and len(source) in (88*PAGE, 106*PAGE, PAIR_BYTES)
    compact = len(source) == PAIR_BYTES
    count = 4 if compact else 44 if len(source) == 88*PAGE else 689
    packet = bytearray(struct.pack("<8Q", *receipt[48:56]))
    slots = positions(receipt)
    for slot, (first, written) in enumerate(slots):
        base = first//128*128
        flat = bytearray()
        witness = None
        for local in range(count):
            if count == 689:
                logical, size, skip, keep, reads = geometry(first, written, local)
                assert reads == [(logical, 0, size)]
                pos = (slot*53+local//13)*PAGE+128+(local % 13)*FRAME
            else:
                block = 7040000 if compact else 491520
                tail = TOTAL+128-block-256
                logical = base+min((local-1)*block, tail) if local else base+(PRE-1024)*8
                size = block+256 if local else SHORT
                skip = first-base if local < 2 else 0
                end = first+TOTAL if local == count-1 else base+min(local*block, tail)
                keep = end-logical-skip if local else SHORT-256
                if compact:
                    pos = slot*(PAIR_BYTES//2)+128+(448+SHORT+(local-1)*(448+PAIR_SIZE) if local else 0)
                else:
                    pos = (slot*44+local)*PAGE+128
            header = struct.unpack_from("<8Q", source, pos)
            assert header[4:7] == (logical, size << 32 | logical, keep << 32 | skip)
            chunk = source[pos+320:pos+320+size]
            if not local:
                witness = logical-base, chunk
            else:
                overlap = len(flat)-(logical-base)
                assert 0 <= overlap < size
                if overlap:
                    assert flat[-overlap:] == chunk[:overlap]
                flat.extend(chunk[overlap:])
        assert len(flat) == TOTAL+128
        at, data = witness
        assert flat[at:at+len(data)] == data
        assert flat[first-base:first-base+TOTAL] == sections[slot]
        packet.extend(struct.pack("<Q", base))
        packet.extend(flat)
    result = subprocess.run([str(executable)], input=packet, stdout=subprocess.PIPE, check=True)
    assert len(result.stdout) == 2*TOTAL
    for i, s in enumerate(sections):
        assert result.stdout[i*TOTAL:(i+1)*TOTAL] == s
    return sha256(result.stdout).hexdigest()


def replay_record(executable, file):
    """Read-only replay of a previous unsplit two-segment .pxmanual file.
    Preserve the original receipt including the actual input filter setting.
    """
    from tools.verify_manual import read_file, centered_header
    from tools.verify_full_analog import HEADER
    raw = file.read(HEADER+106*PAGE+1)
    assert len(raw) in (HEADER+106*PAGE, HEADER+88*PAGE, HEADER+PAIR_BYTES)
    sections, context = [], {}
    meta = read_file(BytesIO(raw), retain=sections, context=context)
    assert meta["summary"]["physicalReads"] in (8, 88, 1378) and len(sections) == 2
    receipt = centered_header(BytesIO(raw), b"SD200M01")[-1]
    assert len(receipt) == 64
    digest = replay_planner(executable, receipt, sections, memoryview(raw)[HEADER:])
    return dict(card=context["name"], version=context["version"], source=context["origin"],
                band=meta["receipt"]["bandMHz"], reads=meta["summary"]["physicalReads"], bytes=2*TOTAL, sha256=digest)


def run(executable, replay=None):
    def process(mode):
        return subprocess.Popen([str(executable), "-", mode], stdout=subprocess.PIPE)
    digest, faults, checked = sha256(), 0, 0
    with process("--tones") as old, process("--bulk-tones") as new:
        a, b = old.stdout, new.stdout
        assert a.read(28928) == b.read(28928)
        for mask in (3, 1):
            assert a.read(2816) == b.read(2816)
            receipt = struct.unpack("<64Q", b.read(512))
            assert receipt == struct.unpack("<64Q", a.read(512))
            assert (receipt[2] & 0xffffffff) == (mask << 26 | 0x83e8)
            slots = positions(receipt)
            args = receipt[0] & 0xffffffff, receipt[1], slots, (0, 0, 0)
            assert args[0] == LAST_BUFFER_API, "update both Buffer decoders with the current API"
            for unknown in (0x51600114, LAST_BUFFER_API + 1, float(LAST_BUFFER_API)):
                try:
                    read_buffer(BytesIO(), unknown, *args[1:])
                except ValueError as exc:
                    assert str(exc) == "Buffer input"
                else:
                    raise AssertionError("unknown Buffer API")
            raw = bytearray(b.read(PAIR_BYTES))
            summary, sections, times = read_buffer(BytesIO(raw), *args)
            assert summary["physicalReads"] == len(times) == PAIR_PAGES == 8 and summary["seams"] == 4
            assert summary["retainedBytes"] == 2*TOTAL
            if replay is not None:
                legacy = a.read(106*PAGE)
                replay_planner(replay, receipt, sections, legacy)
                checked += verify_old(BytesIO(legacy), raw, slots, sections)
            else:
                checked += verify_old(a, raw, slots, sections)
            for samples in sections:
                digest.update(samples)
            faults += tamper(raw, args)
        assert not a.read(1) and not b.read(1)
    assert old.returncode == new.returncode == 0
    print(f"Buffer 4 slots, {checked} old DMA bytes, {TOTAL*2} codes, {faults} corruptions rejected")
    print("Retained SHA256:", digest.hexdigest())


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("run with assertions enabled")
    if len(sys.argv) >= 4 and sys.argv[1] == "--replay-legacy":
        replay = Path(sys.argv[2]).resolve(strict=True)
        for arg in sys.argv[3:]:
            path = Path(arg)
            if not path.is_file() or path.is_symlink() or path.suffix != ".pxmanual":
                raise SystemExit("expected a regular .pxmanual file")
            with path.open("rb") as f:
                print(json.dumps(replay_record(replay, f), sort_keys=True))
    elif len(sys.argv) in (2, 3) and sys.argv[1] != "--replay-legacy":
        run(*(Path(p).resolve(strict=True) for p in sys.argv[1:]))
    else:
        raise SystemExit("usage: verify_buffer_windows.py MANUAL_WIRE [BUFFER_REPLAY]\n"
                         "       verify_buffer_windows.py --replay-legacy BUFFER_REPLAY RECORD.pxmanual ...")
