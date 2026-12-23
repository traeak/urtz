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
    float2 unused_0;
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
    float3 _S7 = place_0(uv_2, z_2, &kernelContext_2);
    float3 _S8 = along_0(uv_2, z_2, _S7, float2(u_1->texel_0.x, 0.0f), &kernelContext_2);
    float3 _S9 = along_0(uv_2, z_2, _S7, float2(0.0f, u_1->texel_0.y), &kernelContext_2);
    float3 n_0 = cross(_S8, _S9);
    float3 n_1 = n_0 / float3(max(length(n_0), 9.99999968265522539e-21f)) ;
    float3 n_2;
    if((dot(n_1, float3((&kernelContext_2)->u_0->across_0.w, (&kernelContext_2)->u_0->down_0.w, (&kernelContext_2)->u_0->away_0.w) - _S7)) < 0.0f)
    {
        n_2 = - n_1;
    }
    else
    {
        n_2 = n_1;
    }
    float _S10 = - n_2.z;
    float lit_0 = smoothstep(0.079999998211860657f, 0.34999999403953552f, _S10);
    float unit_0 = 2.0f * (&kernelContext_2)->u_0->extent_0 / 512.0f;
    float inside_0 = (&kernelContext_2)->u_0->extent_0 - 4.0f * unit_0;
    bool _S11;
    if(1.0f <= z_2)
    {
        _S11 = true;
    }
    else
    {
        _S11 = lit_0 <= 0.0f;
    }
    if(_S11)
    {
        _S11 = true;
    }
    else
    {
        _S11 = inside_0 <= (max(abs(_S7.x), abs(_S7.y)));
    }
    if(_S11)
    {
        _S11 = true;
    }
    else
    {
        _S11 = (_S7.z) <= 0.0f;
    }
    if(_S11)
    {
        _S11 = true;
    }
    else
    {
        _S11 = ((&kernelContext_2)->u_0->depth_0) <= (_S7.z);
    }
    if(_S11)
    {
        pixelOutput_0 _S12 = { float4(int4(int(1)) ) };
        return _S12;
    }
    float2 rise_0 = clamp(n_2.xy / float2(_S10) , float2(int2(int(-8)) ), float2(int2(int(8)) ));
    float _S13 = 0.5f + unit_0 * (abs(rise_0.x) + abs(rise_0.y));
    float2 _S14 = float2(0.5f) ;
    float2 at_0 = float2(_S7.x, - _S7.y) / float2(unit_0)  + float2(256.0f)  - _S14;
    float2 low_0 = floor(at_0);
    float2 _S15 = at_0 - low_0;
    int y_0 = int(-1);
    float sum_0 = 0.0f;
    for(;;)
    {
        if(y_0 <= int(2))
        {
        }
        else
        {
            break;
        }
        int x_0 = int(-1);
        float sum_1 = sum_0;
        for(;;)
        {
            if(x_0 <= int(2))
            {
            }
            else
            {
                break;
            }
            float2 pixel_0 = low_0 + float2(float(x_0), float(y_0));
            float2 there_0 = (pixel_0 + _S14) / float2(2048.0f)  + (&kernelContext_2)->u_0->tile_0;
            float d_0 = _S7.z + dot(rise_0, (pixel_0 - at_0) * float2(unit_0, - unit_0));
            float player_0 = (((&kernelContext_2)->nearest_texture_0).sample(((&kernelContext_2)->nearest_sampler_0), (there_0), level((0.0f)))).x;
            float map_0 = (((&kernelContext_2)->first_texture_0).sample(((&kernelContext_2)->first_sampler_0), (there_0), level((0.0f)))).x;
            float _S16;
            if(x_0 == int(-1))
            {
                _S16 = 1.0f - _S15.x;
            }
            else
            {
                if(x_0 == int(2))
                {
                    _S16 = _S15.x;
                }
                else
                {
                    _S16 = 1.0f;
                }
            }
            float _S17;
            if(y_0 == int(-1))
            {
                _S17 = 1.0f - _S15.y;
            }
            else
            {
                if(y_0 == int(2))
                {
                    _S17 = _S15.y;
                }
                else
                {
                    _S17 = 1.0f;
                }
            }
            if(player_0 < 1.0f)
            {
                _S11 = (player_0 * (&kernelContext_2)->u_0->depth_0) < d_0;
            }
            else
            {
                _S11 = false;
            }
            bool _S18;
            if(_S11)
            {
                _S18 = d_0 < (map_0 * (&kernelContext_2)->u_0->depth_0 + _S13);
            }
            else
            {
                _S18 = false;
            }
            if(_S18)
            {
                sum_1 = sum_1 + _S16 * _S17;
            }
            x_0 = x_0 + int(1);
        }
        y_0 = y_0 + int(1);
        sum_0 = sum_1;
    }
    float c_0 = 1.0f - sum_0 / 9.0f * lit_0 * (&kernelContext_2)->u_0->strength_0 * (1.0f - smoothstep((&kernelContext_2)->u_0->fade_0, (&kernelContext_2)->u_0->depth_0, _S7.z));
    pixelOutput_0 _S19 = { float4(c_0, c_0, c_0, 1.0f) };
    return _S19;
}

