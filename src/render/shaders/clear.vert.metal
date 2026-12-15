#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct vertexOutput_0
{
    float4 output_0 [[position]];
};

struct vertexInput_0
{
    float3 pos_0 [[attribute(0)]];
};

[[vertex]] vertexOutput_0 vsMain(vertexInput_0 _S1 [[stage_in]])
{
    vertexOutput_0 _S2 = { float4(_S1.pos_0.xy, 1.0f, 1.0f) };
    return _S2;
}

