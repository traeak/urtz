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
    texture2d<float, access::sample> third_texture_0;
    sampler third_sampler_0;
    texture2d<float, access::sample> tex1_texture_0;
    sampler tex1_sampler_0;
};

float grain_0(float3 p_0, KernelContext_0 thread* kernelContext_0)
{
    float3 cell_0 = floor(p_0);
    float3 f_0 = p_0 - cell_0;
    float3 u_0 = f_0 * f_0 * f_0 * (f_0 * (f_0 * float3(6.0f)  - float3(15.0f) ) + float3(10.0f) );
    float3 du_0 = float3(30.0f)  * f_0 * f_0 * (f_0 * (f_0 - float3(2.0f) ) + float3(1.0f) );
    float2 at_0 = fract((cell_0.xy + float2(37.0f, 17.0f) * float2(cell_0.z)  + float2(1.0f) ) / float2(256.0f) );
    float4 _S1 = ((kernelContext_0->third_texture_0).gather((kernelContext_0->third_sampler_0), (at_0), int2(0), metal::component((int(0)))));
    float4 _S2 = float4(2.0f) ;
    float4 _S3 = float4(1.0f) ;
    float4 l_0 = _S1 * _S2 - _S3;
    float4 _S4 = ((kernelContext_0->third_texture_0).gather((kernelContext_0->third_sampler_0), (at_0), int2(0), metal::component((int(1)))));
    float4 h_0 = _S4 * _S2 - _S3;
    float _S5 = l_0.w;
    float _S6 = l_0.z;
    float _S7 = l_0.x;
    float4 low_0 = float4(_S5, _S6 - _S5, _S7 - _S5, _S5 - _S6 - _S7 + l_0.y);
    float _S8 = h_0.w;
    float _S9 = h_0.z;
    float _S10 = h_0.x;
    float4 high_0 = float4(_S8, _S9 - _S8, _S10 - _S8, _S8 - _S9 - _S10 + h_0.y) - low_0;
    float4 z_0 = low_0 + high_0 * float4(u_0.z) ;
    float _S11 = z_0.y;
    float _S12 = u_0.x;
    float _S13 = z_0.z;
    float _S14 = u_0.y;
    float _S15 = z_0.w;
    float _S16 = _S15 * _S12;
    return 0.5f * (z_0.x + _S11 * _S12 + _S13 * _S14 + _S16 * _S14) + 0.30000001192092896f * dot(float3(_S11 + _S15 * _S14, _S13 + _S16, high_0.x + high_0.y * _S12 + high_0.z * _S14 + high_0.w * _S12 * _S14) * du_0, float3(0.44999998807907104f, 0.30000001192092896f, 0.8399999737739563f));
}

float grainOf_0(float3 place_0, float2 st_0, KernelContext_0 thread* kernelContext_1)
{
    float3 dx_0 = dfdx(place_0);
    float3 dy_0 = dfdy(place_0);
    float pixel_0 = sqrt(max(dot(dx_0, dx_0), dot(dy_0, dy_0)));
    float2 size_0 = float2(float((kernelContext_1->fs_0->detailSize_0) >> 16U), float((kernelContext_1->fs_0->detailSize_0) & 65535U));
    float2 tx_0 = dfdx(st_0) * size_0;
    float2 ty_0 = dfdy(st_0) * size_0;
    float _S17 = pixel_0 / max(sqrt(max(dot(tx_0, tx_0), dot(ty_0, ty_0))), 9.99999997475242708e-07f);
    int n_0 = int(0);
    float wide_0 = 1.6000000238418579f;
    float sum_0 = 0.0f;
    for(;;)
    {
        if(n_0 < int(4))
        {
        }
        else
        {
            break;
        }
        float _S18 = saturate(wide_0 / max(pixel_0, 9.99999997475242708e-07f) * 0.5f - 1.0f) * saturate(2.0f * _S17 / wide_0 - 0.5f);
        if(_S18 > 0.0f)
        {
            float _S19 = grain_0(place_0 / float3(wide_0)  + float3((float(n_0) * 17.299999237060547f)) , kernelContext_1);
            sum_0 = sum_0 + _S18 * _S19;
        }
        float wide_1 = wide_0 * 0.44999998807907104f;
        n_0 = n_0 + int(1);
        wide_0 = wide_1;
    }
    return sum_0;
}

float4 layered_0(float4 c_0, float4 shine_0)
{
    return mix(saturate(c_0 + shine_0), c_0, float4(c_0.w) );
}

float4 shade_0(const VSOut_0 thread* i_0, KernelContext_0 thread* kernelContext_2)
{
    if((i_0->clip_0) < 0.0f)
    {
        discard_fragment();
    }
    float2 _S20 = i_0->st0_0;
    ;
    float4 _S21 = i_0->color_0;
    thread float4 c_1 = ((kernelContext_2->tex0_texture_0).sample((kernelContext_2->tex0_sampler_0), (_S20))) * i_0->color_0;
    if((kernelContext_2->fs_0->detail_0) > 0.0f)
    {
        float3 _S22 = c_1.xyz;
        float _S23 = kernelContext_2->fs_0->detail_0;
        float _S24 = grainOf_0(i_0->local_0, _S20, kernelContext_2);
        c_1.xyz = _S22 * float3(max(1.0f + _S23 * _S24, 0.0f)) ;
    }
    float facing_0;
    if((kernelContext_2->fs_0->mode_0.w) != int(0))
    {
        float3 to_0 = kernelContext_2->fs_0->light_0.xyz - i_0->local_0;
        float3 _S25 = float3(1.0f) ;
        float3 normal_0 = _S21.xyz * float3(2.0f)  - _S25;
        float d2_0 = dot(to_0, to_0);
        float length2_0 = dot(normal_0, normal_0);
        float height_0 = dot(normal_0, to_0) / sqrt(max(length2_0, 0.25f));
        float facing_1 = 0.60000002384185791f + 0.40000000596046448f * saturate(abs(height_0) / sqrt(max(d2_0, 9.99999997475242708e-07f)));
        if((kernelContext_2->fs_0->mode_0.w) == int(1))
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
        float near_0 = saturate(1.0f - d2_0 * kernelContext_2->fs_0->light_0.w * kernelContext_2->fs_0->light_0.w);
        float3 light_1 = kernelContext_2->fs_0->lightColor_0.xyz * float3((near_0 * near_0 * facing_0)) ;
        float3 light_2;
        if((kernelContext_2->fs_0->lightColor_0.w) < 1.0f)
        {
            light_2 = pow(_S25 + light_1, float3(kernelContext_2->fs_0->lightColor_0.w) ) - _S25;
        }
        else
        {
            light_2 = light_1;
        }
        return float4(light_2, 0.0f);
    }
    int env_0 = kernelContext_2->fs_0->mode_0.x;
    if(env_0 != int(0))
    {
        float2 _S26 = i_0->st1_0;
        ;
        thread float4 t_0 = ((kernelContext_2->tex1_texture_0).sample((kernelContext_2->tex1_sampler_0), (_S26)));
        if((kernelContext_2->fs_0->detail_0) < 0.0f)
        {
            float3 _S27 = t_0.xyz;
            float _S28 = kernelContext_2->fs_0->detail_0;
            float _S29 = grainOf_0(i_0->local_0, _S26, kernelContext_2);
            t_0.xyz = _S27 * float3(max(1.0f - _S28 * _S29, 0.0f)) ;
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
                    if(env_0 == int(5))
                    {
                        c_1 = layered_0(c_1, t_0 * _S21);
                    }
                    else
                    {
                        c_1.xyz = mix(c_1.xyz, t_0.xyz, float3(t_0.w) );
                    }
                }
            }
        }
    }
    int at_1 = kernelContext_2->fs_0->mode_0.y;
    bool _S30;
    if((kernelContext_2->fs_0->mode_0.z) != int(0))
    {
        if(at_1 == int(2))
        {
            _S30 = true;
        }
        else
        {
            _S30 = at_1 == int(3);
        }
    }
    else
    {
        _S30 = false;
    }
    if(_S30)
    {
        float a_0 = (c_1.w - 0.5f) / max((fwidth((c_1.w))), 9.9999997473787516e-05f) + 0.5f;
        if(at_1 == int(3))
        {
            facing_0 = a_0;
        }
        else
        {
            facing_0 = 1.0f - a_0;
        }
        c_1.w = saturate(facing_0);
        if((c_1.w) <= 0.0f)
        {
            discard_fragment();
        }
        return c_1;
    }
    if(at_1 == int(1))
    {
        _S30 = (c_1.w) <= 0.0f;
    }
    else
    {
        _S30 = false;
    }
    if(_S30)
    {
        _S30 = true;
    }
    else
    {
        if(at_1 == int(2))
        {
            _S30 = (c_1.w) >= 0.5f;
        }
        else
        {
            _S30 = false;
        }
    }
    if(_S30)
    {
        _S30 = true;
    }
    else
    {
        if(at_1 == int(3))
        {
            _S30 = (c_1.w) < 0.5f;
        }
        else
        {
            _S30 = false;
        }
    }
    if(_S30)
    {
        discard_fragment();
    }
    return c_1;
}

float4 withGamma_0(float4 c_2, KernelContext_0 thread* kernelContext_3)
{
    thread float4 _S31 = saturate(c_2);
    float e_0 = kernelContext_3->fs_0->soft_0.x;
    switch(int(kernelContext_3->fs_0->soft_0.y))
    {
    case int(1):
        {
            _S31.xyz = pow(float3(2.0f)  * _S31.xyz, float3(e_0) ) * float3(0.5f) ;
            break;
        }
    case int(2):
        {
            float3 _S32 = float3(1.0f) ;
            _S31.xyz = pow(_S32 + _S31.xyz, float3(e_0) ) - _S32;
            break;
        }
    case int(3):
        {
            float3 _S33 = float3(1.0f) ;
            _S31.xyz = _S33 - pow(_S33 - _S31.xyz, float3(e_0) );
            break;
        }
    case int(4):
        {
            float light_3 = (_S31.x + _S31.y + _S31.z) / 3.0f;
            _S31.xyz = pow(_S31.xyz, float3(e_0) );
            _S31.w = mix(1.0f - pow(1.0f - _S31.w, e_0), pow(_S31.w, e_0), light_3);
            break;
        }
    case int(5):
        {
            _S31.xyz = pow(_S31.xyz * float3(_S31.w)  + float3(0.15000000596046448f) , float3(e_0) ) - float3(pow(0.15000000596046448f, e_0)) ;
            _S31.w = 1.0f;
            break;
        }
    case int(6):
        {
            _S31.xyz = pow(_S31.xyz + float3(0.15000000596046448f) , float3(e_0) ) - float3(pow(0.15000000596046448f, e_0)) ;
            break;
        }
    default:
        {
            _S31.xyz = pow(_S31.xyz, float3(e_0) );
            break;
        }
    }
    return _S31;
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

[[fragment]] pixelOutput_0 fsGamma(pixelInput_0 _S34 [[stage_in]], float4 pos_1 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], FSUniforms_0 constant* fs_1 [[buffer(0)]], texture2d<float, access::sample> third_texture_1 [[texture(2)]], sampler third_sampler_1 [[sampler(2)]], texture2d<float, access::sample> tex1_texture_1 [[texture(1)]], sampler tex1_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_4;
    (&kernelContext_4)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_4)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_4)->fs_0 = fs_1;
    (&kernelContext_4)->third_texture_0 = third_texture_1;
    (&kernelContext_4)->third_sampler_0 = third_sampler_1;
    (&kernelContext_4)->tex1_texture_0 = tex1_texture_1;
    (&kernelContext_4)->tex1_sampler_0 = tex1_sampler_1;
    thread VSOut_0 _S35;
    (&_S35)->pos_0 = pos_1;
    (&_S35)->color_0 = _S34.color_1;
    (&_S35)->st0_0 = _S34.st0_1;
    (&_S35)->st1_0 = _S34.st1_1;
    (&_S35)->clip_0 = _S34.clip_1;
    (&_S35)->local_0 = _S34.local_1;
    float4 _S36 = shade_0(&_S35, &kernelContext_4);
    float4 _S37 = withGamma_0(_S36, &kernelContext_4);
    pixelOutput_0 _S38 = { _S37 };
    return _S38;
}

