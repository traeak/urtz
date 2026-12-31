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
    texture2d<float, access::sample> scene_texture_0;
    sampler scene_sampler_0;
};

float2 center_0(float2 pixel_0, KernelContext_0 thread* kernelContext_0)
{
    return (floor(pixel_0) * float2(2.0f)  + float2(0.5f) ) * kernelContext_0->u_0->depthTexel_0;
}

float depthAt_0(float2 uv_0, KernelContext_0 thread* kernelContext_1)
{
    return ((kernelContext_1->depths_texture_0).sample((kernelContext_1->depths_sampler_0), (uv_0), level((0.0f)))).x;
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

float distanceOf_0(float z_1, KernelContext_0 thread* kernelContext_2)
{
    return kernelContext_2->u_0->range_0.y / (2.0f * z_1 - 1.0f + kernelContext_2->u_0->range_0.x);
}

float3 place_0(float2 uv_1, float z_2, KernelContext_0 thread* kernelContext_3)
{
    float _S2 = distanceOf_0(z_2, kernelContext_3);
    return float3(((uv_1 - kernelContext_3->u_0->view_0.xy) / (kernelContext_3->u_0->view_0.zw - kernelContext_3->u_0->view_0.xy) * float2(2.0f)  - float2(1.0f)  + kernelContext_3->u_0->lens_0.zw * float2(1.0f, -1.0f)) * float2(_S2)  * kernelContext_3->u_0->lens_0.xy, _S2);
}

float2 slope_0(float2 uv_2, float z_3, KernelContext_0 thread* kernelContext_4)
{
    float2 d_0 = kernelContext_4->u_0->depthTexel_0;
    float2 _S3 = float2(kernelContext_4->u_0->depthTexel_0.x, 0.0f);
    float _S4 = depthAt_0(uv_2 - _S3, kernelContext_4);
    float l_0 = z_3 - _S4;
    float _S5 = depthAt_0(uv_2 + _S3, kernelContext_4);
    float r_0 = _S5 - z_3;
    float2 _S6 = float2(0.0f, d_0.y);
    float _S7 = depthAt_0(uv_2 - _S6, kernelContext_4);
    float t_0 = z_3 - _S7;
    float _S8 = depthAt_0(uv_2 + _S6, kernelContext_4);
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

float3 onScreen_0(float3 p_0, KernelContext_0 thread* kernelContext_5)
{
    float _S11 = p_0.z;
    return float3(kernelContext_5->u_0->view_0.xy + (p_0.xy / (float2(_S11)  * kernelContext_5->u_0->lens_0.xy) - kernelContext_5->u_0->lens_0.zw * float2(1.0f, -1.0f) + float2(1.0f) ) / float2(2.0f)  * (kernelContext_5->u_0->view_0.zw - kernelContext_5->u_0->view_0.xy), (kernelContext_5->u_0->range_0.y / _S11 - kernelContext_5->u_0->range_0.x + 1.0f) / 2.0f);
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], OcclusionUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> mask_texture_1 [[texture(1)]], sampler mask_sampler_1 [[sampler(1)]], texture2d<float, access::sample> depths_texture_1 [[texture(0)]], sampler depths_sampler_1 [[sampler(0)]], texture2d<float, access::sample> scene_texture_1 [[texture(2)]], sampler scene_sampler_1 [[sampler(2)]])
{
    thread KernelContext_0 kernelContext_6;
    (&kernelContext_6)->u_0 = u_1;
    (&kernelContext_6)->mask_texture_0 = mask_texture_1;
    (&kernelContext_6)->mask_sampler_0 = mask_sampler_1;
    (&kernelContext_6)->depths_texture_0 = depths_texture_1;
    (&kernelContext_6)->depths_sampler_0 = depths_sampler_1;
    (&kernelContext_6)->scene_texture_0 = scene_texture_1;
    (&kernelContext_6)->scene_sampler_0 = scene_sampler_1;
    float2 _S12 = center_0(pos_0.xy, &kernelContext_6);
    float2 shine_0 = (((&kernelContext_6)->mask_texture_0).sample(((&kernelContext_6)->mask_sampler_0), (_S12), level((0.0f)))).xy;
    float _S13 = depthAt_0(_S12, &kernelContext_6);
    float _S14 = shine_0.x;
    bool _S15;
    if(_S14 <= 0.0f)
    {
        _S15 = true;
    }
    else
    {
        _S15 = !counts_0(_S13);
    }
    if(_S15)
    {
        pixelOutput_0 _S16 = { float4(int4(int(0)) ) };
        return _S16;
    }
    float3 _S17 = place_0(_S12, _S13, &kernelContext_6);
    float2 _S18 = slope_0(_S12, _S13, &kernelContext_6);
    float3 _S19 = place_0(_S12 + float2((&kernelContext_6)->u_0->depthTexel_0.x, 0.0f), _S13 + _S18.x, &kernelContext_6);
    float3 right_0 = _S19 - _S17;
    float3 _S20 = place_0(_S12 + float2(0.0f, (&kernelContext_6)->u_0->depthTexel_0.y), _S13 + _S18.y, &kernelContext_6);
    float3 normal_0 = normalize(cross(right_0, _S20 - _S17));
    float3 normal_1;
    if(0.0f < (dot(normal_0, _S17)))
    {
        normal_1 = - normal_0;
    }
    else
    {
        normal_1 = normal_0;
    }
    float3 look_0 = normalize(_S17);
    float3 away_0 = reflect(look_0, normal_1);
    float _S21 = away_0.z;
    float w_0 = saturate(_S14 * (&kernelContext_6)->u_0->strength_0 * mix(0.11999999731779099f, 1.0f, pow(1.0f - saturate(- dot(normal_1, look_0)), 3.0f)) * saturate(1.0f + 2.0f * _S21));
    if(w_0 <= 0.0040000001899898052f)
    {
        pixelOutput_0 _S22 = { float4(int4(int(0)) ) };
        return _S22;
    }
    float _S23 = _S17.z;
    float3 from_0 = _S17 + normal_1 * float3((0.5f + 0.0040000001899898052f * _S23)) ;
    float reach_0 = (&kernelContext_6)->u_0->radius_0;
    float reach_1;
    if(_S21 < 0.0f)
    {
        reach_1 = min(reach_0, (from_0.z - 8.0f) / - _S21);
    }
    else
    {
        reach_1 = reach_0;
    }
    if(reach_1 <= 0.0f)
    {
        pixelOutput_0 _S24 = { float4(int4(int(0)) ) };
        return _S24;
    }
    float3 _S25 = onScreen_0(from_0, &kernelContext_6);
    float3 _S26 = onScreen_0(from_0 + away_0 * float3(reach_1) , &kernelContext_6);
    float3 d_1 = _S26 - _S25;
    if(0.0f < (d_1.x))
    {
        reach_1 = (&kernelContext_6)->u_0->view_0.z;
    }
    else
    {
        reach_1 = (&kernelContext_6)->u_0->view_0.x;
    }
    float found_0;
    if(0.0f < (d_1.y))
    {
        found_0 = (&kernelContext_6)->u_0->view_0.w;
    }
    else
    {
        found_0 = (&kernelContext_6)->u_0->view_0.y;
    }
    float2 _S27 = _S25.xy;
    float2 _S28 = d_1.xy;
    float2 room_0 = (float2(reach_1, found_0) - _S27) / select(_S28, float2(1.00000001168609742e-07f) , (abs(_S28)) < (float2(1.00000001168609742e-07f) ));
    float _S29 = min(1.0f, min(abs(room_0.x), abs(room_0.y)));
    float2 _S30 = _S28 * float2(_S29) ;
    int _S31 = int(clamp(length(_S30 / (&kernelContext_6)->u_0->depthTexel_0) / 4.0f, 8.0f, 120.0f));
    found_0 = -1.0f;
    float passed_0 = -1.0f;
    float before_0 = 0.0f;
    int i_0 = int(1);
    for(;;)
    {
        if(i_0 <= _S31)
        {
            _S15 = found_0 < 0.0f;
        }
        else
        {
            _S15 = false;
        }
        if(_S15)
        {
        }
        else
        {
            break;
        }
        float part_0 = float(i_0) / float(_S31);
        float t_1 = _S29 * part_0 * mix(part_0, 1.0f, 0.60000002384185791f);
        float3 q_0 = _S25 + d_1 * float3(t_1) ;
        float _S32 = depthAt_0(q_0.xy, &kernelContext_6);
        bool _S33;
        if(counts_0(_S32))
        {
            _S33 = _S32 < (q_0.z);
        }
        else
        {
            _S33 = false;
        }
        if(_S33)
        {
            float passed_1;
            if(passed_0 < 0.0f)
            {
                passed_1 = t_1;
            }
            else
            {
                passed_1 = passed_0;
            }
            float _S34 = distanceOf_0(q_0.z, &kernelContext_6);
            float _S35 = _S25.z;
            float _S36 = d_1.z;
            float _S37 = distanceOf_0(_S35 + _S36 * before_0, &kernelContext_6);
            float step_0 = abs(_S34 - _S37);
            float _S38 = distanceOf_0(_S32, &kernelContext_6);
            float found_1;
            if((_S34 - _S38) < (24.0f + 2.0f * step_0))
            {
                float lo_0 = before_0;
                float hi_0 = t_1;
                int k_0 = int(0);
                for(;;)
                {
                    if(k_0 < int(6))
                    {
                    }
                    else
                    {
                        break;
                    }
                    float mid_0 = (lo_0 + hi_0) / 2.0f;
                    float _S39 = depthAt_0(_S27 + _S28 * float2(mid_0) , &kernelContext_6);
                    bool _S40;
                    if(counts_0(_S39))
                    {
                        _S40 = _S39 < (_S35 + _S36 * mid_0);
                    }
                    else
                    {
                        _S40 = false;
                    }
                    if(_S40)
                    {
                        hi_0 = mid_0;
                    }
                    else
                    {
                        lo_0 = mid_0;
                    }
                    k_0 = k_0 + int(1);
                }
                float3 h_0 = _S25 + d_1 * float3(hi_0) ;
                float _S41 = distanceOf_0(h_0.z, &kernelContext_6);
                float _S42 = depthAt_0(h_0.xy, &kernelContext_6);
                float _S43 = distanceOf_0(_S42, &kernelContext_6);
                if((abs(_S41 - _S43)) < (8.0f + 0.019999999552965164f * _S34))
                {
                    found_1 = hi_0;
                }
                else
                {
                    found_1 = found_0;
                }
            }
            else
            {
                found_1 = found_0;
            }
            found_0 = found_1;
            passed_0 = passed_1;
        }
        int _S44 = i_0 + int(1);
        before_0 = t_1;
        i_0 = _S44;
    }
    if(found_0 < 0.0f)
    {
        float _S45 = depthAt_0(_S27 + _S30 * float2(0.99900001287460327f) , &kernelContext_6);
        if(1.0f <= _S45)
        {
            found_0 = _S29;
        }
        else
        {
            if(0.0f < passed_0)
            {
            }
            else
            {
                pixelOutput_0 _S46 = { float4(int4(int(0)) ) };
                return _S46;
            }
            found_0 = passed_0;
        }
    }
    float3 hit_0 = _S25 + d_1 * float3(found_0) ;
    float2 _S47 = hit_0.xy;
    float2 edge_0 = min(_S47 - (&kernelContext_6)->u_0->view_0.xy, (&kernelContext_6)->u_0->view_0.zw - _S47) / ((&kernelContext_6)->u_0->view_0.zw - (&kernelContext_6)->u_0->view_0.xy);
    float w_1 = w_0 * (smoothstep(0.0f, 0.11999999731779099f, edge_0.x) * smoothstep(0.0f, 0.11999999731779099f, edge_0.y));
    float3 _S48 = place_0(_S47, min(hit_0.z, 0.99998998641967773f), &kernelContext_6);
    float _S49 = length(_S48 - from_0);
    pixelOutput_0 _S50 = { float4((((&kernelContext_6)->scene_texture_0).sample(((&kernelContext_6)->scene_sampler_0), (_S47), level((log2(max(shine_0.y * _S49 / (_S49 + _S23) / (&kernelContext_6)->u_0->lens_0.y * ((&kernelContext_6)->u_0->view_0.w - (&kernelContext_6)->u_0->view_0.y) / (&kernelContext_6)->u_0->texel_0.y / 2.0f, 1.0f)))))).xyz * float3(w_1) , w_1) };
    return _S50;
}

