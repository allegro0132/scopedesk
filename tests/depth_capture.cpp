#include "stream_bus.hpp"
#include "../Driver/DMA/DepthCapture.hpp"
namespace dp=topaz::depth;

static dp::Plan geometry(unsigned ticks,bool fixture=false) {
    const uint64_t start=759;
    const uint64_t ref=start+ticks, end=ticks+(fixture ? 170001:170003);
    uint64_t events[]={start|(2ull<<61),ref|(3ull<<61),ref|(7ull<<61),end|(4ull<<61)};
    topaz::cross::Window parsed;
    dp::Plan out;
    assert(parsed.parse(events) && out.derive(parsed));
    assert(out.first+1280000==ticks*8 && out.stopBytes==end*64 && out.anchor==parsed.seek);
    unsigned prefix=out.first*8, overlaps=0;
    for(unsigned i=0;i<688;++i) {
        assert(out.covers(i) && out.seek(i)+out.skip(i)==prefix);
        assert(out.overlap(i)==(i ? (i<687 ? 256u:16256u):0));
        overlaps+=out.overlap(i);
        prefix+=out.keep(i);
    }
    assert(prefix==out.reference*8+1359936*8 && prefix-out.first*8==21119488);
    assert(!out.covers(688) && !out.covers(UINT32_MAX));
    assert(overlaps+21119488+128==688*30976);
    auto bad=parsed;
    bad.stop=(prefix/64)-1;
    assert(!out.derive(bad));
    bad=parsed; ++bad.first;
    assert(!out.derive(bad));
    bad=parsed; bad.seek+=128;
    assert(!out.derive(bad));
    bad=parsed; bad.reference=UINT64_MAX;
    assert(!out.derive(bad));
    bad=parsed; bad.start=0;
    assert(!out.derive(bad));
    return out;
}

template<class W>
static bool transfer(W &w,unsigned fault=0,bool shift=false,bool pattern=false) {
    Window bus;
    bus.initial=bus.payloadBytes=W::limit;
    bus.stride=W::slotSpan;
    bus.slot=w.slot;
    bus.seek=w.seek;
    bus.shift=shift;
    bus.wrong=pattern;
    bus.fault=fault;
    if (w.afterReadout()) bus.reg(0x24800)=0x402;
    assert(w.begin());
    Test t(&bus,7,bus,bus,w.bus,&w);
    t.run(true);
    assert(!bus.cmd && bus.issues<=1 && bus.grants<=1 && bus.starts<=1 && bus.stops<=1);
    if (!fault) assert(w.ok() && bus.completed==3 && bus.stoppedOnce && bus.seeks==3);
    return w.ok();
}

enum Failure { clean=0, missed, repeat, moved, anchor, extra, corrupt, wrong, noTransfer };
static void trial(dp::Journal &book,unsigned ticks,Failure f=clean,unsigned at=0,unsigned fault=0,
                  bool emit=false,uint64_t id=0x123) {
    auto plan=geometry(ticks,emit);
    const unsigned slot=book.closed;
    auto storage=std::make_unique<dp::Frame[]>(dp::width);
    dp::Cursor cursor{storage.get()};
    CrossWave small;
    small.slot=slot;
    small.seek=plan.anchor;
    assert(transfer(small) && small.qualified());
    auto fill=[&](auto &wave) {
        if (!emit) return;
        for(unsigned i=0;i<wave.words;++i) {
            const unsigned k=(wave.seek+dp::stride-plan.anchor)/8+i;
            wave.payload[i]=0;
            for(unsigned j=0;j<4;++j) {
                unsigned code=(k*13+j*17+slot*31+unsigned(id==0x234)*41)%1024;
                wave.payload[i]|=uint64_t(code)<<(j*16+6);
            }
        }
    };
    fill(small);
    if (f==anchor) small.payload[32]^=64;
    unsigned calls=0;
    auto read=[&](DepthWave &w,unsigned i) {
        assert(i==calls++ && w.slot==slot && w.resuming && !w.activeWindow && w.seek==plan.seek(i));
        if (f==noTransfer && at==i) return false;
        bool success=transfer(w,fault && at==i ? fault:0,f==moved && i==at,f==wrong && i==at);
        fill(w);
        if (f==corrupt && i==at) w.payload[0]^=1;
        if (f==extra && i==at) w.seek+=128;
        return success;
    };
    const unsigned first=1+dp::batches*slot;
    uint64_t report[16]{};
    if (emit) assert(fwrite(small.payload,1,PXIeWaveBytes,stdout)==PXIeWaveBytes);
    for(unsigned b=0;b<dp::batches;++b) {
        auto sequence=first+b;
        assert(!cursor.canCommit(book,slot+1));
        assert(!cursor.allowed(book,sequence+1) && !cursor.allowed(book,sequence-1));
        assert(!cursor.allowed(book,UINT64_MAX) && cursor.allowed(book,sequence));
        if (f==missed || f==repeat) {
            unsigned previous=calls;
            assert(!cursor.batch(book,f==missed ? sequence+1:sequence-1,plan,small,id,read));
            assert(calls==previous && !book.failed);
            return;
        }
        const bool ok=cursor.batch(book,sequence,plan,small,id,read);
        dp::Cursor foreign{storage.get()};
        assert(!foreign.allowed(book,sequence) && !foreign.canCommit(book,slot+1));
        if(!ok) {
            assert(f!=clean || fault);
            assert(book.failed && !cursor.canCommit(book,slot+1));
            assert(!cursor.allowed(book,sequence) && !cursor.allowed(book,sequence+1));
            assert(calls==(f==anchor ? 334u : at+1));
            if(f==anchor) assert(cursor.error==dp::Cursor::Error::anchor);
            if(f==moved) assert(cursor.error==dp::Cursor::Error::overlap);
            return;
        }
        assert(!cursor.allowed(book,sequence) && cursor.next==(b+1)*16);
        assert(!cursor.canCommit(book,slot+2) && !cursor.canCommit(book,0));
        cursor.report(id,plan,report);
        assert(report[2]==slot && report[3]==cursor.next && report[9]+1==cursor.next &&
               report[10]==unsigned(cursor.next>333) && !report[13] && !report[14]);
        if (emit) {
            assert(fwrite(report,sizeof(report),1,stdout)==1);
            assert(fwrite(cursor.frames,sizeof(dp::Frame),16,stdout)==16);
        }
    }
    assert(!fault && f==clean && calls==688 && cursor.canCommit(book,slot+1));
    cursor.commit(book);
    assert(!cursor.canCommit(book,slot+1) && book.closed==slot+1 && !book.open && !book.failed);
    assert(!cursor.allowed(book,1+book.closed*dp::batches));
    if (emit) {
        cursor.report(id,plan,report);
        assert(fwrite(report,sizeof(report),1,stdout)==1);
    }
}

int main(int argc,char **argv) {
    for(unsigned bits=0;bits<8;++bits) {
        bool existing=bits&1, other=bits&2, fresh=bits&4;
        const auto action=dp::viewAction(existing,other,fresh);
        assert((action==dp::ViewAction::reuse)==(existing && !other));
        assert((action==dp::ViewAction::allocate)==(!existing && !other && fresh));
        assert((action==dp::ViewAction::deny)==(other || (!existing && !fresh)));
    }
    // map, initial unmap, map again, consume, final unmap, no fresh client
    using A=dp::ViewAction;
    assert(dp::viewAction(false,false,true)==A::allocate);
    assert(dp::viewAction(true,false,true)==A::reuse);
    assert(dp::viewAction(true,false,false)==A::reuse);
    assert(dp::viewAction(false,false,false)==A::deny);
    bool emit=argc==2 && !strcmp(argv[1],"--fixture");
    dp::Journal card;
    trial(card,emit?1500000:1464945,clean,0,0,emit);
    trial(card,emit?1400001:1474234,clean,0,0,emit);
    assert(!card.fresh());
    dp::Journal receiver;
    trial(receiver,emit?1500000:3563208,clean,0,0,emit,0x234);
    trial(receiver,emit?1400001:1474234,clean,0,0,emit,0x234);
    assert(!receiver.fresh());
    if (emit) return 0;
    for(unsigned ticks:{160000u,160001u,160002u,200000u,4024301u}) geometry(ticks);
    for(unsigned fault=1;fault<=24;++fault) {
        dp::Journal j;
        trial(j,160000,clean,3,fault);
    }
    for(auto f:{missed,repeat,moved,anchor,extra,corrupt,wrong,noTransfer}) {
        dp::Journal j;
        trial(j,160001,f,16);
    }
    for (unsigned i:{1u,15u,31u,333u,687u}) {
        dp::Journal j;
        trial(j,160001,moved,i);
    }
    for (unsigned i=0;i<6;++i) {
        DepthWave bad;
        bad.seek=i==0 ? 1 : (i==1 ? dp::stride-dp::size+128 : 0);
        bad.slot=i==2 ? 2 : 1;
        bad.streamBlock=i==3;
        bad.activeWindow=i==4;
        bad.resuming=i!=5;
        assert(!bad.begin());
    }
    puts("Depth: complete full-rate slots, 2752 transfers, exact seams, anchors, fault and replay checks passed");
}
