#include "../Shared/Headers/PreviewFeed.h"
#include <thread>
#include <cassert>
#include <cstdio>
#include <vector>

using namespace topaz::preview;
static constexpr uint32_t target(unsigned i) {
    return 64+i*PXIeStreamBlockBytes+PXIeStreamWindowBytes+PXIeStreamGuard;
}
int main() {
    std::vector<uint64_t> data(PXIeFeedBytes/8,0);
    auto *h=reinterpret_cast<PXIeFeedHeader *>(data.data());
    uint64_t sample[PXIeStreamWindowBytes/8]{};
    Feed empty{nullptr},f{h};
    assert(!empty.begin(1) && !empty.append(0,target(0),4,sample));
    assert(!PXIeFeedRead(h,1,0) && !f.begin(0) && f.begin(123) && !f.begin(123));
    assert(!f.append(0,target(0)-1,1,sample));
    assert(!f.append(0,PXIeStreamStride-PXIeStreamGuard,1,sample));
    assert(!f.append(0,target(0),PXIeStreamDeadlineUS,sample));
    assert(!f.append(0,target(0),0,sample) && !f.append(0,target(0),1,nullptr));
    auto producer=std::thread([&]{
        for (unsigned i=0;i<PXIeStreamBlocks;++i) {
            for (unsigned k=0;k<PXIeStreamWindowBytes/8;++k) sample[k]=uint64_t(i)*PXIeStreamBlockBytes/8+k;
            assert(!f.append(i+1,target(i),i+1,sample));
            assert(f.append(i,target(i),i+1,sample));
            assert(!f.append(i,target(i),i+1,sample));
            if (i%5==0) std::this_thread::yield();
        }
        f.finish(true);
    });
    unsigned next=0;
    while(next<PXIeStreamBlocks) {
        assert(!PXIeFeedRead(h,321,next));
        const auto *p=PXIeFeedRead(h,123,next);
        if (!p) { std::this_thread::yield(); continue; }
        assert(p->atUS==next+1);
        for (unsigned k=0;k<PXIeStreamWindowBytes/8;++k)
            assert(p->data[k]==uint64_t(next)*PXIeStreamBlockBytes/8+k);
        ++next;
    }
    producer.join();
    assert(!PXIeFeedRead(h,123,next) && PXIeFeedState(h)==PXIeFeedComplete && !f.begin(123));
    f.finish(false);
    assert(PXIeFeedState(h)==PXIeFeedComplete && PXIeFeedRead(h,123,0));
    h->published=100;
    assert(!PXIeFeedRead(h,123,0));
    h->published=PXIeStreamBlocks+1;
    assert(!PXIeFeedRead(h,123,0));
    *h={};
    Feed partial{h};
    assert(partial.begin(99) && partial.append(0,target(0),1,sample) && PXIeFeedRead(h,99,0));
    partial.finish(true);
    assert(PXIeFeedState(h)==PXIeFeedRejected && !PXIeFeedRead(h,99,0) && !partial.append(1,target(1),2,sample));
    puts("Live preview: 264 immutable windows, concurrent reader, partial transfer and stale/invalid slots passed");
}
