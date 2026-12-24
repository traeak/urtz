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
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], ShaftUniforms_0 constant* shafts_1 [[buffer(0)]], texture2d<float, access::sample> source_texture_1 [[texture(0)]], sampler source_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->shafts_0 = shafts_1;
    (&kernelContext_0)->source_texture_0 = source_texture_1;
    (&kernelContext_0)->source_sampler_0 = source_sampler_1;
    float2 away_0 = pos_0.xy * shafts_1->texel_0 - shafts_1->center_0;
    float2 _S1 = float2(0.5f) ;
    float2 part_0 = (clamp(shafts_1->center_0, shafts_1->view_0.xy + _S1 * shafts_1->texel_0, shafts_1->view_0.zw - _S1 * shafts_1->texel_0) - shafts_1->center_0) / select(away_0, float2(1.0f, 1.0f), (abs(away_0)) < (float2(9.9999997473787516e-06f) ));
    float _S2 = saturate(max(part_0.x, part_0.y));
    float3 _S3 = float3(int3(int(0)) );
    int i_0 = int(0);
    float3 sum_0 = _S3;
    for(;;)
    {
        if(i_0 < int(6))
        {
        }
        else
        {
            break;
        }
        float3 sum_1 = sum_0 + (((&kernelContext_0)->source_texture_0).sample(((&kernelContext_0)->source_sampler_0), (shafts_1->center_0 + away_0 * float2(max(exp(- (&kernelContext_0)->shafts_0->span_0 * float(i_0)), _S2)) ), level((0.0f)))).xyz;
        i_0 = i_0 + int(1);
        sum_0 = sum_1;
    }
    pixelOutput_0 _S4 = { float4(sum_0 / float3(6.0f) , 0.0f) };
    return _S4;
}

