#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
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

float4 onScene_0(float2 pos_0, KernelContext_0 thread* kernelContext_0)
{
    float3 c_0 = ((kernelContext_0->source_texture_0).sample((kernelContext_0->source_sampler_0), (pos_0 * kernelContext_0->bloom_0->texel_0), level((0.0f)))).xyz * float3(kernelContext_0->bloom_0->strength_0) ;
    float3 c_1 = c_0 / float3((1.0f + max(c_0.x, max(c_0.y, c_0.z)) / 0.5f)) ;
    return float4(max(c_1 + float3(((fract(52.982917785644531f * fract(dot(pos_0, float2(0.067110560834407806f, 0.0058371499180793762f)))) - 0.5f) / 255.0f))  * saturate(c_1 * float3(255.0f) ), float3(int3(int(0)) )), 0.0f);
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_1 [[position]], BloomUniforms_0 constant* bloom_1 [[buffer(0)]], texture2d<float, access::sample> source_texture_1 [[texture(0)]], sampler source_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_1;
    (&kernelContext_1)->bloom_0 = bloom_1;
    (&kernelContext_1)->source_texture_0 = source_texture_1;
    (&kernelContext_1)->source_sampler_0 = source_sampler_1;
    if(0.0f <= (bloom_1->threshold_0))
    {
        float4 _S1 = onScene_0(pos_1.xy, &kernelContext_1);
        pixelOutput_0 _S2 = { _S1 };
        return _S2;
    }
    float2 _S3 = float2(0.5f) ;
    float2 at_0 = pos_1.xy * (&kernelContext_1)->bloom_0->texel_0 / (&kernelContext_1)->bloom_0->from_0 - _S3;
    float2 t_0 = fract(at_0);
    float2 _S4 = floor(at_0);
    float2 _S5 = float2(2.0f) ;
    float2 _S6 = _S5 * t_0;
    float2 _S7 = float2(3.0f)  - _S6;
    float2 before_0 = (_S4 - _S3 + (_S5 - t_0) / _S7) * (&kernelContext_1)->bloom_0->from_0;
    float2 after_0 = (_S4 + float2(1.5f)  + t_0 / (float2(1.0f)  + _S6)) * (&kernelContext_1)->bloom_0->from_0;
    float2 w_0 = _S7 / float2(4.0f) ;
    float3 _S8 = float3(w_0.x) ;
    pixelOutput_0 _S9 = { float4(mix(mix((((&kernelContext_1)->source_texture_0).sample(((&kernelContext_1)->source_sampler_0), (after_0), level((0.0f)))).xyz, (((&kernelContext_1)->source_texture_0).sample(((&kernelContext_1)->source_sampler_0), (float2(before_0.x, after_0.y)), level((0.0f)))).xyz, _S8), mix((((&kernelContext_1)->source_texture_0).sample(((&kernelContext_1)->source_sampler_0), (float2(after_0.x, before_0.y)), level((0.0f)))).xyz, (((&kernelContext_1)->source_texture_0).sample(((&kernelContext_1)->source_sampler_0), (before_0), level((0.0f)))).xyz, _S8), float3(w_0.y) ) * float3((&kernelContext_1)->bloom_0->strength_0) , 0.0f) };
    return _S9;
}

