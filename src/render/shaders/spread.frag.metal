#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct SpreadUniforms_0
{
    float2 texel_0;
    float2 unused_0;
};

struct KernelContext_0
{
    SpreadUniforms_0 constant* u_0;
    texture2d<float, access::sample> scene_texture_0;
    sampler scene_sampler_0;
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], SpreadUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> scene_texture_1 [[texture(0)]], sampler scene_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->u_0 = u_1;
    (&kernelContext_0)->scene_texture_0 = scene_texture_1;
    (&kernelContext_0)->scene_sampler_0 = scene_sampler_1;
    pixelOutput_0 _S1 = { ((scene_texture_1).sample((scene_sampler_1), (pos_0.xy * u_1->texel_0), level((0.0f)))) };
    return _S1;
}

