#pragma once
#include "DMAMap.hpp"

namespace topaz::dma {
// NI Linux Topaz k1140 (.text+c8af0) selects the two fixed interfaces
// directly on BAR0. k11301 does not program the channel. Never use an
// endpoint supplied by a client, or change it with bus mastering enabled.
template<unsigned Engine>
struct StreamRoute {
    static_assert(Engine==1 || Engine==2);
    static constexpr uint32_t offset = Engine==1 ? 0x24904u : 0x26904u;
    static constexpr uint32_t target = Engine << 12;
    uint32_t old=missing, selected=missing, running=missing, final=missing;
    bool touched=false;

    template<class IO>
    bool prepare(IO &io) {
        if (!io.command(2) || !io.get(offset,old) || (old && old!=target)) return false;
        if (old!=target) {
            touched=true;
            io.put(offset,target);
        }
        return io.get(offset,selected) && selected==target;
    }
    template<class IO>
    bool check(IO &io) {
        return io.get(offset,running) && running==target;
    }
    template<class IO>
    bool restore(IO &io) {
        if (!touched && selected!=target) return true;
        if (!io.command(2)) return false;
        if (touched) io.put(offset,old);
        return io.get(offset,final) && final==old;
    }
    bool verified() const {
        return (old==0 || old==target) && touched==(old!=target) &&
            selected==target && running==target && final==old;
    }
};
} // namespace topaz::dma
