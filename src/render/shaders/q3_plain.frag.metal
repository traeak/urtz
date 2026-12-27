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
    texture2d<float, access::sample> tex0_texture_0;
    sampler tex0_sampler_0;
    texture2d<float, access::sample> tex1_texture_0;
    sampler tex1_sampler_0;
};

[[fragment]] pixelOutput_0 fsPlain(pixelInput_0 _S1 [[stage_in]], float4 pos_0 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], texture2d<float, access::sample> tex1_texture_1 [[texture(1)]], sampler tex1_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_0)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_0)->tex1_texture_0 = tex1_texture_1;
    (&kernelContext_0)->tex1_sampler_0 = tex1_sampler_1;
    ;
    float4 _S2 = (((&kernelContext_0)->tex0_texture_0).sample(((&kernelContext_0)->tex0_sampler_0), (_S1.st0_0))) * _S1.color_0;
    ;
    pixelOutput_0 _S3 = { _S2 * (((&kernelContext_0)->tex1_texture_0).sample(((&kernelContext_0)->tex1_sampler_0), (_S1.st1_0))) };
    return _S3;
}

