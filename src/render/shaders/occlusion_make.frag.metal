#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
constant array<float, int(16)> turn_0 = { { 0.0f, 8.0f, 2.0f, 10.0f, 12.0f, 4.0f, 14.0f, 6.0f, 3.0f, 11.0f, 1.0f, 9.0f, 15.0f, 7.0f, 13.0f, 5.0f } };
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

float3 place_0(float2 uv_1, float z_2, KernelContext_0 thread* kernelContext_2)
{
    float _S2 = distanceOf_0(z_2, kernelContext_2);
    return float3(((uv_1 - kernelContext_2->u_0->view_0.xy) / (kernelContext_2->u_0->view_0.zw - kernelContext_2->u_0->view_0.xy) * float2(2.0f)  - float2(1.0f)  + kernelContext_2->u_0->lens_0.zw * float2(1.0f, -1.0f)) * float2(_S2)  * kernelContext_2->u_0->lens_0.xy, _S2);
}

float2 slope_0(float2 uv_2, float z_3, KernelContext_0 thread* kernelContext_3)
{
    float2 d_0 = kernelContext_3->u_0->depthTexel_0;
    float2 _S3 = float2(kernelContext_3->u_0->depthTexel_0.x, 0.0f);
    float _S4 = depthAt_0(uv_2 - _S3, kernelContext_3);
    float l_0 = z_3 - _S4;
    float _S5 = depthAt_0(uv_2 + _S3, kernelContext_3);
    float r_0 = _S5 - z_3;
    float2 _S6 = float2(0.0f, d_0.y);
    float _S7 = depthAt_0(uv_2 - _S6, kernelContext_3);
    float t_0 = z_3 - _S7;
    float _S8 = depthAt_0(uv_2 + _S6, kernelContext_3);
    float b_0 = _S8 - z_3;
    float _S9;
    if((abs(l_0)) < (abs(r_0)))
    {
        _S9 = l_0;
    }
    else
    {
        _S9 = r_0;
    }
    float _S10;
    if((abs(t_0)) < (abs(b_0)))
    {
        _S10 = t_0;
    }
    else
    {
        _S10 = b_0;
    }
    return float2(_S9, _S10);
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], OcclusionUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> depths_texture_1 [[texture(0)]], sampler depths_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_4;
    (&kernelContext_4)->u_0 = u_1;
    (&kernelContext_4)->depths_texture_0 = depths_texture_1;
    (&kernelContext_4)->depths_sampler_0 = depths_sampler_1;
    float2 _S11 = pos_0.xy;
    float2 uv_3 = _S11 * u_1->depthTexel_0;
    float _S12 = depthAt_0(uv_3, &kernelContext_4);
    if(!counts_0(_S12))
    {
        pixelOutput_0 _S13 = { float4(int4(int(1)) ) };
        return _S13;
    }
    float3 _S14 = place_0(uv_3, _S12, &kernelContext_4);
    float _S15 = _S14.z;
    if(2500.0f <= _S15)
    {
        pixelOutput_0 _S16 = { float4(int4(int(1)) ) };
        return _S16;
    }
    float2 _S17 = slope_0(uv_3, _S12, &kernelContext_4);
    float3 _S18 = place_0(uv_3 + float2(u_1->depthTexel_0.x, 0.0f), _S12 + _S17.x, &kernelContext_4);
    float3 right_0 = _S18 - _S14;
    float3 _S19 = place_0(uv_3 + float2(0.0f, u_1->depthTexel_0.y), _S12 + _S17.y, &kernelContext_4);
    float3 normal_0 = normalize(cross(right_0, _S19 - _S14));
    float3 normal_1;
    if(0.0f < (dot(normal_0, _S14)))
    {
        normal_1 = - normal_0;
    }
    else
    {
        normal_1 = normal_0;
    }
    float _S20 = (((&kernelContext_4)->u_0->view_0.zw - (&kernelContext_4)->u_0->view_0.xy) / u_1->depthTexel_0).y;
    float pixels_0 = (&kernelContext_4)->u_0->radius_0 / (_S15 * (&kernelContext_4)->u_0->lens_0.y) * 0.5f * _S20;
    if(pixels_0 < 1.0f)
    {
        pixelOutput_0 _S21 = { float4(int4(int(1)) ) };
        return _S21;
    }
    float _S22 = 8.0f * (&kernelContext_4)->u_0->radius_0 / pixels_0;
    float most_0 = 0.20000000298023224f * _S20;
    float radius_1 = (&kernelContext_4)->u_0->radius_0 * min(1.0f, most_0 / pixels_0);
    float _S23 = min(pixels_0, most_0);
    int2 four_0 = int2(_S11) & (int2(int(3)) );
    float _S24 = (turn_0[four_0.y * int(4) + four_0.x] + 0.5f) / 16.0f;
    float2 _S25 = float2(0.5f) ;
    int2 _S26 = int2(float2(1.0f)  / u_1->depthTexel_0 + _S25);
    float _S27 = radius_1 * radius_1;
    float _S28 = 0.25f + 0.0020000000949949026f * _S15;
    int i_0 = int(0);
    float sum_0 = 0.0f;
    for(;;)
    {
        if(i_0 < int(16))
        {
        }
        else
        {
            break;
        }
        float _S29 = float(i_0);
        float a_0 = _S29 * 2.3999631404876709f + _S24 * 6.2831854820251465f;
        float _S30 = max(_S23 * (_S29 + _S24) / 16.0f, 1.0f);
        float2 at_0 = uv_3 + float2(cos(a_0), sin(a_0)) * float2(_S30)  * u_1->depthTexel_0;
        bool _S31;
        if(any(at_0 < ((&kernelContext_4)->u_0->view_0.xy)))
        {
            _S31 = true;
        }
        else
        {
            _S31 = any(((&kernelContext_4)->u_0->view_0.zw) < at_0);
        }
        if(_S31)
        {
            i_0 = i_0 + int(1);
            continue;
        }
        int level_0 = clamp(int(log2(_S30)) - int(4), int(0), (&kernelContext_4)->u_0->smallest_0);
        uint2 _S32 = uint2(uint(level_0)) ;
        int2 _S33 = max(_S26 >> _S32, int2(int(1)) );
        int2 _S34 = min(int2(at_0 / u_1->depthTexel_0) >> _S32, _S33 - int2(int(1)) );
        float2 at_1 = (float2(_S34 << _S32) + _S25) * u_1->depthTexel_0;
        float there_0 = (((&kernelContext_4)->depths_texture_0).sample(((&kernelContext_4)->depths_sampler_0), ((float2(_S34) + _S25) / float2(_S33)), level((float(level_0))))).x;
        if(!counts_0(there_0))
        {
            i_0 = i_0 + int(1);
            continue;
        }
        float3 _S35 = place_0(at_1, there_0, &kernelContext_4);
        float3 v_0 = _S35 - _S14;
        float d2_0 = dot(v_0, v_0);
        float near_0 = saturate(1.0f - d2_0 / _S27);
        sum_0 = sum_0 + near_0 * near_0 * max(dot(v_0, normal_1) - _S28, 0.0f) / (d2_0 + 1.0f + _S22 * _S22) * radius_1;
        i_0 = i_0 + int(1);
    }
    pixelOutput_0 _S36 = { float4((1.0f - saturate((&kernelContext_4)->u_0->strength_0 * sum_0 / 16.0f * 1.5f) * saturate((2500.0f - _S15) / 1500.0f)))  };
    return _S36;
}

