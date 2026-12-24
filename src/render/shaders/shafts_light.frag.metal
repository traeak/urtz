#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct ShaftUniforms_0
{
    float4 view_0;
    float4 sun_0;
    float2 slope_0;
    float2 texel_0;
    float2 center_0;
    float span_0;
    float strength_0;
    array<float4, int(3)> turn_0;
    float2 old_slope_0;
    float up_0;
    float down_0;
    float old_0;
};

struct KernelContext_0
{
    ShaftUniforms_0 constant* shafts_0;
    texture2d<float, access::sample> source_texture_0;
    sampler source_sampler_0;
    texture2d<float, access::sample> sky_texture_0;
    sampler sky_sampler_0;
};

bool outside_0(float2 uv_0, KernelContext_0 thread* kernelContext_0)
{
    bool _S1;
    if(any(uv_0 < (kernelContext_0->shafts_0->view_0.xy)))
    {
        _S1 = true;
    }
    else
    {
        _S1 = any((kernelContext_0->shafts_0->view_0.zw) < uv_0);
    }
    return _S1;
}

float3 at_0(float2 uv_1, KernelContext_0 thread* kernelContext_1)
{
    bool _S2 = outside_0(uv_1, kernelContext_1);
    if(_S2)
    {
        return float3(int3(int(0)) );
    }
    float3 c_0 = ((kernelContext_1->source_texture_0).sample((kernelContext_1->source_sampler_0), (uv_1), level((0.0f)))).xyz * float3(((kernelContext_1->sky_texture_0).sample((kernelContext_1->sky_sampler_0), (uv_1), level((0.0f)))).x) ;
    float3 _S3 = float3(max(c_0.x, max(c_0.y, c_0.z))) ;
    return c_0 * _S3 * _S3;
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], ShaftUniforms_0 constant* shafts_1 [[buffer(0)]], texture2d<float, access::sample> source_texture_1 [[texture(0)]], sampler source_sampler_1 [[sampler(0)]], texture2d<float, access::sample> sky_texture_1 [[texture(1)]], sampler sky_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_2;
    (&kernelContext_2)->shafts_0 = shafts_1;
    (&kernelContext_2)->source_texture_0 = source_texture_1;
    (&kernelContext_2)->source_sampler_0 = source_sampler_1;
    (&kernelContext_2)->sky_texture_0 = sky_texture_1;
    (&kernelContext_2)->sky_sampler_0 = sky_sampler_1;
    float2 uv_2 = pos_0.xy * shafts_1->texel_0;
    float2 d_0 = float2(0.25f)  * shafts_1->texel_0;
    float3 _S4 = at_0(uv_2 - d_0, &kernelContext_2);
    float3 _S5 = at_0(uv_2 + d_0, &kernelContext_2);
    float3 _S6 = _S4 + _S5;
    float _S7 = d_0.x;
    float _S8 = d_0.y;
    float3 _S9 = at_0(uv_2 + float2(_S7, - _S8), &kernelContext_2);
    float3 _S10 = _S6 + _S9;
    float3 _S11 = at_0(uv_2 + float2(- _S7, _S8), &kernelContext_2);
    float2 p_0 = float2(2.0f)  * (uv_2 - (&kernelContext_2)->shafts_0->view_0.xy) / ((&kernelContext_2)->shafts_0->view_0.zw - (&kernelContext_2)->shafts_0->view_0.xy) - float2(1.0f) ;
    float3 _S12 = float3(saturate((dot(normalize(float3(p_0.x * (&kernelContext_2)->shafts_0->slope_0.x, - p_0.y * (&kernelContext_2)->shafts_0->slope_0.y, 1.0f)), (&kernelContext_2)->shafts_0->sun_0.xyz) - 0.89999997615814209f) / 0.10000000149011612f)) ;
    pixelOutput_0 _S13 = { float4(float3(0.25f)  * (_S10 + _S11) * _S12 * _S12, 0.0f) };
    return _S13;
}

