#include <metal_stdlib>
using namespace metal;
#pragma clang fp contract(off)

// Transforms between D65 primaries, derived from the xy chromaticities.
// Preserve signed scene values through the shoulder and the first matrix.
// Only the SDR look's own encoded domain is bounded here.
inline float3 encodeLookRGB(float3 p3) {
    float3 rgb = float3(
        1.2249401763f*p3.r - .2249401763f*p3.g,
        1.0420569547f*p3.g - .0420569547f*p3.r,
        1.0982736001f*p3.b - .0196375546f*p3.r - .0786360456f*p3.g);
    rgb = clamp(rgb, 0.f, 1.f);
    return select(1.055f*pow(rgb, float3(1.f/2.4f))-.055f,
                  12.92f*rgb, rgb <= .0031308f);
}

inline float3 decodeLookRGB(float3 code) {
    code = clamp(code, 0.f, 1.f);
    float3 rgb = select(pow((code+.055f)/1.055f, float3(2.4f)),
                        code/12.92f, code <= .04045f);
    return float3(
        .8224619687f*rgb.r + .1775380313f*rgb.g,
        .0331941989f*rgb.r + .9668058011f*rgb.g,
        .0170826307f*rgb.r + .0723974407f*rgb.g + .9105199286f*rgb.b);
}

kernel void finishSRGB(texture2d<half,access::read> src [[texture(0)]],
                       texture2d<half,access::write> dst [[texture(1)]],
                       device const packed_float3* lut [[buffer(0)]],
                       constant float4* domain [[buffer(1)]],
                       uint2 p [[thread_position_in_grid]]) {
    // Apply the same highlight shoulder as in the linear 65³ path.
    float3 v = float3(src.read(p).rgb);
    float m = max(v.x,max(v.y,v.z));
    if (m > .75f) {
        float t = (m-.75f)*4.f;
        v *= (1.f-.25f*(1.f+2.f*t)/(1.f+3.f*t*(1.f+t)))/m;
    }
    uint n = uint(domain[0].w);
    float3 u = (encodeLookRGB(v)-domain[0].xyz)/domain[1].xyz;
    float3 f = clamp(u,0.f,1.f)*float(n-1);
    uint3 lo = min(uint3(f),uint3(n-2));
    f -= float3(lo);
    // Walk along the three axes in descending order of fractional coordinate.
    uint i=0,j=1,k=2;
    if (f[i]<f[j]) { uint t=i; i=j; j=t; }
    if (f[j]<f[k]) { uint t=j; j=k; k=t; }
    if (f[i]<f[j]) { uint t=i; i=j; j=t; }
    uint3 stride = uint3(1,n,n*n);
    uint a = lo.x + n*(lo.y + n*lo.z);
    uint b = a + stride[i], c = b + stride[j], d = c + stride[k];
    float3 A = lut[a], B = lut[b], C = lut[c], D = lut[d];
    float3 code = A + (B-A)*f[i] + (C-B)*f[j] + (D-C)*f[k];
    dst.write(half4(half3(decodeLookRGB(code)),1),p);
}
