#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct ShadowUniforms_0
{
    float4 view_0;
    float4 lens_0;
    float4 across_0;
    float4 down_0;
    float4 away_0;
    float2 range_0;
    float2 texel_0;
    float2 tile_0;
    float extent_0;
    float depth_0;
    float fade_0;
    float strength_0;
    float pixels_0;
};

struct KernelContext_0
{
    ShadowUniforms_0 constant* u_0;
    texture2d<float, access::sample> depths_texture_0;
    sampler depths_sampler_0;
    texture2d<float, access::sample> nearest_texture_0;
    sampler nearest_sampler_0;
    texture2d<float, access::sample> first_texture_0;
    sampler first_sampler_0;
};

float3 place_0(float2 uv_0, float z_0, KernelContext_0 thread* kernelContext_0)
{
    float dist_0 = kernelContext_0->u_0->range_0.y / (2.0f * z_0 - 1.0f + kernelContext_0->u_0->range_0.x);
    float2 _S1 = (uv_0 - kernelContext_0->u_0->view_0.xy) / (kernelContext_0->u_0->view_0.zw - kernelContext_0->u_0->view_0.xy) * float2(2.0f)  - float2(1.0f) ;
    thread float2 ndc_0 = _S1;
    ndc_0.y = - _S1.y;
    float4 eye_0 = float4((ndc_0 + kernelContext_0->u_0->lens_0.zw) * kernelContext_0->u_0->lens_0.xy * float2(dist_0) , - dist_0, 1.0f);
    return float3(dot(kernelContext_0->u_0->across_0, eye_0), dot(kernelContext_0->u_0->down_0, eye_0), dot(kernelContext_0->u_0->away_0, eye_0));
}

float3 along_0(float2 uv_1, float z_1, float3 p_0, float2 step_0, KernelContext_0 thread* kernelContext_1)
{
    float2 _S2 = uv_1 - step_0;
    float before_0 = ((kernelContext_1->depths_texture_0).sample((kernelContext_1->depths_sampler_0), (_S2), level((0.0f)))).x;
    float2 _S3 = uv_1 + step_0;
    float after_0 = ((kernelContext_1->depths_texture_0).sample((kernelContext_1->depths_sampler_0), (_S3), level((0.0f)))).x;
    float2 _S4 = float2(2.0f)  * step_0;
    if((abs(2.0f * before_0 - ((kernelContext_1->depths_texture_0).sample((kernelContext_1->depths_sampler_0), (uv_1 - _S4), level((0.0f)))).x - z_1)) < (abs(2.0f * after_0 - ((kernelContext_1->depths_texture_0).sample((kernelContext_1->depths_sampler_0), (uv_1 + _S4), level((0.0f)))).x - z_1)))
    {
        float3 _S5 = place_0(_S2, before_0, kernelContext_1);
        return p_0 - _S5;
    }
    float3 _S6 = place_0(_S3, after_0, kernelContext_1);
    return _S6 - p_0;
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], ShadowUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> depths_texture_1 [[texture(0)]], sampler depths_sampler_1 [[sampler(0)]], texture2d<float, access::sample> nearest_texture_1 [[texture(1)]], sampler nearest_sampler_1 [[sampler(1)]], texture2d<float, access::sample> first_texture_1 [[texture(2)]], sampler first_sampler_1 [[sampler(2)]])
{
    thread KernelContext_0 kernelContext_2;
    (&kernelContext_2)->u_0 = u_1;
    (&kernelContext_2)->depths_texture_0 = depths_texture_1;
    (&kernelContext_2)->depths_sampler_0 = depths_sampler_1;
    (&kernelContext_2)->nearest_texture_0 = nearest_texture_1;
    (&kernelContext_2)->nearest_sampler_0 = nearest_sampler_1;
    (&kernelContext_2)->first_texture_0 = first_texture_1;
    (&kernelContext_2)->first_sampler_0 = first_sampler_1;
    float2 uv_2 = pos_0.xy * u_1->texel_0;
    float z_2 = ((depths_texture_1).sample((depths_sampler_1), (uv_2), level((0.0f)))).x;
    if(1.0f <= z_2)
    {
        pixelOutput_0 _S7 = { float4(int4(int(1)) ) };
        return _S7;
    }
    float3 _S8 = place_0(uv_2, z_2, &kernelContext_2);
    float unit_0 = 2.0f * (&kernelContext_2)->u_0->extent_0 / (&kernelContext_2)->u_0->pixels_0;
    float _S9 = _S8.x;
    float _S10 = _S8.y;
    bool _S11;
    if(((&kernelContext_2)->u_0->extent_0 - 4.0f * unit_0) <= (max(abs(_S9), abs(_S10))))
    {
        _S11 = true;
    }
    else
    {
        _S11 = (_S8.z) <= 0.0f;
    }
    if(_S11)
    {
        _S11 = true;
    }
    else
    {
        _S11 = ((&kernelContext_2)->u_0->depth_0) <= (_S8.z);
    }
    if(_S11)
    {
        pixelOutput_0 _S12 = { float4(int4(int(1)) ) };
        return _S12;
    }
    float2 at_0 = float2(_S9, - _S10) / float2(unit_0)  + float2(((&kernelContext_2)->u_0->pixels_0 / 2.0f))  - float2(0.5f) ;
    float2 low_0 = floor(at_0);
    float2 _S13 = at_0 - low_0;
    float2 _S14 = float2(2048.0f) ;
    float2 _S15 = low_0 / _S14 + (&kernelContext_2)->u_0->tile_0;
    thread array<float4, int(4)> player_0;
    float least_0 = 1.0f;
    int i_0 = int(0);
    for(;;)
    {
        if(i_0 < int(4))
        {
        }
        else
        {
            break;
        }
        float4 _S16 = (((&kernelContext_2)->nearest_texture_0).gather(((&kernelContext_2)->nearest_sampler_0), (_S15 + float2(float(i_0 & int(1)), float(i_0 >> 1U)) * float2(2.0f)  / _S14), int2(0), metal::component((int(0)))));
        player_0[i_0] = _S16;
        float _S17 = min(least_0, min(min(_S16.x, _S16.y), min(_S16.z, _S16.w)));
        int _S18 = i_0 + int(1);
        least_0 = _S17;
        i_0 = _S18;
    }
    if(1.0f <= least_0)
    {
        pixelOutput_0 _S19 = { float4(int4(int(1)) ) };
        return _S19;
    }
    float3 _S20 = along_0(uv_2, z_2, _S8, float2(u_1->texel_0.x, 0.0f), &kernelContext_2);
    float3 _S21 = along_0(uv_2, z_2, _S8, float2(0.0f, u_1->texel_0.y), &kernelContext_2);
    float3 n_0 = cross(_S20, _S21);
    float3 n_1 = n_0 / float3(max(length(n_0), 9.99999968265522539e-21f)) ;
    float3 n_2;
    if((dot(n_1, float3((&kernelContext_2)->u_0->across_0.w, (&kernelContext_2)->u_0->down_0.w, (&kernelContext_2)->u_0->away_0.w) - _S8)) < 0.0f)
    {
        n_2 = - n_1;
    }
    else
    {
        n_2 = n_1;
    }
    float _S22 = - n_2.z;
    float lit_0 = smoothstep(0.079999998211860657f, 0.34999999403953552f, _S22);
    if(lit_0 <= 0.0f)
    {
        pixelOutput_0 _S23 = { float4(int4(int(1)) ) };
        return _S23;
    }
    float2 rise_0 = clamp(n_2.xy / float2(_S22) , float2(int2(int(-8)) ), float2(int2(int(8)) ));
    float _S24 = rise_0.x;
    float _S25 = rise_0.y;
    float _S26 = 0.5f + unit_0 * (abs(_S24) + abs(_S25));
    i_0 = int(0);
    float sum_0 = 0.0f;
    for(;;)
    {
        if(i_0 < int(4))
        {
        }
        else
        {
            break;
        }
        int _S27 = i_0 & int(1);
        float4 x_0 = float4(-1.0f, 0.0f, 0.0f, -1.0f) + float4(float(int(2) * _S27)) ;
        int _S28 = i_0 >> 1U;
        float4 y_0 = float4(0.0f, 0.0f, -1.0f, -1.0f) + float4(float(int(2) * _S28)) ;
        float _S29 = _S13.x;
        float4 _S30 = float4(_S29) ;
        float4 _S31 = float4(unit_0) ;
        float _S32 = _S13.y;
        float4 _S33 = float4(_S32) ;
        float4 d_0 = float4(_S8.z)  + float4(_S24)  * (x_0 - _S30) * _S31 - float4(_S25)  * (y_0 - _S33) * _S31;
        float4 _S34 = (((&kernelContext_2)->first_texture_0).gather(((&kernelContext_2)->first_sampler_0), (_S15 + float2(float(_S27), float(_S28)) * float2(2.0f)  / _S14), int2(0), metal::component((int(0)))));
        float4 _S35 = float4(0.0f) ;
        float4 _S36 = float4(1.0f) ;
        float4 _S37 = float4(int4(int(1)) );
        float sum_1 = sum_0 + dot(select(float4(int4(int(0)) ), select(select(_S37, _S30, _S36 < x_0), float4((1.0f - _S29)) , x_0 < _S35) * select(select(_S37, _S33, _S36 < y_0), float4((1.0f - _S32)) , y_0 < _S35), (((player_0[i_0]) < _S36) && ((player_0[i_0] * float4((&kernelContext_2)->u_0->depth_0) ) < d_0)) && (d_0 < (_S34 * float4((&kernelContext_2)->u_0->depth_0)  + float4(_S26) ))), _S37);
        i_0 = i_0 + int(1);
        sum_0 = sum_1;
    }
    float c_0 = 1.0f - sum_0 / 9.0f * lit_0 * (&kernelContext_2)->u_0->strength_0 * (1.0f - smoothstep((&kernelContext_2)->u_0->fade_0, (&kernelContext_2)->u_0->depth_0, _S8.z));
    pixelOutput_0 _S38 = { float4(c_0, c_0, c_0, 1.0f) };
    return _S38;
}

