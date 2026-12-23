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
};

struct KernelContext_0
{
    ShaftUniforms_0 constant* shafts_0;
    texture2d<float, access::sample> source_texture_0;
    sampler source_sampler_0;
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

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], ShaftUniforms_0 constant* shafts_1 [[buffer(0)]], texture2d<float, access::sample> source_texture_1 [[texture(0)]], sampler source_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_1;
    (&kernelContext_1)->shafts_0 = shafts_1;
    (&kernelContext_1)->source_texture_0 = source_texture_1;
    (&kernelContext_1)->source_sampler_0 = source_sampler_1;
    float2 _S2 = pos_0.xy * shafts_1->texel_0 - shafts_1->center_0;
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
        float2 uv_1 = shafts_1->center_0 + _S2 * float2(exp(- (&kernelContext_1)->shafts_0->span_0 * float(i_0))) ;
        bool _S4 = outside_0(uv_1, &kernelContext_1);
        if(!_S4)
        {
            sum_0 = sum_0 + (((&kernelContext_1)->source_texture_0).sample(((&kernelContext_1)->source_sampler_0), (uv_1), level((0.0f)))).xyz;
        }
        i_0 = i_0 + int(1);
    }
    pixelOutput_0 _S5 = { float4(sum_0 / float3(6.0f) , 0.0f) };
    return _S5;
}

