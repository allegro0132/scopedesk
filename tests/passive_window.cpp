#include "passive_bus.hpp"
#include <cstdio>

enum class Injection {
    none, noEdge, oneEdge, late, stopped, missing, badSeek, badPayload, stale,
    seam, anchor, beforeWrap, afterWrap, secondSlot, badSecondAnchor
};
static unsigned total=0,good=0,aborted=0;
static void exercise(const AnalogCal &cal,const analog::Sweep &s,unsigned key,
                     bool wrap,Injection fault) {
    PassiveEvents d(10000,key);
    d.wrapped=wrap;
    d.late=wrap?55:0;
    if (fault==Injection::noEdge) d.incoming=0;
    if (fault==Injection::oneEdge) d.incoming=1;
    if (fault==Injection::late) d.late=67;
    auto session=std::make_unique<passive::Session>();
    auto frame=std::make_unique<fast::Frame>();
    unsigned released=0;
    auto bad=[](auto t,unsigned,unsigned,bool){ assert(false);return t; };
    auto arm=[&] {
        return session->acquire(&d,7,d,&d.board.available,&cal,&s,key,d,
            [&](auto *pool,const auto &linkResult){
                assert(pool==&d && !d.cmd && !released++ && !session->ready());
                assert(linkResult.completed==3 && !session->next(0,*frame,bad));
                if (fault==Injection::stopped) d.board.available=0;
            });
    };
    bool ready=arm();
    auto &out=session->outcome();
    unsigned prior=d.io+d.writes+d.board.access+d.board.writes;
    assert(prior && released==1 && !arm() && released==1 && !d.cmd);
    assert(d.io+d.writes+d.board.access+d.board.writes==prior && !session->complete());
    if (fault==Injection::noEdge || fault==Injection::oneEdge || fault==Injection::late ||
        fault==Injection::stopped) {
        assert(!ready && !session->ready() && !session->next(0,*frame,bad));
        if (fault!=Injection::stopped) {
            if (fault==Injection::late)
                assert(out.doneUS>=passive::deadlineUS && out.status==Status::failed &&
                       out.frontend.edge.control.state==10);
            else assert(out.status==Status::expired);
            assert(!d.masterStarts && !d.grants);
        }
        ++aborted;
        return;
    }
    assert(ready && session->ready() && out.status==Status::recorded && out.received());
    assert(!session->next(1,*frame,bad) && !session->framesRead() && !session->transfers());
    auto &edge=out.frontend.edge;
    fast::Pair pair;
    assert(pair.parse(out.timing.events,out.timing.changed,edge.bounds));
    const bool second=bool(edge.channel),rising=edge.rising;
    unsigned calls=0,splits=0;
    AnalogAnchorWave shortWave;
    DepthWave longWave;
    auto get=[&](auto tag,unsigned slot,unsigned seek,bool resume) -> decltype(tag) {
        using W=std::remove_const_t<std::remove_pointer_t<decltype(tag)>>;
        W *w;
        if constexpr (std::is_same_v<W,AnalogAnchorWave>) w=&shortWave;
        else w=&longWave;
        assert(!d.cmd && released==1 && slot<2 && seek%128==0 && resume==(calls!=0));
        assert(!session->next(session->framesRead(),*frame,bad));
        ++calls;
        if (fault==Injection::missing && calls==1) return nullptr;
        if (fault==Injection::secondSlot && slot==1) return nullptr;
        if (fault==Injection::beforeWrap && seek+W::limit==PXIeCrossStride) return nullptr;
        if (fault==Injection::afterWrap && !seek) return nullptr;
        *w={};
        w->slot=slot; w->seek=seek; w->resuming=resume;
        PassiveWave bus;
        bus.second=second;
        bus.rising=rising;
        bus.center=pair.record[slot].first+fast::pre;
        bus.initial=bus.payloadBytes=W::limit;
        bus.stride=W::slotSpan;
        bus.slot=slot;
        bus.seek=seek;
        if (resume) bus.reg(0x24800)=0x402;
        assert(w->begin());
        Test read(&bus,7,bus,bus,w->bus,w);
        read.run(true);
        assert(w->qualified() && !bus.cmd && bus.completed==3 && bus.stoppedOnce && bus.seeks==3);
        if (fault==Injection::badSeek) w->seek+=128;
        if (fault==Injection::badPayload) w->payload[1]|=1;
        if (fault==Injection::stale && calls==2) w->resuming=false;
        if (fault==Injection::seam && session->framesRead()==2) w->payload[1]^=64;
        if ((fault==Injection::anchor && calls==1) ||
            (fault==Injection::badSecondAnchor && slot && W::limit==fast::shortSize))
            w->payload[W::limit/16]^=64;
        return w;
    };
    unsigned held[2]{};
    for (unsigned j=0;j<fast::Reader::total;++j) {
        assert(session->framesRead()==j && session->ready() && !session->complete());
        assert(!session->next(j+1,*frame,bad));
        if (!session->next(j,*frame,get)) {
            assert(fault!=Injection::none && !session->ready() && !session->complete());
            assert(!session->next(j,*frame,bad) && !session->next(j+1,*frame,bad));
            assert(session->fault()==(fault==Injection::seam?fast::Fault::overlap:
                fault==Injection::anchor || fault==Injection::badSecondAnchor ?
                    fast::Fault::anchor:fast::Fault::transfer));
            ++aborted;
            return;
        }
        const unsigned slot=j/fast::Reader::frames;
        assert(frame->number==j && frame->segment==slot && (frame->parts==1 || frame->parts==2));
        splits+=frame->parts-1;
        if (j%fast::Reader::frames) {
            for (unsigned n=0;n<frame->keep/8;++n) {
                auto relative=int64_t(held[slot]+n)-fast::pre;
                auto x=PassiveWave::sample(second,rising,slot,relative);
                assert(x==frame->data[n+frame->skip/8]);
            }
            held[slot]+=frame->keep/8;
        }
    }
    assert(fault==Injection::none && session->complete() && !session->ready());
    assert(session->fault()==fast::Fault::none && !session->next(0,*frame,bad));
    assert(held[0]==fast::groups && held[1]==fast::groups && calls==session->transfers());
    assert((wrap?splits>=2:!splits) && calls==fast::Reader::total+splits);
    total+=calls;
    ++good;
}

int main() {
    auto cal=tableFixture();
    auto s=frontCheck(cal,10000);
    for (unsigned key:{9u,12u}) {
        exercise(cal,s,key,false,Injection::none);
        exercise(cal,s,key,true,Injection::none);
        for (unsigned i=1;i<=unsigned(Injection::badSecondAnchor);++i)
            exercise(cal,s,key,true,Injection(i));
    }
    std::printf("Passive full rate: %u complete, %u physical reads, %u fault/expiry paths, %u raw values checked\n",
        good,total,aborted,good*fast::groups*8);
}
