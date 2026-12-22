// Input is one verified, full-rate four-column record from verify_lane_order.py.
// Only the tails contribute. No product crosses a block boundary.
#include <cmath>
#include <cstdint>
#include <cstdio>

namespace {
constexpr unsigned groups = 2639936;
constexpr unsigned width = 16384;
constexpr unsigned blocks = 48;
constexpr unsigned margin = blocks * width;
static_assert(2 * margin < groups);
struct Row {
    int16_t code[4];
};
struct Correlation {
    int64_t x=0,y=0,xx=0,yy=0,xy=0,n=0;
    void add(int64_t a,int64_t b) {
        x+=a; y+=b; xx+=a*a; yy+=b*b; xy+=a*b; ++n;
    }
    double value() const {
        const auto u=n*xx-x*x,v=n*yy-y*y;
        if (!u || !v) return NAN;
        return double(n*xy-x*y)/std::sqrt(double(u)*double(v));
    }
};
void measure(unsigned window,const Row *data,unsigned a,unsigned b) {
    Correlation zero,next,prior;
    for (unsigned i=0;i<width;++i) {
        zero.add(data[i].code[a],data[i].code[b]);
        if (i) {
            next.add(data[i].code[a],data[i-1].code[b]);
            prior.add(data[i-1].code[a],data[i].code[b]);
        }
    }
    std::printf("%u %u%u %.17g %.17g %.17g\n",window,a,b,zero.value(),next.value(),prior.value());
}
}
int main() {
    Row data[width];
    uint8_t buf[width*8];
    unsigned window=0;
    for (unsigned group=0;group<groups;) {
        unsigned n=width;
        if (group>=margin && group<groups-margin && group+width>groups-margin)
            n=groups-margin-group;
        if (std::fread(buf,8,n,stdin)!=n) return 2;
        for (unsigned i=0;i<n*4;++i) {
            unsigned word=unsigned(buf[2*i])|(unsigned(buf[2*i+1])<<8);
            if (word&63) return 3;
            data[i/4].code[i%4]=int16_t(int(word>>6)-(word>>15?1024:0));
        }
        if (group<margin || group>=groups-margin) {
            if (n!=width) return 4;
            measure(window,data,0,1);
            measure(window,data,2,3);
            measure(window,data,0,2);
            measure(window,data,1,3);
            ++window;
        }
        group+=n;
    }
    return window==2*blocks && std::getc(stdin)==EOF && !std::ferror(stdin) ? 0:5;
}
