#pragma once
#include "../../Shared/Headers/TopazAPI.h"
#include "../../Shared/Headers/CHInChLinks.h"
#include "../Topaz/TopazClock.hpp"

// The map self-test never exposes a DMA address and has no BAR write path.
// No bus master enable. Each preparation is completed even on partial failure.
namespace topaz::dma {
constexpr uint32_t page = 16 * 1024, linkLimit = 512, maxSegments = 32;
constexpr uint32_t missing = UINT32_MAX;
enum class Error : uint32_t {
    none, context, command, decode, identity, disconnected, timeout, allocate, prepare,
    direction, segments, overlap, encode, corrupt, complete, restore, state
};

struct Mapping {
    uint8_t *bytes = nullptr;
    pxie::Segment parts[maxSegments]{};
    uint32_t count = 0;
    uint64_t flags = 0;
    bool prepared = false;
    uint32_t capacity = page;
    bool capacityOK(bool links) const {
        return capacity==page || (!links && (capacity==PXIeWaveBufferBytes || capacity==PXIeBulkBufferBytes || capacity==PXIeLargeBufferBytes || capacity==PXIeEightBufferBytes));
    }

    bool valid(bool links) const {
        if (!capacityOK(links)) return false;
        if (!bytes || !count || count > maxSegments || (links && count != 1)) return false;
        uint32_t remaining = capacity;
        for (uint32_t i = 0; i < count; ++i) {
            const auto &s = parts[i];
            if (!s.address || (s.address & 127) || (s.bytes & 127) ||
                !pxie::fitsAddress(s.address,s.bytes,true) || s.bytes > remaining) return false;
            for (uint32_t j = 0; j < i; ++j) if (overlap(parts[j],s)) return false;
            remaining -= s.bytes;
        }
        return remaining == 0;
    }
    static bool overlap(const pxie::Segment &a, const pxie::Segment &b) {
        return a.address <= b.address ? b.address - a.address < a.bytes : a.address - b.address < b.bytes;
    }
    bool disjoint(const Mapping &other) const {
        if (bytes == other.bytes) return false;
        for (uint32_t i = 0; i < count; ++i)
            for (uint32_t j = 0; j < other.count; ++j)
                if (overlap(parts[i], other.parts[j])) return false;
        return true;
    }
};

inline uint64_t pair(uint32_t lo, uint32_t hi) { return lo | (uint64_t(hi) << 32); }

struct Report {
    Error error = Error::context;
    bool attempted = false, finished = false, restored = false, integrity = false;
    uint32_t code = 0, progress = 0, prepared = 0, completed = 0, mask64 = 0;
    uint32_t segments[2]{}, linkBytes[2]{}, flags = 0;
    uint32_t reads = 0, elapsed = 0, lastOffset = 0, last = missing;
    uint32_t addressMode = missing, active = 0, stopped = 0;
    uint32_t control[2]{}, status[2]{}, stream[2]{}, scarab[4]{};
    bool begin() {
        if (attempted) return false;
        attempted = true;
        return true;
    }
    bool ok() const {
        return attempted && finished && error == Error::none && !code &&
            restored && integrity && prepared == 4 && completed == 4 && progress == 4;
    }
    void meta(uint64_t *out) const {
        static_assert(PXIeMapScalars == 16);
        out[PXIeMapResult] = pair(uint32_t(error),progress);
        out[PXIeMapCode] = code;
        out[PXIeMapCounts] = pair(segments[0],segments[1]);
        out[PXIeMapSizes] = pair(linkBytes[0],linkBytes[1]);
        out[PXIeMapTiming] = pair(elapsed,reads);
        out[PXIeMapAccess] = pair(lastOffset,last);
        out[PXIeMapAddressMode] = addressMode;
        out[PXIeMapEngines] = pair(active,stopped);
        out[PXIeMapWave] = pair(control[0],status[0]);
        out[PXIeMapStamp] = pair(control[1],status[1]);
        out[PXIeMapStreams] = pair(stream[0],stream[1]);
        out[PXIeMapScarab] = pair(scarab[0],scarab[1]);
        out[PXIeMapMemory] = pair(scarab[2],scarab[3]);
        out[PXIeMapState] = pair(prepared,completed);
        out[PXIeMapFlags] = pair(flags,mask64);
        out[PXIeMapReady] = ok() | (uint32_t(restored) << 1) | (uint32_t(integrity) << 2);
    }
};

// DriverKit maps one small input page and one immutable list per engine.
// An incoming page is primed before preparation and checked only after
// completion. A list contains exactly one end-marked chain.
template<class Backend>
Error makeMaps(Backend &backend, Report &r)
{
    Mapping maps[4]{};
    Error error = Error::none;
    for (uint32_t i = 0; i < 4; ++i) {
        const bool list = i % 2;
        auto &m = maps[i];
        const auto &input = maps[i - list];
        r.progress = i + 1;
        r.code = backend.allocate(i,list,m);
        if (r.code || !m.bytes) { error = Error::allocate; break; }
        for (uint32_t j = 0; j < i; ++j)
            if (m.bytes == maps[j].bytes) error = Error::overlap;
        if (error != Error::none) break;
        for (uint32_t j = 0; j < page; ++j) m.bytes[j] = list ? 0 : uint8_t(0xa5 ^ i ^ j);
        if (list) {
            // Single final link: there is no embedded next link pointer.
            // Its true IOVA becomes known only after preparing the list.
            const auto layout = pxieLinkLayout(linkLimit,input.count);
            if (layout.linkCount != 1 ||
                !pxie::encodeFiniteLinks(m.bytes,page,0,linkLimit,true,true,
                                         input.parts,input.count,page)) {
                error = Error::encode; break;
            }
            r.linkBytes[i/2] = layout.firstLinkBytes;
        }
        r.code = backend.prepare(i,m);
        if (m.prepared) ++r.prepared;
        if (r.code || !m.prepared) { error = Error::prepare; break; }
        r.flags |= uint32_t(m.flags & 3) << (2*i);
        if (!(m.flags & (list ? 2u : 1u))) { error = Error::direction; break; }
        if (!m.valid(list)) { error = Error::segments; break; }
        for (uint32_t j = 0; j < i; ++j)
            if (!m.disjoint(maps[j])) error = Error::overlap;
        if (error != Error::none) break;
        for (uint32_t j = 0; j < m.count; ++j)
            if (!pxie::fitsAddress(m.parts[j].address,m.parts[j].bytes,false)) r.mask64 |= 1u << i;
        if (!list) r.segments[i/2] = m.count;
    }
    bool clean = true;
    for (unsigned remaining = 4; remaining; --remaining) {
        const unsigned i = remaining - 1;
        auto &m = maps[i];
        if (!m.prepared) continue;
        auto rc = backend.complete(i);
        if (rc) {
            if (!r.code) r.code = rc;
            error = Error::complete;
            clean = false;
            continue;
        }
        ++r.completed;
        if (!(i % 2)) {
            for (uint32_t j = 0; j < page; ++j)
                if (m.bytes[j] != uint8_t(0xa5 ^ i ^ j)) clean = false;
        } else if (error == Error::none) {
            const auto &input = maps[i-1];
            uint8_t expected[linkLimit]{};
            if (!pxie::encodeFiniteLinks(expected,linkLimit,m.parts[0].address,linkLimit,
                                         true,true,input.parts,input.count,page)) clean = false;
            for (uint32_t j = 0; j < page; ++j)
                if (m.bytes[j] != (j < linkLimit ? expected[j] : 0)) clean = false;
        }
    }
    r.integrity = clean && r.completed == 4 && error == Error::none;
    return !clean && error == Error::none ? Error::corrupt : error;
}

// The one cold survey is used *only* to authorize ADC alignment.
// All DMA callers continue to require the fully synchronized identity.
template<bool coldADC=false,class PCI, class Timer>
Error snapshot(PCI *pci, uint8_t bar, Timer &timer, uint64_t start, Report &r,
               const uint32_t *online=nullptr)
{
    auto get = [&](uint32_t address, uint32_t &value) {
        r.lastOffset = address;
        value = missing;
        if (online && !__atomic_load_n(online,__ATOMIC_ACQUIRE)) {
            r.last=missing;r.error=Error::disconnected;return false;
        }
        pci->MemoryRead32(bar,address,&value);
        if (online && !__atomic_load_n(online,__ATOMIC_ACQUIRE)) value=missing;
        r.last = value;
        ++r.reads;
        if (value == missing) { r.error = Error::disconnected; return false; }
        if (timer.nowUS() - start >= 500000) { r.error = Error::timeout; return false; }
        return true;
    };
    auto expect = [&](uint32_t address, uint32_t expected) {
        uint32_t v;
        if (!get(address,v)) return false;
        if (v != expected) { r.error = Error::identity; return false; }
        return true;
    };
    if (!expect(0,0xc0107ad0) || !expect(0x10ac,0x76d01093) || !expect(0xc,0x50489030) ||
        !expect(0x10,0x02090004) || !expect(0x1c,0x2000) || !expect(0x100,0x20091) ||
        !expect(0x448,0x20) || !expect(0x20000,0x4f68696f) || !expect(0x20010,0x728) ||
        !expect(0x20e00,expectedClock(timer,0)) || !expect(0x20e04,0x10211) || !expect(0x20e08,0x80000440) ||
        !expect(0x21030,0xd3) || !expect(0x20e14,0) || !expect(0x20100,coldADC ? 0x10805:0x8e0) ||
        !get(0xa4,r.addressMode)) return r.error;
    for (unsigned i = 0; i < 16; ++i) {
        uint32_t op;
        if (!get(0x2058 + 0x100*i,op)) return r.error;
        if (op & 1) r.active |= 1u << i;
        if (op & 2) r.stopped |= 1u << i;
    }
    for (unsigned i = 0; i < 2; ++i) {
        if (!get(0x2154+i*0x100,r.control[i]) || !get(0x2160+i*0x100,r.status[i]) ||
            !get(0x24800+i*0x2000,r.stream[i])) return r.error;
    }
    if (!get(0x21060,r.scarab[0]) || !get(0x2103c,r.scarab[1]) ||
        !get(0x2108c,r.scarab[2]) || !get(0x21070,r.scarab[3])) return r.error;
    return Error::none;
}

template<class PCI, class Timer, class Backend>
void survey(PCI *pci, uint8_t bar, Timer &timer, Backend &backend, Report &r, bool valid)
{
    if (!r.attempted || r.finished) return;
    r.finished = true;
    if (!valid) return;
    const auto start = timer.nowUS();
    uint16_t command = 0xffff;
    pci->ConfigurationRead16(4,&command);
    if (command != 0) { r.error = Error::command; return; }
    pci->ConfigurationWrite16(4,2);
    command = 0xffff;
    pci->ConfigurationRead16(4,&command);
    r.error = command == 2 ? snapshot(pci,bar,timer,start,r) : Error::decode;
    pci->ConfigurationWrite16(4,0);
    command = 0xffff;
    pci->ConfigurationRead16(4,&command);
    r.restored = command == 0;
    if (!r.restored) r.error = Error::restore;
    // PCI decode has already been disabled before any mapping is prepared.
    if (r.error == Error::none) {
        r.error = makeMaps(backend,r);
        command = 0xffff;
        pci->ConfigurationRead16(4,&command);
        if (command != 0) {
            r.restored = false;
            r.error = Error::state;
        }
    }
    const auto duration = timer.nowUS() - start;
    r.elapsed = duration > UINT32_MAX ? UINT32_MAX : uint32_t(duration);
}
} // namespace topaz::dma
