#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct ShaftUniforms_0
{
    float4 view_0;
    float4 sun_0;
    float2 slope_0;
    float2 texel_0;
    float2 center_0;
    float span_0;
    float strength_0;
};

struct KernelContext_0
{
    ShaftUniforms_0 constant* shafts_0;
    texture2d<float, access::sample> source_texture_0;
    sampler source_sampler_0;
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], ShaftUniforms_0 constant* shafts_1 [[buffer(0)]], texture2d<float, access::sample> source_texture_1 [[texture(0)]], sampler source_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->shafts_0 = shafts_1;
    (&kernelContext_0)->source_texture_0 = source_texture_1;
    (&kernelContext_0)->source_sampler_0 = source_sampler_1;
    float2 _S1 = pos_0.xy;
    float3 c_0 = ((source_texture_1).sample((source_sampler_1), (_S1 * shafts_1->texel_0), level((0.0f)))).xyz * float3((2.0f * shafts_1->strength_0)) ;
    float3 c_1 = c_0 / float3((1.0f + max(c_0.x, max(c_0.y, c_0.z)) / 0.34999999403953552f)) ;
    pixelOutput_0 _S2 = { float4(max(c_1 + float3(((fract(52.982917785644531f * fract(dot(_S1, float2(0.067110560834407806f, 0.0058371499180793762f)))) - 0.5f) / 255.0f))  * saturate(c_1 * float3(255.0f) ), float3(int3(int(0)) )), 0.0f) };
    return _S2;
}

