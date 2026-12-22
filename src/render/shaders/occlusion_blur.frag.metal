#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct OcclusionUniforms_0
{
    float4 view_0;
    float4 lens_0;
    float2 range_0;
    float radius_0;
    float strength_0;
    float2 depthTexel_0;
    float2 texel_0;
    float2 along_0;
    float2 unused_0;
};

struct KernelContext_0
{
    OcclusionUniforms_0 constant* u_0;
    texture2d<float, access::sample> depths_texture_0;
    sampler depths_sampler_0;
    texture2d<float, access::sample> occlusion_texture_0;
    sampler occlusion_sampler_0;
};

float depthAt_0(float2 uv_0, KernelContext_0 thread* kernelContext_0)
{
    return ((kernelContext_0->depths_texture_0).sample((kernelContext_0->depths_sampler_0), (uv_0), level((0.0f)))).x;
}

bool counts_0(float z_0)
{
    bool _S1;
    if(0.30000001192092896f < z_0)
    {
        _S1 = z_0 < 1.0f;
    }
    else
    {
        _S1 = false;
    }
    return _S1;
}

float distanceOf_0(float z_1, KernelContext_0 thread* kernelContext_1)
{
    return kernelContext_1->u_0->range_0.y / (2.0f * z_1 - 1.0f + kernelContext_1->u_0->range_0.x);
}

float2 slope_0(float2 uv_1, float z_2, KernelContext_0 thread* kernelContext_2)
{
    float2 d_0 = kernelContext_2->u_0->depthTexel_0;
    float2 _S2 = float2(kernelContext_2->u_0->depthTexel_0.x, 0.0f);
    float _S3 = depthAt_0(uv_1 - _S2, kernelContext_2);
    float l_0 = z_2 - _S3;
    float _S4 = depthAt_0(uv_1 + _S2, kernelContext_2);
    float r_0 = _S4 - z_2;
    float2 _S5 = float2(0.0f, d_0.y);
    float _S6 = depthAt_0(uv_1 - _S5, kernelContext_2);
    float t_0 = z_2 - _S6;
    float _S7 = depthAt_0(uv_1 + _S5, kernelContext_2);
    float b_0 = _S7 - z_2;
    float _S8;
    if((abs(l_0)) < (abs(r_0)))
    {
        _S8 = l_0;
    }
    else
    {
        _S8 = r_0;
    }
    float _S9;
    if((abs(t_0)) < (abs(b_0)))
    {
        _S9 = t_0;
    }
    else
    {
        _S9 = b_0;
    }
    return float2(_S8, _S9);
}

float unitsPerDepth_0(float dist_0, KernelContext_0 thread* kernelContext_3)
{
    return 2.0f * dist_0 * dist_0 / abs(kernelContext_3->u_0->range_0.y);
}

float same_0(float off_0, float dist_1, KernelContext_0 thread* kernelContext_4)
{
    float _S10 = abs(off_0);
    float _S11 = unitsPerDepth_0(dist_1, kernelContext_4);
    return saturate(1.0f - _S10 * _S11 / (0.10000000149011612f * kernelContext_4->u_0->radius_0 + 0.0099999997764825821f * dist_1));
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], OcclusionUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> depths_texture_1 [[texture(0)]], sampler depths_sampler_1 [[sampler(0)]], texture2d<float, access::sample> occlusion_texture_1 [[texture(1)]], sampler occlusion_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_5;
    (&kernelContext_5)->u_0 = u_1;
    (&kernelContext_5)->depths_texture_0 = depths_texture_1;
    (&kernelContext_5)->depths_sampler_0 = depths_sampler_1;
    (&kernelContext_5)->occlusion_texture_0 = occlusion_texture_1;
    (&kernelContext_5)->occlusion_sampler_0 = occlusion_sampler_1;
    float2 uv_2 = pos_0.xy * u_1->texel_0;
    float _S12 = depthAt_0(uv_2, &kernelContext_5);
    if(!counts_0(_S12))
    {
        pixelOutput_0 _S13 = { float4(int4(int(1)) ) };
        return _S13;
    }
    float _S14 = distanceOf_0(_S12, &kernelContext_5);
    float2 _S15 = slope_0(uv_2, _S12, &kernelContext_5);
    float _S16 = dot(_S15, (&kernelContext_5)->u_0->along_0);
    int i_0 = int(-3);
    float sum_0 = 0.0f;
    float all_0 = 0.0f;
    for(;;)
    {
        if(i_0 <= int(3))
        {
        }
        else
        {
            break;
        }
        float _S17 = float(i_0);
        float2 at_0 = uv_2 + float2(_S17)  * (&kernelContext_5)->u_0->along_0 * u_1->texel_0;
        float _S18 = depthAt_0(at_0, &kernelContext_5);
        float _S19 = float(int(4) - abs(i_0));
        float _S20;
        if(counts_0(_S18))
        {
            float _S21 = same_0(_S18 - _S12 - _S17 * _S16, _S14, &kernelContext_5);
            _S20 = _S21;
        }
        else
        {
            _S20 = 0.0f;
        }
        float w_0 = _S19 * _S20;
        float sum_1 = sum_0 + w_0 * (((&kernelContext_5)->occlusion_texture_0).sample(((&kernelContext_5)->occlusion_sampler_0), (at_0), level((0.0f)))).x;
        float all_1 = all_0 + w_0;
        i_0 = i_0 + int(1);
        sum_0 = sum_1;
        all_0 = all_1;
    }
    pixelOutput_0 _S22 = { float4((sum_0 / max(all_0, 9.9999997473787516e-05f)))  };
    return _S22;
}

