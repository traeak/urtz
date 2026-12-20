#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct pixelInput_0
{
    float4 color_0 [[user(TEXCOORD)]];
    float2 st0_0 [[user(TEXCOORD_1)]];
    float2 st1_0 [[user(TEXCOORD_2)]];
    float clip_0 [[user(TEXCOORD_3)]];
};

struct FSUniforms_0
{
    int4 mode_0;
};

struct KernelContext_0
{
    texture2d<float, access::sample> tex0_texture_0;
    sampler tex0_sampler_0;
    FSUniforms_0 constant* fs_0;
    texture2d<float, access::sample> tex1_texture_0;
    sampler tex1_sampler_0;
};

[[fragment]] pixelOutput_0 fsMain(pixelInput_0 _S1 [[stage_in]], float4 pos_0 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], FSUniforms_0 constant* fs_1 [[buffer(0)]], texture2d<float, access::sample> tex1_texture_1 [[texture(1)]], sampler tex1_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_0)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_0)->fs_0 = fs_1;
    (&kernelContext_0)->tex1_texture_0 = tex1_texture_1;
    (&kernelContext_0)->tex1_sampler_0 = tex1_sampler_1;
    if((_S1.clip_0) < 0.0f)
    {
        discard_fragment();
    }
    ;
    thread float4 c_0 = (((&kernelContext_0)->tex0_texture_0).sample(((&kernelContext_0)->tex0_sampler_0), (_S1.st0_0))) * _S1.color_0;
    int env_0 = (&kernelContext_0)->fs_0->mode_0.x;
    if(env_0 != int(0))
    {
        ;
        float4 _S2 = (((&kernelContext_0)->tex1_texture_0).sample(((&kernelContext_0)->tex1_sampler_0), (_S1.st1_0)));
        if(env_0 == int(1))
        {
            c_0 = c_0 * _S2;
        }
        else
        {
            if(env_0 == int(2))
            {
                c_0 = float4(c_0.xyz + _S2.xyz, c_0.w * _S2.w);
            }
            else
            {
                if(env_0 == int(3))
                {
                    c_0 = _S2;
                }
                else
                {
                    c_0.xyz = mix(c_0.xyz, _S2.xyz, float3(_S2.w) );
                }
            }
        }
    }
    int at_0 = (&kernelContext_0)->fs_0->mode_0.y;
    bool _S3;
    if(((&kernelContext_0)->fs_0->mode_0.z) != int(0))
    {
        if(at_0 == int(2))
        {
            _S3 = true;
        }
        else
        {
            _S3 = at_0 == int(3);
        }
    }
    else
    {
        _S3 = false;
    }
    if(_S3)
    {
        float a_0 = (c_0.w - 0.5f) / max((fwidth((c_0.w))), 9.9999997473787516e-05f) + 0.5f;
        float _S4;
        if(at_0 == int(3))
        {
            _S4 = a_0;
        }
        else
        {
            _S4 = 1.0f - a_0;
        }
        c_0.w = saturate(_S4);
        if((c_0.w) <= 0.0f)
        {
            discard_fragment();
        }
        pixelOutput_0 _S5 = { c_0 };
        return _S5;
    }
    if(at_0 == int(1))
    {
        _S3 = (c_0.w) <= 0.0f;
    }
    else
    {
        _S3 = false;
    }
    if(_S3)
    {
        _S3 = true;
    }
    else
    {
        if(at_0 == int(2))
        {
            _S3 = (c_0.w) >= 0.5f;
        }
        else
        {
            _S3 = false;
        }
    }
    if(_S3)
    {
        _S3 = true;
    }
    else
    {
        if(at_0 == int(3))
        {
            _S3 = (c_0.w) < 0.5f;
        }
        else
        {
            _S3 = false;
        }
    }
    if(_S3)
    {
        discard_fragment();
    }
    pixelOutput_0 _S6 = { c_0 };
    return _S6;
}

