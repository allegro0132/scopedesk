#include "survey_port.hpp"
#include "../Driver/Topaz/TopazCalibration.hpp"
#include <algorithm>
namespace cal=topaz::calibration;
using FailureCode=cal::Error;

// Simulate one physical window, with a distinct value at every page seam.
struct CalPort : Port {
    uint32_t start = 0x2004;
    std::array<uint8_t,cal::length> bytes{};
    unsigned invalidateCommand = 0;
    void sums() {
        for (const auto &s: cal::sections) {
            unsigned total=0;
            for (auto i=s.begin;i<s.end;++i) total+=bytes[i];
            bytes[s.checksum]=uint8_t(total);
            bytes[s.checksum+1]=uint8_t(total>>8);
        }
    }
    CalPort() {
        for (unsigned i=0;i<bytes.size();++i) bytes[i]=uint8_t(i*7+(i>>12)*13+21);
        for (unsigned i=0;i<2;++i) {
            auto p=bytes.data()+(i ? 260:7824);
            p[0]=uint8_t(42+6*i);
            p[1]=uint8_t(16+i);
            p[2]=uint8_t(9+5*i);
            p[3]=uint8_t(29+i);
            p[4]=uint8_t(2+4*i);
            p[5]=uint8_t(2024+i);
            p[6]=uint8_t((2024+i)>>8);
            p[16]=uint8_t(83+33*i);
            p[17]=p[18]=p[19]=0;
            p[20]=uint8_t(0xd6+i);
            p[21]=0x41;
        }
        sums();
    }
    void MemoryRead8(unsigned bar,uint32_t pos,uint8_t *v) {
        assert(command==2 && bar==1 && pos>=base && pos<base+4096);
        assert(regs.at(0x58c)==0x30006 && regs.at(0x584)==0x80100808);
        assert(pos-base+regs.at(0xe0)==start+reads && reads<bytes.size());
        *v=bytes[reads++];
        if (reads==invalidateCommand) regs.at(0x58c)=0;
    }
    void MemoryWrite32(unsigned bar,uint32_t pos,uint32_t v) {
        assert(bar==1 && command==2 && pos==0xe0 && !(v&4095) && v<=0xf000);
        assert(writes.size()<9);
        writes.push_back(v);
        if (writes.size()!=failWrite) regs.at(pos)=v;
    }
};

static void testService() {
    using R=cal::ServiceRecord;
    const uint64_t flag=R::hasTemperature;
    uint8_t f[22]{};
    auto data=[&](uint32_t bits, unsigned count=1) {
        f[16]=uint8_t(count);
        f[17]=uint8_t(count>>8);
        for (unsigned i=0;i<4;++i) f[18+i]=uint8_t(bits>>(8*i));
        return R::read(f);
    };
    auto when=[&](unsigned year,unsigned m,unsigned d,unsigned h=23,unsigned minute=59,unsigned s=59) {
        f[0]=uint8_t(s);
        f[1]=uint8_t(minute);
        f[2]=uint8_t(h);
        f[3]=uint8_t(d);
        f[4]=uint8_t(m);
        f[5]=uint8_t(year);
        f[6]=uint8_t(year>>8);
        return R::read(f).clock;
    };
    assert(!data(0,0).readings && !data(0xffffffff,0xffff).readings);
    assert(!data(0x41d60000,0).readings);
    assert(data(0,1).readings==(flag | uint64_t(1)<<32));
    assert(when(2000,2,29) && when(2024,2,29) && when(9999,12,31));
    assert(!when(0,10,31) && !when(10000,10,31) && !when(1900,2,29) &&
           !when(2100,2,29) && !when(2024,2,30) && !when(2024,2,0));
    assert(!when(2024,0,1) && !when(2024,13,1) && !when(2025,4,31) &&
           !when(2024,7,4,24) && !when(2024,7,4,23,60) && !when(2024,7,4,23,59,60));
    assert(when(2024,7,4,0,0,0));
    for (uint32_t bits:{0u,0x80000000u,0x00800000u,0x41d60000u,0xc2050000u,0x43480000u,0xc3480000u})
        assert(data(bits,0xfffe).readings==(flag | uint64_t(0xfffe)<<32 | bits));
    for (uint32_t bits:{1u,0x7fffffu,0x80000001u,0x7fc00000u,0x7f800000u,0xff800000u,
                        0x43480001u,0xc3480001u,0xffffffffu})
        assert(data(bits,123).readings==uint64_t(123)<<32);
    assert(data(0x41d60000,0).readings==(flag|0x41d60000u));
    assert(data(0x41d60000,0xffff).readings==(flag|0x41d60000u));

    // Every byte in the logical image outside these fields is excluded.
    auto before=R::read(f);
    for (unsigned i=7;i<16;++i) {
        f[i]^=0xff;
        const auto after=R::read(f);
        assert(before.clock==after.clock && before.readings==after.readings);
    }
    CalPort p;
    std::fill_n(p.bytes.begin()+260,98,0x42);
    std::fill_n(p.bytes.begin()+7824,82,0x42);
    p.sums();
    cal::Result r{};
    cal::load(&p,1,p,p.start,r);
    uint64_t out[PXIeCalibrationHistoryScalars]{};
    assert(r.ok() && r.encodeHistory(out,456));
    for (unsigned i=12;i<16;++i) assert(!out[i]);
    assert(!r.encodeHistory(out,0) && !r.encodeHistory(nullptr,456));
}

static void testCable() {
    auto run=[](unsigned revision, uint32_t a, uint32_t b, unsigned mask,
                bool blank=false,bool corrupt=false) {
        CalPort p;
        p.bytes[24]=uint8_t(revision);
        std::fill_n(p.bytes.begin()+128,32,0);
        for (unsigned i=0;i<4;++i) {
            p.bytes[128+i]=uint8_t(a>>(8*i));
            p.bytes[132+i]=uint8_t(b>>(8*i));
        }
        p.sums();
        if (corrupt) p.bytes[135]^=1;
        cal::Result r{};
        cal::load(&p,1,p,p.start,r);
        assert(r.ok()!=corrupt && r.cable.revision==(corrupt ? 0u:revision));
        assert(r.cable.channels==mask && r.cable.blank==blank);
        assert(r.image[24]==0 && std::all_of(r.image+128,r.image+160,[](auto v){return !v;}));
    };
    for (unsigned revision=0;revision<256;++revision)
        run(revision,0x3d800000,0xbd800000,(revision>=3 && revision<255) ? 3:0);
    run(3,0,0,0,true);
    run(3,0x3d800000,0,1);
    run(3,0xffffffff,0x3d800000,2);
    for (uint32_t bits:{1u,0x80000000u,0x7f800000u,0xff800000u,0x7fc00000u,0xffffffffu})
        run(3,bits,0,0);
    run(3,0x3d800000,0x3d800000,0,false,true);
}

int main(int argc,char **argv) {
    testCable();
    testService();
    unsigned tests=0;
    auto check=[&](CalPort &p,FailureCode error) {
        cal::Result r{};
        cal::load(&p,1,p,p.start,r);
        assert(r.error==error && r.ok()==(error==FailureCode::none));
        assert(r.count==p.reads && r.changes==p.writes.size());
        if (error!=FailureCode::busy && error!=FailureCode::restorePCI) assert(p.command==0);
        if (error!=FailureCode::restorePage && !p.writes.empty()) assert(p.regs.at(0xe0)==0);
        uint64_t values[16]{};
        r.encode(values,456);
        assert(values[0]==PXIeStampAPI && values[1]==456 && values[2]==unsigned(error));
        uint64_t history[PXIeCalibrationHistoryScalars]{};
        const auto reads=p.reads;
        assert(r.encodeHistory(history,456)==r.ok() && p.reads==reads);
        if (r.ok()) {
            assert(history[2]==0x3d00c && history[12]==0x07e9061e0e1130ull &&
                   history[13]==0x1007441d70000ull && history[14]==0x07e8021d09102aull &&
                   history[15]==0x1005341d60000ull);
        } else {
            assert(!r.externalCal.clock && !r.externalCal.readings && !r.selfCal.clock && !r.selfCal.readings);
            for (auto v:history) assert(!v);
        }
        assert(!r.page(cal::pages));
        for (unsigned i=0;i<cal::length;++i) {
            bool numeric=(i>=388 && i<7816) || i>=8040;
            assert(r.image[i]==((r.ok() && numeric) ? p.bytes[i] : 0));
        }
        if (r.ok()) {
            assert(values[7]==7 && values[8]==63 && !values[9]);
            for (unsigned i=0;i<cal::pages;++i)
                assert(r.page(i)==r.image+i*cal::bytesPerPage);
            for (unsigned i=10;i<16;++i) assert((values[i]>>16)==(values[i]&65535));
            if (argc==2 && p.start==0x2004) {
                FILE *f=std::fopen(argv[1],"wb");
                assert(f && std::fwrite(values,sizeof(values),1,f)==1);
                assert(std::fwrite(r.image,sizeof(r.image),1,f)==1);
                assert(std::fwrite(history,sizeof(history),1,f)==1 && std::fclose(f)==0);
            }
        } else assert(!r.page(0));
        auto now=p.time;
        cal::load(&p,1,p,p.start,r);
        assert(p.time==now && p.reads==r.count && r.error==error);
        ++tests;
    };
    Survey s{};
    s.restoredPCI=true; s.caps.error=topaz::inventory::Error::none;
    s.caps.nodes=4; s.caps.reads=148; s.caps.table.crc=0x625f;
    assert(cal::baseOf(s)==cal::missing);
    auto i=Table::index(0x46);
    s.caps.table.present=1u<<i;
    assert(cal::baseOf(s)==0);
    s.caps.table.fields[i]=0x4000;
    assert(cal::baseOf(s)==0x4000);
    ++s.caps.table.crc;
    assert(cal::baseOf(s)==cal::missing);
    for (auto start:{0x1000u,0x2004u,0x3000u,0x5ffcu,0x9000u}) {
        CalPort p; p.start=start; check(p,FailureCode::none);
        assert(p.writes.front()==(start&~4095u) && !p.writes.back());
    }
    {
        CalPort p; p.start=0x500; check(p,FailureCode::none);
        assert(p.reads==0x7000 && p.writes.size()==8);
        for (unsigned i=0;i<7;++i) assert(p.writes[i]==((i+1)<<12));
        assert(p.writes.back()==0);
    }
    for (unsigned addr:{0x584u,0x58cu}) {
        CalPort p; p.start=0x500; p.badRead=addr;
        check(p,FailureCode::command); assert(!p.reads && p.writes.empty());
    }
    for (unsigned n=1;n<=8;++n) {
        CalPort p; p.start=0x500; p.failWrite=n;
        check(p,n==8?FailureCode::restorePage:FailureCode::select);
        assert(p.reads==4096*n-0x500 || (n==8 && p.reads==0x7000));
    }
    { CalPort p; p.start=0x500; p.invalidateCommand=2816; check(p,FailureCode::command);
      assert(p.reads==2816 && p.writes.empty()); }
    for (auto start:{0u,0x4fcu,0x501u,0x504u,0xffcu,0x1201u,0x9004u,0xffffffffu}) {
        CalPort p; p.start=start; check(p,FailureCode::offset);
        assert(!p.reads && !p.time);
    }
    for (unsigned n=1;n<=9;++n) {
        CalPort p; p.failWrite=n;
        check(p,n==9?FailureCode::restorePage:FailureCode::select);
    }
    for (unsigned n:{0,0xc,0x448,0x20000,0xc0,0x100,0xe0,0x584,0x58c}) {
        CalPort p; p.badRead=n;
        check(p,n==0xc0 || n==0x100 || n==0xe0 ? FailureCode::aperture :
                n==0x584 || n==0x58c ? FailureCode::command : FailureCode::identity);
        assert(!p.reads && p.writes.empty());
    }
    for (const auto &a:cal::sections) {
        CalPort p; p.bytes[a.end-1]^=1; check(p,FailureCode::checksum);
    }
    { CalPort p; p.command=4; check(p,FailureCode::busy); }
    { CalPort p; p.badDecode=true; check(p,FailureCode::decode); }
    { CalPort p; p.badRestore=true; check(p,FailureCode::restorePCI); }
    { CalPort p; p.bytes.fill(0); check(p,FailureCode::uniform); }
    { CalPort p; p.interval=900; check(p,FailureCode::timeout); }
    { CalPort p; p.invalidateCommand=4092; check(p,FailureCode::command); }
    { CalPort p; p.invalidateCommand=cal::length; check(p,FailureCode::restorePage); }
    std::printf("Calibration: %u cases, fixed aperture, read only, six checks and redaction\n",tests);
}
