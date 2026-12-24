#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
float most_0(float3 c_0)
{
    return max(c_0.x, max(c_0.y, c_0.z));
}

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
    texture2d<float, access::sample> shown_texture_0;
    sampler shown_sampler_0;
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], ShaftUniforms_0 constant* shafts_1 [[buffer(0)]], texture2d<float, access::sample> source_texture_1 [[texture(0)]], sampler source_sampler_1 [[sampler(0)]], texture2d<float, access::sample> shown_texture_1 [[texture(1)]], sampler shown_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->shafts_0 = shafts_1;
    (&kernelContext_0)->source_texture_0 = source_texture_1;
    (&kernelContext_0)->source_sampler_0 = source_sampler_1;
    (&kernelContext_0)->shown_texture_0 = shown_texture_1;
    (&kernelContext_0)->shown_sampler_0 = shown_sampler_1;
    float2 uv_0 = pos_0.xy * shafts_1->texel_0;
    float3 _S1 = float3(int3(int(0)) );
    float3 now_0;
    if(0.0f < (shafts_1->strength_0))
    {
        float3 now_1 = (((&kernelContext_0)->source_texture_0).sample(((&kernelContext_0)->source_sampler_0), (uv_0), level((0.0f)))).xyz * float3((2.0f * shafts_1->strength_0)) ;
        now_0 = now_1 / float3((1.0f + most_0(now_1) / 0.34999999403953552f)) ;
    }
    else
    {
        now_0 = _S1;
    }
    float3 old_1;
    if(0.0f < ((&kernelContext_0)->shafts_0->old_0))
    {
        float2 _S2 = float2(1.0f) ;
        float2 p_0 = float2(2.0f)  * (uv_0 - (&kernelContext_0)->shafts_0->view_0.xy) / ((&kernelContext_0)->shafts_0->view_0.zw - (&kernelContext_0)->shafts_0->view_0.xy) - _S2;
        float3 way_0 = float3(p_0.x * (&kernelContext_0)->shafts_0->slope_0.x, - p_0.y * (&kernelContext_0)->shafts_0->slope_0.y, 1.0f);
        float _S3 = dot((&kernelContext_0)->shafts_0->turn_0[int(0)].xyz, way_0);
        float _S4 = dot((&kernelContext_0)->shafts_0->turn_0[int(1)].xyz, way_0);
        float _S5 = dot((&kernelContext_0)->shafts_0->turn_0[int(2)].xyz, way_0);
        if(0.05000000074505806f < _S5)
        {
            float2 at_0 = float2(_S3, _S4) / float2(_S5)  / (&kernelContext_0)->shafts_0->old_slope_0;
            float2 _S6 = max(abs(at_0) - _S2, float2(int2(int(0)) ));
            float2 _S7 = float2(0.5f) ;
            float2 edge_0 = _S7 * shafts_1->texel_0;
            old_1 = (((&kernelContext_0)->shown_texture_0).sample(((&kernelContext_0)->shown_sampler_0), (clamp(mix((&kernelContext_0)->shafts_0->view_0.xy, (&kernelContext_0)->shafts_0->view_0.zw, _S7 + _S7 * at_0 * float2(1.0f, -1.0f)), (&kernelContext_0)->shafts_0->view_0.xy + edge_0, (&kernelContext_0)->shafts_0->view_0.zw - edge_0)), level((0.0f)))).xyz * float3(saturate(1.0f - 2.0f * max(_S6.x, _S6.y))) ;
        }
        else
        {
            old_1 = _S1;
        }
    }
    else
    {
        old_1 = _S1;
    }
    float _S8;
    if((most_0(old_1)) < (most_0(now_0)))
    {
        _S8 = (&kernelContext_0)->shafts_0->up_0;
    }
    else
    {
        _S8 = (&kernelContext_0)->shafts_0->down_0;
    }
    pixelOutput_0 _S9 = { float4(mix(old_1, now_0, float3(_S8) ), 0.0f) };
    return _S9;
}

