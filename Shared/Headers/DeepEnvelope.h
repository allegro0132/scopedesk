#pragma once
#include <stdbool.h>
#include <stdint.h>
#include "RollingRing.h"

// Host only. At 2.5 GS/s an onboard record stores CH0[n,n+1] CH1[n,n+1] in
// each 64-bit group. Below that rate the inputs alternate as in the rolling
// stream: CH0[n] CH1[n] CH0[n+1] CH1[n+1]. Produce the same tiles for all, so
// one page and one plot can show any source. The width is a multiple of two.
// Returns the OR of all words. Its low six bits are zero in a valid record.
static inline __attribute__((always_inline)) uint16_t PXIeDeepTiles(const int16_t *src,PXIeRollingTile *tiles,
                                                                    uint32_t count,uint32_t width,const uint32_t divided) {
    uint16_t bits=0;
    for (uint32_t i=0;i<count;++i) {
        int16_t a=INT16_MAX,b=INT16_MIN,c=INT16_MAX,d=INT16_MIN;
        int32_t s=0,t=0,u=0,v=0;
        for (uint32_t j=0;j<width*2;j+=4) {
            const int16_t x0=src[j],x1=src[j+1+divided],y0=src[j+2-divided],y1=src[j+3];
            const int32_t m0=x0>>6,m1=x1>>6,n0=y0>>6,n1=y1>>6;
            bits=(uint16_t)(bits|x0|x1|y0|y1);
            s+=m0+m1; t+=n0+n1;
            u+=m0*m0+m1*m1; v+=n0*n0+n1*n1;
            if (x0<a) a=x0;
            if (x1<a) a=x1;
            if (x0>b) b=x0;
            if (x1>b) b=x1;
            if (y0<c) c=y0;
            if (y1<c) c=y1;
            if (y0>d) d=y0;
            if (y1>d) d=y1;
        }
        tiles[i].lo0=a>>6; tiles[i].hi0=b>>6;
        tiles[i].lo1=c>>6; tiles[i].hi1=d>>6;
        tiles[i].sum0=s; tiles[i].sum1=t;
        tiles[i].squares0=u; tiles[i].squares1=v;
        tiles[i].first0=src[0]>>6; tiles[i].first1=src[2-divided]>>6;
        src+=width*2;
    }
    return bits;
}
static inline uint16_t PXIeDeepEnvelope(const int16_t *src,PXIeRollingTile *tiles,uint32_t count,uint32_t width,bool divided) {
    return divided ? PXIeDeepTiles(src,tiles,count,width,1):PXIeDeepTiles(src,tiles,count,width,0);
}
