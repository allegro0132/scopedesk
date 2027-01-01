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

// One physical input at a nominal 5 GS/s. The low two bits of order
// name the first raw DMA column, then two bits per successive sample.
// first can begin midway through a transfer. A full group's extrema and
// moments are invariant under permutation, so long spans scan linearly.
static inline void PXIeQuadEnvelope(const int16_t *src,PXIeRollingTile *tiles,
                                    uint32_t first,uint32_t count,uint32_t width,uint32_t input,uint32_t order) {
    if (!width || width>4096 || input>1) return;
    const bool complete=((first|width)&3u)==0;
    for (uint32_t i=0;i<count;++i,first+=width) {
        int32_t sum=0,power=0;
        int16_t lo=INT16_MAX,hi=INT16_MIN;
        const int16_t head=src[(first&~3u)+((order>>(2*(first&3u)))&3u)]>>6;
        for (uint32_t j=0;j<width;++j) {
            const uint32_t t=first+j;
            const uint32_t col=complete ? t:(t&~3u)+((order>>(2*(t&3u)))&3u);
            const int16_t x=src[col]>>6;
            sum+=x;power+=x*x;
            if (x<lo) lo=x;
            if (x>hi) hi=x;
        }
        PXIeRollingTile tile={0,0,0,0,0,0,0,0,0,0};
        if (input) {
            tile.lo1=lo;tile.hi1=hi;tile.first1=head;tile.sum1=sum;tile.squares1=power;
        } else {
            tile.lo0=lo;tile.hi0=hi;tile.first0=head;tile.sum0=sum;tile.squares0=power;
        }
        tiles[i]=tile;
    }
}
