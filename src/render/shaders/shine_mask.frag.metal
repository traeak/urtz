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
};

struct KernelContext_0
{
    texture2d<float, access::sample> tex0_texture_0;
    sampler tex0_sampler_0;
    FSUniforms_0 constant* fs_0;
};

bool hidden_0(const VSOut_0 thread* i_0, KernelContext_0 thread* kernelContext_0)
{
    float2 _S1 = i_0->st0_0;
    ;
    float a_0 = ((kernelContext_0->tex0_texture_0).sample((kernelContext_0->tex0_sampler_0), (_S1))).w * i_0->color_0.w;
    bool _S2;
    if((i_0->clip_0) < 0.0f)
    {
        _S2 = true;
    }
    else
    {
        if((kernelContext_0->fs_0->mode_0.y) == int(1))
        {
            _S2 = a_0 <= 0.0f;
        }
        else
        {
            _S2 = false;
        }
    }
    if(_S2)
    {
        _S2 = true;
    }
    else
    {
        if((kernelContext_0->fs_0->mode_0.y) == int(2))
        {
            _S2 = 0.5f <= a_0;
        }
        else
        {
            _S2 = false;
        }
    }
    if(_S2)
    {
        _S2 = true;
    }
    else
    {
        if((kernelContext_0->fs_0->mode_0.y) == int(3))
        {
            _S2 = a_0 < 0.5f;
        }
        else
        {
            _S2 = false;
        }
    }
    return _S2;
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

[[fragment]] pixelOutput_0 fsMain(pixelInput_0 _S3 [[stage_in]], float4 pos_1 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], FSUniforms_0 constant* fs_1 [[buffer(0)]])
{
    thread KernelContext_0 kernelContext_1;
    (&kernelContext_1)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_1)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_1)->fs_0 = fs_1;
    thread VSOut_0 _S4;
    (&_S4)->pos_0 = pos_1;
    (&_S4)->color_0 = _S3.color_1;
    (&_S4)->st0_0 = _S3.st0_1;
    (&_S4)->st1_0 = _S3.st1_1;
    (&_S4)->clip_0 = _S3.clip_1;
    (&_S4)->local_0 = _S3.local_1;
    bool _S5 = hidden_0(&_S4, &kernelContext_1);
    if(_S5)
    {
        discard_fragment();
    }
    pixelOutput_0 _S6 = { float4((&kernelContext_1)->fs_0->soft_0.x, (&kernelContext_1)->fs_0->soft_0.y, 0.0f, 1.0f) };
    return _S6;
}

