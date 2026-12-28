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
    int each_0;
    int smallest_0;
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

float unitsPerDepth_0(float dist_0, KernelContext_0 thread* kernelContext_2)
{
    return 2.0f * dist_0 * dist_0 / abs(kernelContext_2->u_0->range_0.y);
}

float same_0(float off_0, float dist_1, KernelContext_0 thread* kernelContext_3)
{
    float _S2 = abs(off_0);
    float _S3 = unitsPerDepth_0(dist_1, kernelContext_3);
    return saturate(1.0f - _S2 * _S3 / (0.10000000149011612f * kernelContext_3->u_0->radius_0 + 0.0099999997764825821f * dist_1));
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], OcclusionUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> depths_texture_1 [[texture(0)]], sampler depths_sampler_1 [[sampler(0)]], texture2d<float, access::sample> occlusion_texture_1 [[texture(1)]], sampler occlusion_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_4;
    (&kernelContext_4)->u_0 = u_1;
    (&kernelContext_4)->depths_texture_0 = depths_texture_1;
    (&kernelContext_4)->depths_sampler_0 = depths_sampler_1;
    (&kernelContext_4)->occlusion_texture_0 = occlusion_texture_1;
    (&kernelContext_4)->occlusion_sampler_0 = occlusion_sampler_1;
    float2 uv_1 = pos_0.xy * u_1->texel_0;
    float2 step_0 = u_1->along_0 * u_1->texel_0;
    float _S4 = depthAt_0(uv_1, &kernelContext_4);
    if(!counts_0(_S4))
    {
        pixelOutput_0 _S5 = { float4(int4(int(1)) ) };
        return _S5;
    }
    float _S6 = distanceOf_0(_S4, &kernelContext_4);
    float _S7 = depthAt_0(uv_1 - step_0, &kernelContext_4);
    float _S8 = depthAt_0(uv_1 + step_0, &kernelContext_4);
    float l_0 = _S4 - _S7;
    float r_0 = _S8 - _S4;
    float _S9;
    if((abs(l_0)) < (abs(r_0)))
    {
        _S9 = l_0;
    }
    else
    {
        _S9 = r_0;
    }
    float _S10 = 4.0f * (((&kernelContext_4)->occlusion_texture_0).sample(((&kernelContext_4)->occlusion_sampler_0), (uv_1), level((0.0f)))).x;
    int i_0 = int(-3);
    float sum_0 = _S10;
    float all_0 = 4.0f;
    for(;;)
    {
        if(i_0 <= int(3))
        {
        }
        else
        {
            break;
        }
        if(i_0 == int(0))
        {
            i_0 = i_0 + int(1);
            continue;
        }
        float _S11 = float(i_0);
        float2 at_0 = uv_1 + float2(_S11)  * step_0;
        float there_0;
        if(i_0 == int(-1))
        {
            there_0 = _S7;
        }
        else
        {
            if(i_0 == int(1))
            {
                there_0 = _S8;
            }
            else
            {
                float _S12 = depthAt_0(at_0, &kernelContext_4);
                there_0 = _S12;
            }
        }
        float _S13 = float(int(4) - abs(i_0));
        float _S14;
        if(counts_0(there_0))
        {
            float _S15 = same_0(there_0 - _S4 - _S11 * _S9, _S6, &kernelContext_4);
            _S14 = _S15;
        }
        else
        {
            _S14 = 0.0f;
        }
        float w_0 = _S13 * _S14;
        float all_1 = all_0 + w_0;
        sum_0 = sum_0 + w_0 * (((&kernelContext_4)->occlusion_texture_0).sample(((&kernelContext_4)->occlusion_sampler_0), (at_0), level((0.0f)))).x;
        all_0 = all_1;
        i_0 = i_0 + int(1);
    }
    pixelOutput_0 _S16 = { float4((sum_0 / all_0))  };
    return _S16;
}

