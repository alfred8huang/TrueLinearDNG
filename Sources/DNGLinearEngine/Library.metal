// A host's release settings must never silently switch this pipeline to fast
// FP32 intrinsics. SwiftPM callers without precise Metal flags get the same
// sources compiled once per engine with explicit safe/precise options.
#if defined(__FAST_MATH__) || defined(__RELAXED_MATH__) || defined(__METAL_MATH_FP32_FUNCTIONS_FAST__)
#include <metal_stdlib>
kernel void requiresPreciseCompilation(uint tid [[thread_position_in_grid]]) { (void)tid; }
#else
#include "Shaders/Reconstruction.metal"
#include "Shaders/Pack.metal"
#include "Shaders/EncodedSRGB.metal"
#endif
