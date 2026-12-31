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
    float2 cells_0;
    float2 unused_0;
};

struct KernelContext_0
{
    OcclusionUniforms_0 constant* u_0;
    texture2d<float, access::sample> mask_texture_0;
    sampler mask_sampler_0;
    texture2d<float, access::sample> depths_texture_0;
    sampler depths_sampler_0;
    texture2d<float, access::sample> reflected_texture_0;
    sampler reflected_sampler_0;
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

float2 center_0(float2 pixel_0, KernelContext_0 thread* kernelContext_3)
{
    return (floor(pixel_0) * float2(2.0f)  + float2(0.5f) ) * kernelContext_3->u_0->depthTexel_0;
}

float unitsPerDepth_0(float dist_0, KernelContext_0 thread* kernelContext_4)
{
    return 2.0f * dist_0 * dist_0 / abs(kernelContext_4->u_0->range_0.y);
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], OcclusionUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> mask_texture_1 [[texture(1)]], sampler mask_sampler_1 [[sampler(1)]], texture2d<float, access::sample> depths_texture_1 [[texture(0)]], sampler depths_sampler_1 [[sampler(0)]], texture2d<float, access::sample> reflected_texture_1 [[texture(2)]], sampler reflected_sampler_1 [[sampler(2)]])
{
    thread KernelContext_0 kernelContext_5;
    (&kernelContext_5)->u_0 = u_1;
    (&kernelContext_5)->mask_texture_0 = mask_texture_1;
    (&kernelContext_5)->mask_sampler_0 = mask_sampler_1;
    (&kernelContext_5)->depths_texture_0 = depths_texture_1;
    (&kernelContext_5)->depths_sampler_0 = depths_sampler_1;
    (&kernelContext_5)->reflected_texture_0 = reflected_texture_1;
    (&kernelContext_5)->reflected_sampler_0 = reflected_sampler_1;
    float2 uv_2 = pos_0.xy * u_1->texel_0;
    if((((mask_texture_1).sample((mask_sampler_1), (uv_2), level((0.0f)))).x) <= 0.0f)
    {
        discard_fragment();
    }
    float _S10 = depthAt_0(uv_2, &kernelContext_5);
    if(!counts_0(_S10))
    {
        discard_fragment();
    }
    float _S11 = distanceOf_0(_S10, &kernelContext_5);
    float2 pixel_1 = floor(uv_2 / (&kernelContext_5)->u_0->depthTexel_0);
    float2 _S12 = float2(0.5f) ;
    float2 _S13 = slope_0((pixel_1 + _S12) * (&kernelContext_5)->u_0->depthTexel_0, _S10, &kernelContext_5);
    float2 _S14 = float2(2.0f) ;
    float2 first_0 = floor(pixel_1 / _S14);
    float2 _S15 = pixel_1 / _S14 - first_0;
    float4 _S16 = float4(int4(int(0)) );
    int y_0 = int(0);
    float4 sum_0 = _S16;
    float all_0 = 0.0f;
    for(;;)
    {
        if(y_0 < int(2))
        {
        }
        else
        {
            break;
        }
        int x_0 = int(0);
        for(;;)
        {
            if(x_0 < int(2))
            {
            }
            else
            {
                break;
            }
            float2 cell_0 = first_0 + float2(float(x_0), float(y_0));
            float2 _S17 = center_0(cell_0, &kernelContext_5);
            float2 off_0 = cell_0 * _S14 - pixel_1;
            float _S18;
            if(x_0 == int(0))
            {
                _S18 = 1.0f - _S15.x;
            }
            else
            {
                _S18 = _S15.x;
            }
            float _S19;
            if(y_0 == int(0))
            {
                _S19 = 1.0f - _S15.y;
            }
            else
            {
                _S19 = _S15.y;
            }
            float w_0 = _S18 * _S19;
            float _S20;
            if(((((&kernelContext_5)->mask_texture_0).sample(((&kernelContext_5)->mask_sampler_0), (_S17), level((0.0f)))).x) <= 0.0f)
            {
                _S20 = 0.0f;
            }
            else
            {
                float _S21 = depthAt_0(_S17, &kernelContext_5);
                float _S22 = abs(_S21 - _S10 - dot(off_0, _S13));
                float _S23 = unitsPerDepth_0(_S11, &kernelContext_5);
                _S20 = saturate(1.0f - _S22 * _S23 / (4.0f + 0.0099999997764825821f * _S11)) + 0.0010000000474974513f;
            }
            float w_1 = w_0 * _S20;
            float4 sum_1 = sum_0 + float4(w_1)  * (((&kernelContext_5)->reflected_texture_0).sample(((&kernelContext_5)->reflected_sampler_0), ((cell_0 + _S12) * (&kernelContext_5)->u_0->along_0), level((0.0f))));
            float all_1 = all_0 + w_1;
            x_0 = x_0 + int(1);
            sum_0 = sum_1;
            all_0 = all_1;
        }
        y_0 = y_0 + int(1);
    }
    if(all_0 <= 0.0f)
    {
        sum_0 = _S16;
    }
    else
    {
        sum_0 = sum_0 / float4(all_0) ;
    }
    pixelOutput_0 _S24 = { sum_0 };
    return _S24;
}

