#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct pixelInput_0
{
    float4 color_0 [[user(TEXCOORD)]];
    float2 st0_0 [[user(TEXCOORD_1)]];
    float2 st1_0 [[user(TEXCOORD_2)]];
    float clip_0 [[user(TEXCOORD_3)]];
    float3 local_0 [[user(TEXCOORD_4)]];
};

[[fragment]] pixelOutput_0 fsMain(pixelInput_0 _S1 [[stage_in]], float4 pos_0 [[position]])
{
    pixelOutput_0 _S2 = { float4(pos_0.z, 0.0f, 0.0f, 1.0f) };
    return _S2;
}

