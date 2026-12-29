#pragma once
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#if defined(__aarch64__) && !defined(DNG_SCALAR_ONLY)
#include <arm_neon.h>
#endif

typedef struct {
    float lo, hi;
    size_t negative, aboveOne;
} RawRange;

static inline RawRange raw_range(void) {
    return (RawRange){INFINITY, -INFINITY, 0, 0};
}

// Return the first invalid component in this strip, or 4 * count on success.
static inline size_t raw_scalar(const float *buf, size_t count, RawRange *range) {
    double lo=range->lo, hi=range->hi;
    size_t negative=range->negative, aboveOne=range->aboveOne;
    size_t i=0;
    for(;i<4*count;i++) {
        float v=buf[i];
        if(!isfinite(v) || (i%4==3 && v!=1.0f)) break;
        if(i%4==3) continue;
        lo=fmin(lo,v);
        hi=fmax(hi,v);
        negative+=v<0;
        aboveOne+=v>1;
    }
    *range=(RawRange){(float)lo,(float)hi,negative,aboveOne};
    return i;
}

static inline size_t raw_validate(const float *buf, size_t count, RawRange *range) {
    size_t i=0;
#if defined(__aarch64__) && !defined(DNG_SCALAR_ONLY)
    if(count>=4 && count<=UINT32_MAX/3) {
        float32x4_t lo=vdupq_n_f32(range->lo), hi=vdupq_n_f32(range->hi);
        uint32x4_t neg=vdupq_n_u32(0), high=neg, bad=neg;
        const float32x4_t zero=vdupq_n_f32(0), one=vdupq_n_f32(1);
        for(;i+4<=count;i+=4) {
            float32x4x4_t p=vld4q_f32(buf+4*i);
            bad=vorrq_u32(bad,vmvnq_u32(vceqq_f32(p.val[3],one)));
            for(int c=0;c<3;c++) {
                float32x4_t v=p.val[c];
                uint32x4_t bits=vreinterpretq_u32_f32(vabsq_f32(v));
                bad=vorrq_u32(bad,vcgeq_u32(bits,vdupq_n_u32(0x7f800000u)));
                lo=vminq_f32(lo,v);
                hi=vmaxq_f32(hi,v);
                // Comparisons produce 0 or UINT32_MAX. Subtraction counts true lanes.
                neg=vsubq_u32(neg,vcltq_f32(v,zero));
                high=vsubq_u32(high,vcgtq_f32(v,one));
            }
        }
        // Preserve the original failure offset and statistics up to the first error.
        if(vmaxvq_u32(bad)) return raw_scalar(buf,count,range);
        range->lo=vminvq_f32(lo);
        range->hi=vmaxvq_f32(hi);
        range->negative+=vaddvq_u32(neg);
        range->aboveOne+=vaddvq_u32(high);
    }
#endif
    return 4*i+raw_scalar(buf+4*i,count-i,range);
}
