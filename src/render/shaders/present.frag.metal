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
    float2 uv_0 [[user(TEXCOORD)]];
};

struct KernelContext_0
{
    texture2d<float, access::sample> scene_texture_0;
    sampler scene_sampler_0;
    texture2d<float, access::sample> ramp_texture_0;
    sampler ramp_sampler_0;
};

[[fragment]] pixelOutput_0 fsMain(pixelInput_0 _S1 [[stage_in]], float4 pos_0 [[position]], texture2d<float, access::sample> scene_texture_1 [[texture(0)]], sampler scene_sampler_1 [[sampler(0)]], texture2d<float, access::sample> ramp_texture_1 [[texture(1)]], sampler ramp_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->scene_texture_0 = scene_texture_1;
    (&kernelContext_0)->scene_sampler_0 = scene_sampler_1;
    (&kernelContext_0)->ramp_texture_0 = ramp_texture_1;
    (&kernelContext_0)->ramp_sampler_0 = ramp_sampler_1;
    ;
    float3 _S2 = float3(0.5f) ;
    float3 idx_0 = (floor((((&kernelContext_0)->scene_texture_0).sample(((&kernelContext_0)->scene_sampler_0), (_S1.uv_0))).xyz * float3(255.0f)  + _S2) + _S2) / float3(256.0f) ;
    float2 _S3 = float2(idx_0.x, 0.5f);
    ;
    float _S4 = (((&kernelContext_0)->ramp_texture_0).sample(((&kernelContext_0)->ramp_sampler_0), (_S3))).x;
    float2 _S5 = float2(idx_0.y, 0.5f);
    ;
    float _S6 = (((&kernelContext_0)->ramp_texture_0).sample(((&kernelContext_0)->ramp_sampler_0), (_S5))).y;
    float2 _S7 = float2(idx_0.z, 0.5f);
    ;
    pixelOutput_0 _S8 = { float4(_S4, _S6, (((&kernelContext_0)->ramp_texture_0).sample(((&kernelContext_0)->ramp_sampler_0), (_S7))).z, 1.0f) };
    return _S8;
}

