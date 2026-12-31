#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct VSOut_0
{
    float4 pos_0;
    float4 color_0;
    float2 st0_0;
    float2 st1_0;
    float clip_0;
    float3 local_0;
};

struct FSUniforms_0
{
    int4 mode_0;
    float4 light_0;
    float4 lightColor_0;
    float4 soft_0;
    float2 texel_0;
    float detail_0;
    uint detailSize_0;
    float4 relief_0;
};

struct KernelContext_0
{
    texture2d<float, access::sample> tex0_texture_0;
    sampler tex0_sampler_0;
    FSUniforms_0 constant* fs_0;
    texture2d<float, access::sample> tex1_texture_0;
    sampler tex1_sampler_0;
    texture2d<float, access::sample> rises_texture_0;
    sampler rises_sampler_0;
};

float4 layered_0(float4 c_0, float4 shine_0)
{
    return mix(saturate(c_0 + shine_0), c_0, float4(c_0.w) );
}

float4 shade_0(const VSOut_0 thread* i_0, KernelContext_0 thread* kernelContext_0)
{
    float2 _S1 = i_0->st0_0;
    ;
    float4 _S2 = i_0->color_0;
    thread float4 c_1 = ((kernelContext_0->tex0_texture_0).sample((kernelContext_0->tex0_sampler_0), (_S1))) * i_0->color_0;
    if((kernelContext_0->fs_0->mode_0.w) != int(0))
    {
        float3 to_0 = kernelContext_0->fs_0->light_0.xyz - i_0->local_0;
        float3 _S3 = float3(1.0f) ;
        float3 normal_0 = _S2.xyz * float3(2.0f)  - _S3;
        float d2_0 = dot(to_0, to_0);
        float length2_0 = dot(normal_0, normal_0);
        float height_0 = dot(normal_0, to_0) / sqrt(max(length2_0, 0.25f));
        float facing_0 = 0.60000002384185791f + 0.40000000596046448f * saturate(abs(height_0) / sqrt(max(d2_0, 9.99999997475242708e-07f)));
        float facing_1;
        if((kernelContext_0->fs_0->mode_0.w) == int(1))
        {
            facing_1 = facing_0 * saturate(1.0f + height_0 / 32.0f);
        }
        else
        {
            facing_1 = facing_0;
        }
        if(length2_0 < 0.25f)
        {
            facing_1 = 0.80000001192092896f;
        }
        float near_0 = saturate(1.0f - d2_0 * kernelContext_0->fs_0->light_0.w * kernelContext_0->fs_0->light_0.w);
        float3 light_1 = kernelContext_0->fs_0->lightColor_0.xyz * float3((near_0 * near_0 * facing_1)) ;
        float3 light_2;
        if((kernelContext_0->fs_0->lightColor_0.w) < 1.0f)
        {
            light_2 = pow(_S3 + light_1, float3(kernelContext_0->fs_0->lightColor_0.w) ) - _S3;
        }
        else
        {
            light_2 = light_1;
        }
        return float4(light_2, 0.0f);
    }
    int env_0 = kernelContext_0->fs_0->mode_0.x;
    if(env_0 != int(0))
    {
        float2 _S4 = i_0->st1_0;
        ;
        float4 _S5 = ((kernelContext_0->tex1_texture_0).sample((kernelContext_0->tex1_sampler_0), (_S4)));
        if(env_0 == int(1))
        {
            c_1 = c_1 * _S5;
        }
        else
        {
            if(env_0 == int(2))
            {
                c_1 = float4(c_1.xyz + _S5.xyz, c_1.w * _S5.w);
            }
            else
            {
                if(env_0 == int(3))
                {
                    c_1 = _S5;
                }
                else
                {
                    if(env_0 == int(5))
                    {
                        c_1 = layered_0(c_1, _S5 * _S2);
                    }
                    else
                    {
                        c_1.xyz = mix(c_1.xyz, _S5.xyz, float3(_S5.w) );
                    }
                }
            }
        }
    }
    return c_1;
}

struct Relief_0
{
    float2 st_0;
    float3 normal_1;
    float open_0;
};

Relief_0 reliefOf_0(float3 place_0, float2 st_1, float3 flat_0, float amount_0, KernelContext_0 thread* kernelContext_1)
{
    float3 dx_0 = dfdx(place_0);
    float2 sx_0 = dfdx(st_1);
    float2 sy_0 = dfdy(st_1);
    float3 a_0 = cross(dfdy(place_0), flat_0);
    float3 b_0 = cross(flat_0, dx_0);
    float area_0 = dot(dx_0, a_0);
    float area_1;
    if((abs(area_0)) < 9.999999960041972e-13f)
    {
        area_1 = 9.999999960041972e-13f;
    }
    else
    {
        area_1 = area_0;
    }
    float3 s_0 = (a_0 * float3(sx_0.x)  + b_0 * float3(sy_0.x) ) / float3(area_1) ;
    float3 t_0 = (a_0 * float3(sx_0.y)  + b_0 * float3(sy_0.y) ) / float3(area_1) ;
    float3 eye_0 = kernelContext_1->fs_0->relief_0.xyz - place_0;
    float away_0 = length(eye_0);
    float3 eye_1 = eye_0 / float3(max(away_0, 0.0010000000474974513f)) ;
    float2 _S6 = float2(dot(s_0, eye_1), dot(t_0, eye_1)) / float2(max(dot(flat_0, eye_1), 0.30000001192092896f)) ;
    float reach_0 = 2.0f * amount_0 * saturate(2.0f - away_0 / 300.0f);
    thread Relief_0 r_0;
    (&r_0)->st_0 = st_1;
    if(reach_0 > 0.0f)
    {
        float down_0 = 0.0f;
        int n_0 = int(0);
        for(;;)
        {
            if(n_0 < int(3))
            {
            }
            else
            {
                break;
            }
            float down_1 = mix(down_0, (1.0f - ((kernelContext_1->rises_texture_0).sample((kernelContext_1->rises_sampler_0), ((&r_0)->st_0), gradient2d((sx_0), (sy_0)))).z) * reach_0, 0.69999998807907104f);
            (&r_0)->st_0 = st_1 - _S6 * float2(down_1) ;
            int _S7 = n_0 + int(1);
            down_0 = down_1;
            n_0 = _S7;
        }
    }
    float4 _S8 = ((kernelContext_1->rises_texture_0).sample((kernelContext_1->rises_sampler_0), ((&r_0)->st_0), gradient2d((sx_0), (sy_0))));
    float2 lean_0 = (_S8.xy * float2(255.0f)  - float2(128.0f) ) / float2(127.0f) ;
    float2 lean_1 = lean_0 * float2(amount_0) ;
    float3 _S9 = float3(9.99999968265522539e-21f) ;
    (&r_0)->normal_1 = normalize(normalize(s_0 + _S9) * float3(lean_1.x)  - normalize(t_0 + _S9) * float3(lean_1.y)  + flat_0 * float3(max(sqrt(saturate(1.0f - dot(lean_0, lean_0))), 0.05000000074505806f)) );
    (&r_0)->open_0 = mix(1.0f, _S8.w, min(amount_0, 1.0f));
    return r_0;
}

float leaning_0(float3 normal_2, float3 flat_1, float3 to_1)
{
    float level_0 = dot(flat_1, to_1);
    return clamp(1.0f + (dot(normal_2, to_1) - level_0) / max(level_0, 0.34999999403953552f), 0.0f, 2.0f);
}

float4 withGamma_0(float4 c_2, KernelContext_0 thread* kernelContext_2)
{
    thread float4 _S10 = saturate(c_2);
    float e_0 = kernelContext_2->fs_0->soft_0.x;
    switch(int(kernelContext_2->fs_0->soft_0.y))
    {
    case int(1):
        {
            _S10.xyz = pow(float3(2.0f)  * _S10.xyz, float3(e_0) ) * float3(0.5f) ;
            break;
        }
    case int(2):
        {
            float3 _S11 = float3(1.0f) ;
            _S10.xyz = pow(_S11 + _S10.xyz, float3(e_0) ) - _S11;
            break;
        }
    case int(3):
        {
            float3 _S12 = float3(1.0f) ;
            _S10.xyz = _S12 - pow(_S12 - _S10.xyz, float3(e_0) );
            break;
        }
    case int(4):
        {
            float light_3 = (_S10.x + _S10.y + _S10.z) / 3.0f;
            _S10.xyz = pow(_S10.xyz, float3(e_0) );
            _S10.w = mix(1.0f - pow(1.0f - _S10.w, e_0), pow(_S10.w, e_0), light_3);
            break;
        }
    case int(5):
        {
            _S10.xyz = pow(_S10.xyz * float3(_S10.w)  + float3(0.15000000596046448f) , float3(e_0) ) - float3(pow(0.15000000596046448f, e_0)) ;
            _S10.w = 1.0f;
            break;
        }
    case int(6):
        {
            _S10.xyz = pow(_S10.xyz + float3(0.15000000596046448f) , float3(e_0) ) - float3(pow(0.15000000596046448f, e_0)) ;
            break;
        }
    default:
        {
            _S10.xyz = pow(_S10.xyz, float3(e_0) );
            break;
        }
    }
    return _S10;
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct pixelInput_0
{
    float4 color_1 [[user(TEXCOORD)]];
    float2 st0_1 [[user(TEXCOORD_1)]];
    float2 st1_1 [[user(TEXCOORD_2)]];
    float clip_1 [[user(TEXCOORD_3)]];
    float3 local_1 [[user(TEXCOORD_4)]];
};

[[fragment]] pixelOutput_0 fsReliefLight(pixelInput_0 _S13 [[stage_in]], float4 pos_1 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], FSUniforms_0 constant* fs_1 [[buffer(0)]], texture2d<float, access::sample> tex1_texture_1 [[texture(1)]], sampler tex1_sampler_1 [[sampler(1)]], texture2d<float, access::sample> rises_texture_1 [[texture(3)]], sampler rises_sampler_1 [[sampler(3)]])
{
    thread KernelContext_0 kernelContext_3;
    (&kernelContext_3)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_3)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_3)->fs_0 = fs_1;
    (&kernelContext_3)->tex1_texture_0 = tex1_texture_1;
    (&kernelContext_3)->tex1_sampler_0 = tex1_sampler_1;
    (&kernelContext_3)->rises_texture_0 = rises_texture_1;
    (&kernelContext_3)->rises_sampler_0 = rises_sampler_1;
    thread VSOut_0 _S14;
    (&_S14)->pos_0 = pos_1;
    (&_S14)->color_0 = _S13.color_1;
    (&_S14)->st0_0 = _S13.st0_1;
    (&_S14)->st1_0 = _S13.st1_1;
    (&_S14)->clip_0 = _S13.clip_1;
    (&_S14)->local_0 = _S13.local_1;
    float4 _S15 = shade_0(&_S14, &kernelContext_3);
    thread float4 c_3 = _S15;
    float3 flat_2 = _S13.color_1.xyz * float3(2.0f)  - float3(1.0f) ;
    float length2_1 = dot(flat_2, flat_2);
    if(length2_1 >= 0.25f)
    {
        float3 flat_3 = flat_2 / float3(sqrt(length2_1)) ;
        Relief_0 _S16 = reliefOf_0(_S13.local_1, _S13.st0_1, flat_3, abs((&kernelContext_3)->fs_0->relief_0.w), &kernelContext_3);
        c_3.xyz = c_3.xyz * float3(leaning_0(_S16.normal_1, flat_3, normalize((&kernelContext_3)->fs_0->light_0.xyz - _S13.local_1 + float3(9.99999968265522539e-21f) ))) ;
    }
    float4 _S17;
    if(((&kernelContext_3)->fs_0->soft_0.x) > 0.0f)
    {
        float4 _S18 = withGamma_0(c_3, &kernelContext_3);
        _S17 = _S18;
    }
    else
    {
        _S17 = c_3;
    }
    pixelOutput_0 _S19 = { _S17 };
    return _S19;
}

