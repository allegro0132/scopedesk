// Completed Buffer pages use the real link and map code on a mock bus.
// The provider is open for only one page. Every transfer has new IOVAs.
#include "stream_bus.hpp"
#include "page_bus.hpp"

using Chassis=FakePage<Window>;
using Page=Chassis::Page;
template<unsigned slots,bool deep>
bool receive(Page &page,unsigned slot,unsigned index,bool resume=true) {
    WaveTransfer<deep,true,false,!deep,slots> w{};
    w.slot=slot;
    w.seek=index*PXIeStreamBlockBytes;
    w.resuming=resume;
    if (!page.read(w)) return false;
    auto &b=static_cast<Window&>(*mock.bus);
    assert(w.qualified() && w.bus.closed(true) && !mock.active && mock.prepares==mock.completes);
    assert(!b.cmd && !b.installed && b.stoppedOnce && b.grants==1 && b.issues==1 && b.completed==3);
    assert(mock.buffers==3 && mock.commands==3 && !mock.freed);
    assert(w.payload[0]!=0);
    b=Window{};
    memset(b.data,0xa5,sizeof b.data);
    return true;
}

template<unsigned slots>
void valid(unsigned slot) {
    for (unsigned anchors=0;anchors<3;++anchors) {
        Chassis c;
        Page page(&c);
        for (unsigned i=0;i<16;++i) {
            if (i<anchors) assert((receive<slots,false>(page,slot,i,i || slot)));
            else assert((receive<slots,true>(page,slot,i)));
        }
        assert(c.issued==16 && c.checks==16 && mock.prepares==48 && mock.completes==48);
        assert((!receive<slots,true>(page,slot,16)));
        assert(c.issued==16 && mock.prepares==48);
    }
}

static void fault(unsigned problem,unsigned call=0) {
    Chassis c;
    Page page(&c);
    mock.fail=call;
    if (!call || call>18) assert((receive<2,true>(page,0,0)));
    switch (problem) {
    case 0: break;
    case 1:c.valid=false;break;
    case 2:mock.online=0;break;
    case 3:c.bus->fault=21;break;
    case 4:c.bus->hung=true;break;
    case 5:mock.differentAddress=2;break;
    case 6:mock.shortAddress=3;break;
    case 7:mock.shortSegment=1;break;
    case 8:mock.segmentFault=3;break;
    case 9:c.bus->overlap=2;break; // alias the tail list with the input
    case 10:case 11:case 12:case 13:break;
    default:assert(false);
    }
    if (problem==10) assert((!receive<2,true>(page,1,2)));
    else if (problem==11) assert((!receive<4,true>(page,0,2)));
    else if (problem==12) assert((!receive<2,false>(page,0,2)));
    else if (problem==13) assert((!receive<2,true>(page,0,2,false)));
    else assert((!receive<2,true>(page,0,1)));
    const auto attempts=mock.attempt,issued=c.issued,checked=c.checks;
    assert((!receive<2,true>(page,0,3)));
    assert(attempts==mock.attempt && issued==c.issued && checked==c.checks);
    assert(bool(c.quarantine)==bool(mock.active));
    if (call) assert(bool(c.quarantine)==((call>15 && call<=18) || call>24));
}

int main() {
    valid<1>(0);
    for (unsigned n=0;n<16;++n) {
        if (n<2) valid<2>(n);
        if (n<4) valid<4>(n);
        if (n<8) valid<8>(n);
        valid<16>(n);
    }
    for (unsigned i=1;i<=27;++i) fault(0,i);
    for (unsigned i=1;i<=13;++i) fault(i);
    puts("Buffer pages: 93 isolated pages, 1488 transfers, 4464 fresh mappings and 40 fault paths passed");
}
