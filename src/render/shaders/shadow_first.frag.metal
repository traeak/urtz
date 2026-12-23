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

struct KernelContext_0
{
    texture2d<float, access::sample> nearest_texture_0;
    sampler nearest_sampler_0;
};

[[fragment]] pixelOutput_0 fsMain(pixelInput_0 _S1 [[stage_in]], float4 pos_0 [[position]], texture2d<float, access::sample> nearest_texture_1 [[texture(0)]], sampler nearest_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->nearest_texture_0 = nearest_texture_1;
    (&kernelContext_0)->nearest_sampler_0 = nearest_sampler_1;
    float _S2 = pos_0.z;
    if(_S2 <= (((nearest_texture_1).sample((nearest_sampler_1), (pos_0.xy / float2(2048.0f) ), level((0.0f)))).x))
    {
        discard_fragment();
    }
    pixelOutput_0 _S3 = { float4(_S2, 0.0f, 0.0f, 1.0f) };
    return _S3;
}

