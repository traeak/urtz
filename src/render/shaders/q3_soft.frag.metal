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
};

struct KernelContext_0
{
    texture2d<float, access::sample> tex0_texture_0;
    sampler tex0_sampler_0;
    FSUniforms_0 constant* fs_0;
    texture2d<float, access::sample> tex1_texture_0;
    sampler tex1_sampler_0;
    texture2d<float, access::sample> depths_texture_0;
    sampler depths_sampler_0;
};

float corner_0(uint n_0)
{
    uint _S1 = (n_0 ^ (n_0 >> 15U)) * 739982445U;
    return float((((_S1 ^ (_S1 >> 12U)) * 695872825U) >> 8U) & 65535U) * 3.0518043786287308e-05f - 1.0f;
}

float grain_0(float3 p_0)
{
    float3 cell_0 = floor(p_0);
    float3 f_0 = p_0 - cell_0;
    float3 u_0 = f_0 * f_0 * f_0 * (f_0 * (f_0 * float3(6.0f)  - float3(15.0f) ) + float3(10.0f) );
    uint3 factor_0 = uint3(2376512323U, 3625334849U, 3407524639U);
    uint3 q_0 = uint3(int3(cell_0)) * factor_0;
    uint3 r_0 = q_0 + factor_0;
    uint _S2 = q_0.x;
    uint _S3 = q_0.y;
    uint near_0 = _S2 ^ _S3;
    uint _S4 = r_0.x;
    uint right_0 = _S4 ^ _S3;
    uint _S5 = r_0.y;
    uint up_0 = _S2 ^ _S5;
    uint both_0 = _S4 ^ _S5;
    uint _S6 = q_0.z;
    float a_0 = corner_0(near_0 ^ _S6);
    float b_0 = corner_0(right_0 ^ _S6);
    float c_0 = corner_0(up_0 ^ _S6);
    uint _S7 = r_0.z;
    float e_0 = corner_0(near_0 ^ _S7);
    float g_0 = corner_0(right_0 ^ _S7);
    float h_0 = corner_0(up_0 ^ _S7);
    float4 low_0 = float4(a_0, b_0 - a_0, c_0 - a_0, a_0 - b_0 - c_0 + corner_0(both_0 ^ _S6));
    float4 high_0 = float4(e_0, g_0 - e_0, h_0 - e_0, e_0 - g_0 - h_0 + corner_0(both_0 ^ _S7)) - low_0;
    float4 z_0 = low_0 + high_0 * float4(u_0.z) ;
    float _S8 = z_0.y;
    float _S9 = u_0.x;
    float _S10 = z_0.z;
    float _S11 = u_0.y;
    float _S12 = z_0.w;
    float _S13 = _S12 * _S9;
    return 0.5f * (z_0.x + _S8 * _S9 + _S10 * _S11 + _S13 * _S11) + 0.30000001192092896f * dot(float3(_S8 + _S12 * _S11, _S10 + _S13, high_0.x + high_0.y * _S9 + high_0.z * _S11 + high_0.w * _S9 * _S11) * (float3(30.0f)  * f_0 * f_0 * (f_0 * (f_0 - float3(2.0f) ) + float3(1.0f) )), float3(0.44999998807907104f, 0.30000001192092896f, 0.8399999737739563f));
}

float grainOf_0(float3 place_0, float2 st_0, KernelContext_0 thread* kernelContext_0)
{
    float3 dx_0 = dfdx(place_0);
    float3 dy_0 = dfdy(place_0);
    float pixel_0 = sqrt(max(dot(dx_0, dx_0), dot(dy_0, dy_0)));
    float2 size_0 = float2(float((kernelContext_0->fs_0->detailSize_0) >> 16U), float((kernelContext_0->fs_0->detailSize_0) & 65535U));
    float2 tx_0 = dfdx(st_0) * size_0;
    float2 ty_0 = dfdy(st_0) * size_0;
    float _S14 = pixel_0 / max(sqrt(max(dot(tx_0, tx_0), dot(ty_0, ty_0))), 9.99999997475242708e-07f);
    int n_1 = int(0);
    float wide_0 = 1.6000000238418579f;
    float sum_0 = 0.0f;
    for(;;)
    {
        if(n_1 < int(4))
        {
        }
        else
        {
            break;
        }
        float _S15 = saturate(wide_0 / max(pixel_0, 9.99999997475242708e-07f) * 0.5f - 1.0f) * saturate(2.0f * _S14 / wide_0 - 0.5f);
        if(_S15 > 0.0f)
        {
            sum_0 = sum_0 + _S15 * grain_0(place_0 / float3(wide_0)  + float3((float(n_1) * 17.299999237060547f)) );
        }
        float wide_1 = wide_0 * 0.44999998807907104f;
        n_1 = n_1 + int(1);
        wide_0 = wide_1;
    }
    return sum_0;
}

float4 shade_0(const VSOut_0 thread* i_0, KernelContext_0 thread* kernelContext_1)
{
    if((i_0->clip_0) < 0.0f)
    {
        discard_fragment();
    }
    float2 _S16 = i_0->st0_0;
    ;
    float4 _S17 = i_0->color_0;
    thread float4 c_1 = ((kernelContext_1->tex0_texture_0).sample((kernelContext_1->tex0_sampler_0), (_S16))) * i_0->color_0;
    if((kernelContext_1->fs_0->detail_0) > 0.0f)
    {
        float3 _S18 = c_1.xyz;
        float _S19 = kernelContext_1->fs_0->detail_0;
        float _S20 = grainOf_0(i_0->local_0, _S16, kernelContext_1);
        c_1.xyz = _S18 * float3(max(1.0f + _S19 * _S20, 0.0f)) ;
    }
    float facing_0;
    if((kernelContext_1->fs_0->mode_0.w) != int(0))
    {
        float3 to_0 = kernelContext_1->fs_0->light_0.xyz - i_0->local_0;
        float3 _S21 = float3(1.0f) ;
        float3 normal_0 = _S17.xyz * float3(2.0f)  - _S21;
        float d2_0 = dot(to_0, to_0);
        float length2_0 = dot(normal_0, normal_0);
        float height_0 = dot(normal_0, to_0) / sqrt(max(length2_0, 0.25f));
        float facing_1 = 0.60000002384185791f + 0.40000000596046448f * saturate(abs(height_0) / sqrt(max(d2_0, 9.99999997475242708e-07f)));
        if((kernelContext_1->fs_0->mode_0.w) == int(1))
        {
            facing_0 = facing_1 * saturate(1.0f + height_0 / 32.0f);
        }
        else
        {
            facing_0 = facing_1;
        }
        if(length2_0 < 0.25f)
        {
            facing_0 = 0.80000001192092896f;
        }
        float near_1 = saturate(1.0f - d2_0 * kernelContext_1->fs_0->light_0.w * kernelContext_1->fs_0->light_0.w);
        float3 light_1 = kernelContext_1->fs_0->lightColor_0.xyz * float3((near_1 * near_1 * facing_0)) ;
        float3 light_2;
        if((kernelContext_1->fs_0->lightColor_0.w) < 1.0f)
        {
            light_2 = pow(_S21 + light_1, float3(kernelContext_1->fs_0->lightColor_0.w) ) - _S21;
        }
        else
        {
            light_2 = light_1;
        }
        return float4(light_2, 0.0f);
    }
    int env_0 = kernelContext_1->fs_0->mode_0.x;
    if(env_0 != int(0))
    {
        float2 _S22 = i_0->st1_0;
        ;
        thread float4 t_0 = ((kernelContext_1->tex1_texture_0).sample((kernelContext_1->tex1_sampler_0), (_S22)));
        if((kernelContext_1->fs_0->detail_0) < 0.0f)
        {
            float3 _S23 = t_0.xyz;
            float _S24 = kernelContext_1->fs_0->detail_0;
            float _S25 = grainOf_0(i_0->local_0, _S22, kernelContext_1);
            t_0.xyz = _S23 * float3(max(1.0f - _S24 * _S25, 0.0f)) ;
        }
        if(env_0 == int(1))
        {
            c_1 = c_1 * t_0;
        }
        else
        {
            if(env_0 == int(2))
            {
                c_1 = float4(c_1.xyz + t_0.xyz, c_1.w * t_0.w);
            }
            else
            {
                if(env_0 == int(3))
                {
                    c_1 = t_0;
                }
                else
                {
                    c_1.xyz = mix(c_1.xyz, t_0.xyz, float3(t_0.w) );
                }
            }
        }
    }
    int at_0 = kernelContext_1->fs_0->mode_0.y;
    bool _S26;
    if((kernelContext_1->fs_0->mode_0.z) != int(0))
    {
        if(at_0 == int(2))
        {
            _S26 = true;
        }
        else
        {
            _S26 = at_0 == int(3);
        }
    }
    else
    {
        _S26 = false;
    }
    if(_S26)
    {
        float a_1 = (c_1.w - 0.5f) / max((fwidth((c_1.w))), 9.9999997473787516e-05f) + 0.5f;
        if(at_0 == int(3))
        {
            facing_0 = a_1;
        }
        else
        {
            facing_0 = 1.0f - a_1;
        }
        c_1.w = saturate(facing_0);
        if((c_1.w) <= 0.0f)
        {
            discard_fragment();
        }
        return c_1;
    }
    if(at_0 == int(1))
    {
        _S26 = (c_1.w) <= 0.0f;
    }
    else
    {
        _S26 = false;
    }
    if(_S26)
    {
        _S26 = true;
    }
    else
    {
        if(at_0 == int(2))
        {
            _S26 = (c_1.w) >= 0.5f;
        }
        else
        {
            _S26 = false;
        }
    }
    if(_S26)
    {
        _S26 = true;
    }
    else
    {
        if(at_0 == int(3))
        {
            _S26 = (c_1.w) < 0.5f;
        }
        else
        {
            _S26 = false;
        }
    }
    if(_S26)
    {
        discard_fragment();
    }
    return c_1;
}

float distanceOf_0(float z_1, KernelContext_0 thread* kernelContext_2)
{
    return kernelContext_2->fs_0->soft_0.z / (2.0f * z_1 - 1.0f + kernelContext_2->fs_0->soft_0.y);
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

[[fragment]] pixelOutput_0 fsSoft(pixelInput_0 _S27 [[stage_in]], float4 pos_1 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], FSUniforms_0 constant* fs_1 [[buffer(0)]], texture2d<float, access::sample> tex1_texture_1 [[texture(1)]], sampler tex1_sampler_1 [[sampler(1)]], texture2d<float, access::sample> depths_texture_1 [[texture(2)]], sampler depths_sampler_1 [[sampler(2)]])
{
    thread KernelContext_0 kernelContext_3;
    (&kernelContext_3)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_3)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_3)->fs_0 = fs_1;
    (&kernelContext_3)->tex1_texture_0 = tex1_texture_1;
    (&kernelContext_3)->tex1_sampler_0 = tex1_sampler_1;
    (&kernelContext_3)->depths_texture_0 = depths_texture_1;
    (&kernelContext_3)->depths_sampler_0 = depths_sampler_1;
    thread VSOut_0 _S28;
    (&_S28)->pos_0 = pos_1;
    (&_S28)->color_0 = _S27.color_1;
    (&_S28)->st0_0 = _S27.st0_1;
    (&_S28)->st1_0 = _S27.st1_1;
    (&_S28)->clip_0 = _S27.clip_1;
    (&_S28)->local_0 = _S27.local_1;
    float4 _S29 = shade_0(&_S28, &kernelContext_3);
    thread float4 c_2 = _S29;
    float z_2 = (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), (pos_1.xy * (&kernelContext_3)->fs_0->texel_0), level((0.0f)))).x;
    float _S30 = distanceOf_0(z_2, &kernelContext_3);
    float _S31 = distanceOf_0(pos_1.z, &kernelContext_3);
    float _S32 = saturate(abs(_S30 - _S31) / (&kernelContext_3)->fs_0->soft_0.x);
    float near_2;
    if(1.0f <= z_2)
    {
        near_2 = 1.0f;
    }
    else
    {
        near_2 = _S32;
    }
    float near_3 = near_2 * near_2 * (3.0f - 2.0f * near_2);
    if(((&kernelContext_3)->fs_0->soft_0.w) == 1.0f)
    {
        c_2.w = c_2.w * near_3;
    }
    else
    {
        if(((&kernelContext_3)->fs_0->soft_0.w) == 2.0f)
        {
            c_2 = c_2 * float4(near_3) ;
        }
        else
        {
            c_2 = mix(float4(1.0f) , c_2, float4(near_3) );
        }
    }
    pixelOutput_0 _S33 = { c_2 };
    return _S33;
}

