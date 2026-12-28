#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct AddUniforms_0
{
    float2 texel_0;
    float2 unused_0;
};

struct KernelContext_0
{
    AddUniforms_0 constant* u_0;
    texture2d<float, access::sample> mask_texture_0;
    sampler mask_sampler_0;
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], AddUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> mask_texture_1 [[texture(0)]], sampler mask_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->u_0 = u_1;
    (&kernelContext_0)->mask_texture_0 = mask_texture_1;
    (&kernelContext_0)->mask_sampler_0 = mask_sampler_1;
    float c_0 = ((mask_texture_1).sample((mask_sampler_1), (pos_0.xy * u_1->texel_0), level((0.0f)))).x;
    if(1.0f <= c_0)
    {
        discard_fragment();
    }
    pixelOutput_0 _S1 = { float4(c_0, c_0, c_0, 1.0f) };
    return _S1;
}

