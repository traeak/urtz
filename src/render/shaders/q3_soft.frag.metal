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

float4 layered_0(float4 c_0, float4 shine_0)
{
    return mix(saturate(c_0 + shine_0), c_0, float4(c_0.w) );
}

float4 shade_0(const VSOut_0 thread* i_0, KernelContext_0 thread* kernelContext_0)
{
    if((i_0->clip_0) < 0.0f)
    {
        discard_fragment();
    }
    float2 _S1 = i_0->st0_0;
    ;
    float4 _S2 = i_0->color_0;
    thread float4 c_1 = ((kernelContext_0->tex0_texture_0).sample((kernelContext_0->tex0_sampler_0), (_S1))) * i_0->color_0;
    float facing_0;
    if((kernelContext_0->fs_0->mode_0.w) != int(0))
    {
        float3 to_0 = kernelContext_0->fs_0->light_0.xyz - i_0->local_0;
        float3 _S3 = float3(1.0f) ;
        float3 normal_0 = _S2.xyz * float3(2.0f)  - _S3;
        float d2_0 = dot(to_0, to_0);
        float length2_0 = dot(normal_0, normal_0);
        float height_0 = dot(normal_0, to_0) / sqrt(max(length2_0, 0.25f));
        float facing_1 = 0.60000002384185791f + 0.40000000596046448f * saturate(abs(height_0) / sqrt(max(d2_0, 9.99999997475242708e-07f)));
        if((kernelContext_0->fs_0->mode_0.w) == int(1))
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
        float near_0 = saturate(1.0f - d2_0 * kernelContext_0->fs_0->light_0.w * kernelContext_0->fs_0->light_0.w);
        float3 light_1 = kernelContext_0->fs_0->lightColor_0.xyz * float3((near_0 * near_0 * facing_0)) ;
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
    int at_0 = kernelContext_0->fs_0->mode_0.y;
    bool _S6;
    if((kernelContext_0->fs_0->mode_0.z) != int(0))
    {
        if(at_0 == int(2))
        {
            _S6 = true;
        }
        else
        {
            _S6 = at_0 == int(3);
        }
    }
    else
    {
        _S6 = false;
    }
    if(_S6)
    {
        float a_0 = (c_1.w - 0.5f) / max((fwidth((c_1.w))), 9.9999997473787516e-05f) + 0.5f;
        if(at_0 == int(3))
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
    if(at_0 == int(1))
    {
        _S6 = (c_1.w) <= 0.0f;
    }
    else
    {
        _S6 = false;
    }
    if(_S6)
    {
        _S6 = true;
    }
    else
    {
        if(at_0 == int(2))
        {
            _S6 = (c_1.w) >= 0.5f;
        }
        else
        {
            _S6 = false;
        }
    }
    if(_S6)
    {
        _S6 = true;
    }
    else
    {
        if(at_0 == int(3))
        {
            _S6 = (c_1.w) < 0.5f;
        }
        else
        {
            _S6 = false;
        }
    }
    if(_S6)
    {
        discard_fragment();
    }
    return c_1;
}

float distanceOf_0(float z_0, KernelContext_0 thread* kernelContext_1)
{
    return kernelContext_1->fs_0->soft_0.z / (2.0f * z_0 - 1.0f + kernelContext_1->fs_0->soft_0.y);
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

[[fragment]] pixelOutput_0 fsSoft(pixelInput_0 _S7 [[stage_in]], float4 pos_1 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], FSUniforms_0 constant* fs_1 [[buffer(0)]], texture2d<float, access::sample> third_texture_1 [[texture(2)]], sampler third_sampler_1 [[sampler(2)]], texture2d<float, access::sample> tex1_texture_1 [[texture(1)]], sampler tex1_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_2;
    (&kernelContext_2)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_2)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_2)->fs_0 = fs_1;
    (&kernelContext_2)->third_texture_0 = third_texture_1;
    (&kernelContext_2)->third_sampler_0 = third_sampler_1;
    (&kernelContext_2)->tex1_texture_0 = tex1_texture_1;
    (&kernelContext_2)->tex1_sampler_0 = tex1_sampler_1;
    thread VSOut_0 _S8;
    (&_S8)->pos_0 = pos_1;
    (&_S8)->color_0 = _S7.color_1;
    (&_S8)->st0_0 = _S7.st0_1;
    (&_S8)->st1_0 = _S7.st1_1;
    (&_S8)->clip_0 = _S7.clip_1;
    (&_S8)->local_0 = _S7.local_1;
    float4 _S9 = shade_0(&_S8, &kernelContext_2);
    thread float4 c_2 = _S9;
    float z_1 = (((&kernelContext_2)->third_texture_0).sample(((&kernelContext_2)->third_sampler_0), (pos_1.xy * (&kernelContext_2)->fs_0->texel_0), level((0.0f)))).x;
    float _S10 = distanceOf_0(z_1, &kernelContext_2);
    float _S11 = distanceOf_0(pos_1.z, &kernelContext_2);
    float _S12 = saturate(abs(_S10 - _S11) / (&kernelContext_2)->fs_0->soft_0.x);
    float near_1;
    if(1.0f <= z_1)
    {
        near_1 = 1.0f;
    }
    else
    {
        near_1 = _S12;
    }
    float near_2 = near_1 * near_1 * (3.0f - 2.0f * near_1);
    if(((&kernelContext_2)->fs_0->soft_0.w) == 1.0f)
    {
        c_2.w = c_2.w * near_2;
    }
    else
    {
        if(((&kernelContext_2)->fs_0->soft_0.w) == 2.0f)
        {
            c_2 = c_2 * float4(near_2) ;
        }
        else
        {
            c_2 = mix(float4(1.0f) , c_2, float4(near_2) );
        }
    }
    pixelOutput_0 _S13 = { c_2 };
    return _S13;
}

