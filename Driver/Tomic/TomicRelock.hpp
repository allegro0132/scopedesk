#pragma once
#include "TomicClockInput.hpp"
#include "TomicStart.hpp"
#include "TomicReadback.hpp"

namespace topaz::clockInput {
// Only used under the card method lock. The fingerprint, EEPROM checksums
// and previously verified factory settings are from this same binding.
// Both subroutines enter and leave with decoding off. No DMA descriptor,
// host address, front relay or persistent write is available here.
struct Relock {
    const calibration::Result *calibration;
    const tomic::TrimProof *trim;
    template<class PCI,class Timer>
    bool run(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,Alignment &a) const {
        if (!online || !__atomic_load_n(online,__ATOMIC_ACQUIRE) || !calibration ||
            !calibration->ok() || !trim || !trim->ok() || a.stage ||
            (timer.clockControl()!=baseline && timer.clockControl()!=externalRef &&
             timer.clockControl()!=externalSample)) return false;
        auto *proof=new tomic::TrimProof{};
        if (!proof) return false;
        // A one-channel port uses its own factory row. The resident row must
        // still agree with startup whenever the two-input mode comes back.
        const uint32_t mode=dma::converterMode(timer,0);
        const bool resident=mode==PXIeADCMode;
        const auto verify=[&]() {
            if (!proof->resolve(*calibration,resident ? 4u:mode)) return false;
            // Taken before ApplyTrim resolves its own copy of the row.
            PXIeTomicTrim wanted[4];
            for (unsigned i=0;i<4;++i) wanted[i]=resident ? trim->after[i]:proof->expected[i];
            for (unsigned i=0;i<4;++i)
                if (tomic::TrimDelta::compare(proof->expected[i],wanted[i])) return false;
            fifo::Record pattern{};
            a.stage=1;
            const auto report=tomic::perform(pci,bar,timer,true,tomic::Step::align,&pattern);
            a.writes=report.writes;
            a.at=report.offset;a.value=report.last;a.error=uint32_t(report.error);
            if (!report.aligned() || report.id!=0x41c || report.cycles!=100 ||
                report.adc!=0x8e0 || report.pll || report.control!=timer.clockControl() ||
                !__atomic_load_n(online,__ATOMIC_ACQUIRE)) return false;
            a.stage=2;
            a.pattern=pattern.writes;
            a.at=pattern.offset;a.value=pattern.last;a.error=uint32_t(pattern.error);
            if (!pattern.matchesPattern() || a.pattern!=4) return false;
            a.lanes=pattern.flashGroups();
            a.stage=3;
            // A previous sealed acquisition may leave the FPGA stream
            // empty flag set. It still has to be stopped on both checks.
            proof->control.rearmed=true;
            tomic::ApplyTrim<PCI,Timer>(pci,bar,timer,*proof,online).run(calibration);
            const auto &c=proof->control;
            a.trim=c.writes;a.verified=proof->afterMask;
            a.at=c.lastOffset;a.value=c.last;a.error=uint32_t(c.error);
            if (!proof->ok() || !__atomic_load_n(online,__ATOMIC_ACQUIRE)) return false;
            for (unsigned i=0;i<4;++i)
                if (tomic::TrimDelta::compare(proof->after[i],wanted[i])) return false;
            a.stage=4;
            return true;
        };
        const bool result=verify();
        delete proof;
        return result;
    }
};
} // namespace topaz::clockInput
