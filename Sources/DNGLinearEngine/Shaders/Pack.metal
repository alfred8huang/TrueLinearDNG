#include <metal_stdlib>
using namespace metal;
#pragma clang fp contract(off)

// The one display transfer and range limit in this path. GPU unorm conversion
// writes the packed BGR10A2 view of the encoder's l10r IOSurface directly.
kernel void packP3(texture2d<half,access::read> color [[texture(0)]],
                   texture2d<float,access::write> output [[texture(1)]],
                   constant uint2& origin [[buffer(0)]],
                   uint2 p [[thread_position_in_grid]]) {
    float3 x=clamp(float3(color.read(p).rgb),0.f,1.f);
    float3 code=select(1.055f*pow(x,float3(1.f/2.4f))-.055f,12.92f*x,x<=.0031308f);
    output.write(float4(code,1.f),p+origin);
}
