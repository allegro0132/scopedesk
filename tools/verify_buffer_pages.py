"""Decode completed Buffer pages, including the compact slot boundaries.

The acquisition receipt and session provenance are checked by verify_manual.
This decoder independently derives all seeks from the completed slot timing.
It does not assign the sixteen old DMA receipts to a single larger transfer.
"""
from hashlib import sha256
import struct

if __package__:
    from .verify_full_analog import BUS, WORDS, PAGE, PRE, SHORT, SLOT, TOTAL
    from .verify_ring import ALIGN, link, wave_at
    from .verify_session import require
else:
    from verify_full_analog import BUS, WORDS, PAGE, PRE, SHORT, SLOT, TOTAL
    from verify_ring import ALIGN, link, wave_at
    from verify_session import require


BLOCK = 491520
SIZE = BLOCK + 256
WINDOWS = 43
PER_SLOT = WINDOWS + 1
PAGES = 2*PER_SLOT
LAST = TOTAL + 128 - SIZE
MARKER = 0x5160bc02
PAIR_MARKER = 0x5160bc03
PAIR_API = 0x5160011b  # first compact two-record transfer
LAST_BUFFER_API = 0x5160012b
PAIR_SIZE = 7040256
PAIR_PAGES = 8
PAIR_BYTES = 2*(SHORT + 3*PAIR_SIZE + 4*448)


def selected(version, key, depth):
    return (key & ~(3 << 26) == 0x83e8 and
            (version >= 282 and depth == 2 or version >= 284 and depth in (4, 8, 16)))


def pages(depth, version):
    if depth == 2:
        return PAIR_PAGES if version >= 288 else PAGES
    return SEGMENT_PAGES*depth


def frames(depth, version):
    return pages(depth, version) if depth == 2 else SEGMENT_FRAMES*depth


def counts(depth, transfers, version):
    return transfers == pages(depth, version) if depth == 2 else SEGMENT_FRAMES*depth <= transfers <= (SEGMENT_FRAMES+3)*depth


def body_bytes(page_count):
    # Other formats have at least 53 pages. Header and ADC checks remain
    # necessary even if the size is an exact match.
    return PAIR_BYTES if page_count == PAIR_PAGES else page_count*PAGE


def read_buffer(file, api, rid, slots, tail):
    """Return verified summary, retained raw bytes and measured driver times."""
    if len(slots) in (4, 8, 16):
        return read_segments(file, api, rid, slots, tail)
    require(len(slots) == 2 and rid > 0 and type(api) is int and 0x51600115 <= api <= LAST_BUFFER_API, "Buffer input")
    if any(tail):
        token, previous, receiver = tail
        require(2 <= token & 0xffffffff <= 4 and selected(api - 0x51600000 + 5, token >> 32, 2)
                and 160000 < previous < 1 << 61 and receiver in (0x3c076, 0x20003c076), "Buffer repeat")
    pair = api >= PAIR_API
    marker = api | (PAIR_MARKER if pair else MARKER) << 32
    per_slot, size_full, final = (4, PAIR_SIZE, 896) if pair else (PER_SLOT, SIZE, 16256)
    offsets = [0, 7040000, TOTAL+128-PAIR_SIZE] if pair else [min(i*BLOCK, LAST) for i in range(WINDOWS)]
    require(offsets[-1]+size_full == TOTAL+128 and
            [a+size_full-b for a, b in zip(offsets, offsets[1:])] == [256]*(per_slot-3)+[final],
            "Buffer geometry")
    body = sha256()
    retained = total = peak = 0
    transfers, sections = [], []
    for index, (first, written) in enumerate(slots):
        base = first//128*128
        anchor = base + (PRE-1024)*8
        require(0 <= first and first%64 == 0 and written%64 == 0 and
                base+TOTAL+128 <= written <= SLOT, "uncontained Buffer slot")
        samples = bytearray()
        prior = witness = None
        for local in range(per_slot):
            seq = index*per_slot + local + 1
            offset = anchor if not local else base + offsets[local-1]
            size = SHORT if not local else size_full
            skip = first-base if local <= 1 else 0
            end = base + offsets[local] if local < per_slot-1 else first + TOTAL
            keep = end-offset-skip if local else SHORT-256
            require(offset%128 == 0 and offset+size <= written and 0 < keep <= size-skip, "Buffer bounds")
            length = 448+size if pair else PAGE
            raw = file.read(length)
            require(len(raw) == length, "truncated Buffer page")
            body.update(raw)
            header = struct.unpack_from("<8Q", raw, 128)
            require(header == (marker, rid, seq | (seq-1) << 32, 1 << 32, offset, offset | size << 32,
                               skip | keep << 32, index | (seq-1) << 32), "Buffer read address")
            bus = BUS.unpack_from(raw, 192)
            master = link(bus[:32], "Buffer", size=size, pair_buffer=pair and local != 0)
            wave_at(bus[:32], bus[32:], 1 | index << 8 | offset//128 << 9, "Buffer",
                    size=size, completed_buffer=local != 0)
            require(0 < master <= bus[6], "Buffer link duration")
            transfers.append((size, bus[6], master))
            total += master
            peak = max(peak, master)
            data = raw[448:448+size]
            require(not raw[448+size:].strip(b"\0") and data != data[:2]*(size//2) and
                    not data[::2].translate(ALIGN).strip(b"\0"), "Buffer data or unused page bytes")
            if not local:
                witness = data
            else:
                if prior is not None:
                    overlap = final if local == per_slot-1 else 256
                    require(prior[-overlap:] == data[:overlap], "Buffer overlap")
                prior = data
                require(offset+skip == first+len(samples), "Buffer gap")
                samples += data[skip:skip+keep]
                retained += keep
            require(WORDS.unpack_from(raw) == (marker, rid, seq, 1, seq, seq, retained, peak, total,
                    int(seq == per_slot*2), 2, 0, 0, *tail), "Buffer page receipt")
        at = anchor-first
        require(len(samples) == TOTAL and samples[at:at+SHORT] == witness, "Buffer witness")
        sections.append(bytes(samples))
    summary = dict(pages=per_slot*2, physicalReads=per_slot*2, splitWindows=0, seams=2*(per_slot-2), anchors=2,
                   retainedBytes=retained, longestMasterUS=peak, totalMasterUS=total, deltas=[],
                   dataSHA256=[sha256(s).hexdigest() for s in sections], bodySHA256=body.hexdigest())
    return summary, sections, transfers


# Completed 4/8/16-slot records. Derive the group by inspecting all 43
# candidate windows, independently of the driver's integer shortcut.
SEGMENT_MARKER = 0x5160bc20
SEGMENT_PAGES = 45
SEGMENT_FRAMES = 60
NARROW = 30976
STEP = NARROW - 256


def segment_pages(first, written, span):
    base = first//128*128
    require(span in (1 << 25, 1 << 26, 1 << 27) and first >= 0 and first % 64 == 0 and
            written % 64 == 0 and base+TOTAL+128 <= written <= base+span, "segment extent")
    wide = [min(i*BLOCK, LAST) for i in range(WINDOWS)]
    crossed = [i for i, pos in enumerate(wide) if (base+pos) % span + SIZE > span]
    require(len(crossed) <= 2, "too many wrapped groups")
    replace = 0 if 0 in crossed else crossed[-1] if crossed else WINDOWS-1
    # Use 17 consecutive legacy windows. One 30 KiB step overlaps
    # a neighbor rather than allowing a 480 KiB transfer to wrap.
    if replace >= 2:
        wide[replace-1] -= STEP
    else:
        wide[replace+1] += STEP
    left = max(16*replace - int(replace >= 2), 0)
    short = [(min(i*STEP, TOTAL+128-NARROW), NARROW) for i in range(left, left+17)]
    windows = [(pos, SIZE) for pos in wide]
    windows[replace:replace+1] = short
    pages = [1] + [1]*replace + [8, 9] + [1]*(WINDOWS-replace-1)
    windows.insert(0, ((PRE-1024)*8, SHORT))
    require(len(windows) == SEGMENT_FRAMES == sum(pages) and len(pages) == SEGMENT_PAGES, "group counts")
    number = 0
    for count in pages:
        requests = []
        for _ in range(count):
            pos, size = windows[number]
            skip = first-base if number <= 1 else 0
            logical = base+pos
            if not number:
                keep = SHORT-256
            elif number+1 == len(windows):
                keep = first+TOTAL-logical
            else:
                keep = windows[number+1][0]-pos-skip
                require(256 <= size-skip-keep <= NARROW, "group overlap")
            require(logical%128 == 0 and 0 < keep <= size-skip, "group trim")
            seek = logical % span
            excess = seek+size-span
            if excess > 0:
                require(size != SIZE, "wrapped large DMA")
                reads = [(span-size, excess, size-excess), (0, 0, excess)]
            else:
                reads = [(seek, 0, size)]
            origin = logical
            for addr, discarded, valid in reads:
                require(addr%128 == 0 and 0 <= addr <= span-size and 0 < valid <= size-discarded and
                        (origin-discarded)%span == addr and max(0, written-span) <= origin-discarded <= written-size,
                        "segment source coverage")
                origin += valid
            requests.append((logical, size, skip, keep, reads))
            number += 1
        yield requests


def read_segments(file, api, rid, slots, tail):
    version = api - 0x51600000 + 5
    count = len(slots)
    require(count in (4, 8, 16) and type(api) is int and 0x51600117 <= api <= LAST_BUFFER_API and rid > 0 and tuple(tail) == (0, 0, 0),
            "multi-slot Buffer context")
    frame = 320+NARROW
    span, shift = 2*SLOT//count, 8+count.bit_length()-1
    marker = SEGMENT_MARKER << 32 | api
    body = sha256()
    transfers, sections = [], []
    physical = logical = retained = splits = seams = peak = total = seq = 0
    for index, (first, written) in enumerate(slots):
        samples = bytearray()
        reference = prior = None
        repeated = []
        for page in segment_pages(first, written, span):
            seq += 1
            raw = file.read(PAGE)
            require(len(raw) == PAGE, "truncated multi-slot page")
            body.update(raw)
            stride = PAGE-128 if page[0][1] == SIZE else frame
            n = 0
            for point, size, skip, keep, reads in page:
                data = bytearray()
                for part, (seek, left, amount) in enumerate(reads):
                    pos = 128+stride*n
                    require(pos+stride <= PAGE and size+320 <= stride, "physical read crosses page")
                    h = struct.unpack_from("<8Q", raw, pos)
                    require(h == (marker, rid, seq | logical << 32, part | len(reads) << 32, point,
                                  seek | size << 32, skip | keep << 32, index | physical << 32),
                            "multi-slot physical header")
                    proof = BUS.unpack_from(raw, pos+64)
                    master = link(proof[:32], "multi-slot", size=size)
                    wave_at(proof[:32], proof[32:], 1 | index << 8 | seek//128 << shift, "multi-slot",
                            size=size, completed_buffer=size == SIZE)
                    require(0 < master <= proof[6], "multi-slot link duration")
                    total += master
                    peak = max(peak, master)
                    transfers.append((size, proof[6], master))
                    chunk = raw[pos+320:pos+320+size]
                    require(not raw[pos+320+size:pos+stride].strip(b"\0") and chunk != chunk[:2]*(size//2)
                            and not chunk[::2].translate(ALIGN).strip(b"\0"), "multi-slot ADC or padding")
                    if len(reads) == 2:
                        repeated.append((point+len(data)-left-first, chunk))
                    data.extend(chunk[left:left+amount])
                    n += 1
                    physical += 1
                splits += len(reads)-1
                logical += 1
                require(len(data) == size, "multi-slot assembly")
                if size == SHORT:
                    require(not samples and reference is None, "unexpected witness")
                    reference = (point-first, data)
                    continue
                if prior is not None:
                    origin, prev = prior
                    overlap = origin+len(prev)-point
                    require(256 <= overlap < size and data[:overlap] == prev[-overlap:], "multi-slot seam")
                    seams += 1
                prior = point, data
                require(point+skip == first+len(samples), "multi-slot gap")
                samples.extend(data[skip:skip+keep])
                retained += keep
            require(not raw[128+n*stride:].strip(b"\0") and
                    WORDS.unpack_from(raw) == (marker, rid, seq, n, logical, physical, retained, peak, total,
                                                int(seq == pages(count, version)), 2, 0, 0, 0, 0, 0),
                    "multi-slot page receipt or unused space")
        at, witness = reference
        require(len(samples) == TOTAL and at >= 0 and samples[at:at+SHORT] == witness, "multi-slot witness")
        require(len(repeated) <= 6, "too many splits in one slot")
        for at, chunk in repeated:
            left, right = max(0, at), min(TOTAL, at+len(chunk))
            require(left < right and samples[left:right] == chunk[left-at:right-at], "discarded split data")
        sections.append(bytes(samples))
    require(logical == frames(count, version) and seq == pages(count, version) and seams == 58*count and
            physical == logical+splits and counts(count, physical, version), "multi-slot counts")
    summary = dict(pages=seq, physicalReads=physical, splitWindows=splits, seams=seams, anchors=count,
                   retainedBytes=retained, longestMasterUS=peak, totalMasterUS=total, deltas=[],
                   dataSHA256=[sha256(s).hexdigest() for s in sections], bodySHA256=body.hexdigest())
    return summary, sections, transfers
