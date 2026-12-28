#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct BloomUniforms_0
{
    float2 texel_0;
    float2 from_0;
    float4 view_0;
    float threshold_0;
    float strength_0;
    float2 unused_0;
};

struct KernelContext_0
{
    BloomUniforms_0 constant* bloom_0;
    texture2d<float, access::sample> source_texture_0;
    sampler source_sampler_0;
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], BloomUniforms_0 constant* bloom_1 [[buffer(0)]], texture2d<float, access::sample> source_texture_1 [[texture(0)]], sampler source_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->bloom_0 = bloom_1;
    (&kernelContext_0)->source_texture_0 = source_texture_1;
    (&kernelContext_0)->source_sampler_0 = source_sampler_1;
    float2 _S1 = pos_0.xy;
    float2 _S2 = float2(0.5f) ;
    float2 at_0 = _S1 * bloom_1->texel_0 / bloom_1->from_0 - _S2;
    float2 t_0 = fract(at_0);
    float2 _S3 = floor(at_0);
    float2 _S4 = float2(2.0f) ;
    float2 _S5 = _S4 * t_0;
    float2 _S6 = float2(3.0f)  - _S5;
    float2 before_0 = (_S3 - _S2 + (_S4 - t_0) / _S6) * bloom_1->from_0;
    float2 after_0 = (_S3 + float2(1.5f)  + t_0 / (float2(1.0f)  + _S5)) * bloom_1->from_0;
    float2 w_0 = _S6 / float2(4.0f) ;
    float3 _S7 = float3(w_0.x) ;
    float3 c_0 = mix(mix(((source_texture_1).sample((source_sampler_1), (after_0), level((0.0f)))).xyz, ((source_texture_1).sample((source_sampler_1), (float2(before_0.x, after_0.y)), level((0.0f)))).xyz, _S7), mix(((source_texture_1).sample((source_sampler_1), (float2(after_0.x, before_0.y)), level((0.0f)))).xyz, ((source_texture_1).sample((source_sampler_1), (before_0), level((0.0f)))).xyz, _S7), float3(w_0.y) ) * float3(bloom_1->strength_0) ;
    if((bloom_1->threshold_0) < 0.0f)
    {
        pixelOutput_0 _S8 = { float4(c_0, 0.0f) };
        return _S8;
    }
    float3 c_1 = c_0 / float3((1.0f + max(c_0.x, max(c_0.y, c_0.z)) / 0.5f)) ;
    pixelOutput_0 _S9 = { float4(max(c_1 + float3(((fract(52.982917785644531f * fract(dot(_S1, float2(0.067110560834407806f, 0.0058371499180793762f)))) - 0.5f) / 255.0f))  * saturate(c_1 * float3(255.0f) ), float3(int3(int(0)) )), 0.0f) };
    return _S9;
}

