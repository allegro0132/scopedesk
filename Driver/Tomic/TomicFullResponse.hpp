#pragma once
#include "TomicFullReader.hpp"

// Aggregate only retained full-rate groups; neither alignment padding,
// overlap nor the short anchor contributes twice. Test the column pairs
// found by full-rate bias response, not the divide-by-1250 lane order.
namespace topaz::analog::fullRate {
struct Response {
    static constexpr unsigned samples=4096;
    static_assert(groups>samples*4 && samples*1024<INT32_MAX);
    int32_t before[4]{},after[4]{};
    unsigned taken=0;
    bool failed=false;
    static int code(uint64_t word,unsigned i) {
        return int(((word>>(16*i+6))&1023)^512)-512;
    }
    // On the explicitly marked PFI measurement input, 2.112 ms is
    // not a whole number of periods. Compare the same 4096-group slice
    // two nominal periods later. Other lanes keep the physical endpoints.
    static_assert(PXIePulseSpacingGroups+samples<groups);
    bool add(const Frame &f,unsigned periodic=2) {
        if (periodic>2 || failed || f.skip%width || !f.keep || f.keep%width || f.keep>longSize ||
            f.skip>longSize-f.keep || taken>=groups || f.keep/width>groups-taken)
            return fail();
        return addBytes(reinterpret_cast<const uint8_t *>(f.data)+f.skip,f.keep,periodic);
    }
    bool addBytes(const uint8_t *data,unsigned length,unsigned periodic=2) {
        if (!data || periodic>2 || failed || !length || length%width || taken>=groups ||
            length/width>groups-taken) return fail();
        for (unsigned j=0;j<length/width;++j) {
            uint64_t v;
            __builtin_memcpy(&v,data+j*width,sizeof v);
            if (v&0x003f003f003f003full) return fail();
            for (unsigned i=0;i<4;++i) {
                const int x=code(v,i);
                if (x<=-512 || x>=511) return fail();
                if (taken<samples) before[i]+=x;
                const unsigned at=i/2==periodic ? unsigned(PXIePulseSpacingGroups):groups-samples;
                if (taken>=at && taken<at+samples) after[i]+=x;
            }
            ++taken;
        }
        return true;
    }
    bool quiet() const {
        if (failed || taken!=groups) return false;
        constexpr int bound=12*int(samples);
        for (unsigned i=0;i<4;++i) {
            const int delta=after[i]-before[i];
            if (delta < -bound || delta > bound) return false;
        }
        return true;
    }
    bool valid(unsigned input,bool rising) const {
        if (failed || taken!=groups || input>1) return false;
        constexpr int n=samples;
        for (unsigned i=0;i<4;++i) {
            const int delta=(rising?1:-1)*(after[i]-before[i]);
            if (i/2==input) {
                const int other=(rising?1:-1)*(after[i^1]-before[i^1]);
                if (delta<64*n || delta>576*n || delta-other < -32*n || delta-other > 32*n ||
                    (rising ? before[i]>=0 || after[i]<=0:before[i]<=0 || after[i]>=0)) return false;
            } else if (delta < -12*n || delta>12*n) return false;
        }
        return true;
    }
private:
    bool fail() { failed=true; return false; }
};
} // namespace topaz::analog::fullRate
