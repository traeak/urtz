#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct FSUniforms_0
{
    float4 color_0;
};

[[fragment]] pixelOutput_0 fsMain(FSUniforms_0 constant* fs_0 [[buffer(0)]])
{
    pixelOutput_0 _S1 = { fs_0->color_0 };
    return _S1;
}

