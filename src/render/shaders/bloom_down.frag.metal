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

float3 at_0(float2 uv_0, KernelContext_0 thread* kernelContext_0)
{
    float3 c_0 = ((kernelContext_0->source_texture_0).sample((kernelContext_0->source_sampler_0), (uv_0), level((0.0f)))).xyz;
    if((kernelContext_0->bloom_0->threshold_0) < 0.0f)
    {
        return c_0;
    }
    bool _S1;
    if(any(uv_0 < (kernelContext_0->bloom_0->view_0.xy)))
    {
        _S1 = true;
    }
    else
    {
        _S1 = any((kernelContext_0->bloom_0->view_0.zw) < uv_0);
    }
    if(_S1)
    {
        return float3(int3(int(0)) );
    }
    float3 _S2 = float3(saturate((max(c_0.x, max(c_0.y, c_0.z)) - kernelContext_0->bloom_0->threshold_0) / (1.0f - kernelContext_0->bloom_0->threshold_0))) ;
    return c_0 * _S2 * _S2;
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], BloomUniforms_0 constant* bloom_1 [[buffer(0)]], texture2d<float, access::sample> source_texture_1 [[texture(0)]], sampler source_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_1;
    (&kernelContext_1)->bloom_0 = bloom_1;
    (&kernelContext_1)->source_texture_0 = source_texture_1;
    (&kernelContext_1)->source_sampler_0 = source_sampler_1;
    float2 uv_1 = pos_0.xy * bloom_1->texel_0;
    float2 h_0 = float2(0.5f)  * bloom_1->texel_0;
    float _S3 = h_0.x;
    float _S4 = - _S3;
    float _S5 = h_0.y;
    float _S6 = - _S5;
    float3 _S7 = at_0(uv_1 + float2(_S4, _S6), &kernelContext_1);
    float3 _S8 = at_0(uv_1 + float2(_S3, _S6), &kernelContext_1);
    float3 _S9 = _S7 + _S8;
    float3 _S10 = at_0(uv_1 + float2(_S4, _S5), &kernelContext_1);
    float3 _S11 = _S9 + _S10;
    float3 _S12 = at_0(uv_1 + float2(_S3, _S5), &kernelContext_1);
    float3 inner_0 = _S11 + _S12;
    float _S13 = bloom_1->texel_0.x;
    float _S14 = - _S13;
    float _S15 = bloom_1->texel_0.y;
    float _S16 = - _S15;
    float3 _S17 = at_0(uv_1 + float2(_S14, _S16), &kernelContext_1);
    float3 _S18 = at_0(uv_1 + float2(_S13, _S16), &kernelContext_1);
    float3 _S19 = _S17 + _S18;
    float3 _S20 = at_0(uv_1 + float2(_S14, _S15), &kernelContext_1);
    float3 _S21 = _S19 + _S20;
    float3 _S22 = at_0(uv_1 + float2(_S13, _S15), &kernelContext_1);
    float3 corners_0 = _S21 + _S22;
    float3 _S23 = at_0(uv_1 + float2(0.0f, _S16), &kernelContext_1);
    float3 _S24 = at_0(uv_1 + float2(_S14, 0.0f), &kernelContext_1);
    float3 _S25 = _S23 + _S24;
    float3 _S26 = at_0(uv_1 + float2(_S13, 0.0f), &kernelContext_1);
    float3 _S27 = _S25 + _S26;
    float3 _S28 = at_0(uv_1 + float2(0.0f, _S15), &kernelContext_1);
    float3 _S29 = float3(0.125f) ;
    float3 _S30 = inner_0 * _S29 + corners_0 * float3(0.03125f)  + (_S27 + _S28) * float3(0.0625f) ;
    float3 _S31 = at_0(uv_1, &kernelContext_1);
    pixelOutput_0 _S32 = { float4(_S30 + _S31 * _S29, 0.0f) };
    return _S32;
}

