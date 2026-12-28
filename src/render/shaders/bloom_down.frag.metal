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
    if((bloom_1->threshold_0) < -1.0f)
    {
        pixelOutput_0 _S3 = { float4((((&kernelContext_1)->source_texture_0).sample(((&kernelContext_1)->source_sampler_0), (uv_1), level((0.0f)))).xyz, 0.0f) };
        return _S3;
    }
    float2 h_0 = float2(0.5f)  * bloom_1->texel_0;
    float _S4 = h_0.x;
    float _S5 = - _S4;
    float _S6 = h_0.y;
    float _S7 = - _S6;
    float3 _S8 = at_0(uv_1 + float2(_S5, _S7), &kernelContext_1);
    float3 _S9 = at_0(uv_1 + float2(_S4, _S7), &kernelContext_1);
    float3 _S10 = _S8 + _S9;
    float3 _S11 = at_0(uv_1 + float2(_S5, _S6), &kernelContext_1);
    float3 _S12 = _S10 + _S11;
    float3 _S13 = at_0(uv_1 + float2(_S4, _S6), &kernelContext_1);
    float3 inner_0 = _S12 + _S13;
    float _S14 = bloom_1->texel_0.x;
    float _S15 = - _S14;
    float _S16 = bloom_1->texel_0.y;
    float _S17 = - _S16;
    float3 _S18 = at_0(uv_1 + float2(_S15, _S17), &kernelContext_1);
    float3 _S19 = at_0(uv_1 + float2(_S14, _S17), &kernelContext_1);
    float3 _S20 = _S18 + _S19;
    float3 _S21 = at_0(uv_1 + float2(_S15, _S16), &kernelContext_1);
    float3 _S22 = _S20 + _S21;
    float3 _S23 = at_0(uv_1 + float2(_S14, _S16), &kernelContext_1);
    float3 corners_0 = _S22 + _S23;
    float3 _S24 = at_0(uv_1 + float2(0.0f, _S17), &kernelContext_1);
    float3 _S25 = at_0(uv_1 + float2(_S15, 0.0f), &kernelContext_1);
    float3 _S26 = _S24 + _S25;
    float3 _S27 = at_0(uv_1 + float2(_S14, 0.0f), &kernelContext_1);
    float3 _S28 = _S26 + _S27;
    float3 _S29 = at_0(uv_1 + float2(0.0f, _S16), &kernelContext_1);
    float3 _S30 = float3(0.125f) ;
    float3 _S31 = inner_0 * _S30 + corners_0 * float3(0.03125f)  + (_S28 + _S29) * float3(0.0625f) ;
    float3 _S32 = at_0(uv_1, &kernelContext_1);
    pixelOutput_0 _S33 = { float4(_S31 + _S32 * _S30, 0.0f) };
    return _S33;
}

