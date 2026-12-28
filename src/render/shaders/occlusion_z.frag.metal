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

void cut_0(const VSOut_0 thread* i_0, KernelContext_0 thread* kernelContext_0)
{
    if((i_0->clip_0) < 0.0f)
    {
        discard_fragment();
    }
    float2 _S1 = i_0->st0_0;
    ;
    float a_0 = ((kernelContext_0->tex0_texture_0).sample((kernelContext_0->tex0_sampler_0), (_S1))).w * i_0->color_0.w;
    bool _S2;
    if((kernelContext_0->fs_0->mode_0.y) == int(1))
    {
        _S2 = a_0 <= 0.0f;
    }
    else
    {
        _S2 = false;
    }
    if(_S2)
    {
        discard_fragment();
    }
    if((kernelContext_0->fs_0->mode_0.y) == int(2))
    {
        _S2 = 0.5f <= a_0;
    }
    else
    {
        _S2 = false;
    }
    if(_S2)
    {
        discard_fragment();
    }
    if((kernelContext_0->fs_0->mode_0.y) == int(3))
    {
        _S2 = a_0 < 0.5f;
    }
    else
    {
        _S2 = false;
    }
    if(_S2)
    {
        discard_fragment();
    }
    return;
}

float4 ofMap_0(const VSOut_0 thread* i_1, KernelContext_0 thread* kernelContext_1)
{
    float _S3;
    if((kernelContext_1->fs_0->soft_0.x) < 0.0f)
    {
        _S3 = 1.0f;
    }
    else
    {
        _S3 = i_1->pos_0.z;
    }
    return float4(_S3, 0.0f, 0.0f, 1.0f);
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

[[fragment]] pixelOutput_0 fsMain(pixelInput_0 _S4 [[stage_in]], float4 pos_1 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], FSUniforms_0 constant* fs_1 [[buffer(0)]])
{
    thread KernelContext_0 kernelContext_2;
    (&kernelContext_2)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_2)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_2)->fs_0 = fs_1;
    thread VSOut_0 _S5;
    (&_S5)->pos_0 = pos_1;
    (&_S5)->color_0 = _S4.color_1;
    (&_S5)->st0_0 = _S4.st0_1;
    (&_S5)->st1_0 = _S4.st1_1;
    (&_S5)->clip_0 = _S4.clip_1;
    (&_S5)->local_0 = _S4.local_1;
    cut_0(&_S5, &kernelContext_2);
    thread VSOut_0 _S6;
    (&_S6)->pos_0 = pos_1;
    (&_S6)->color_0 = _S4.color_1;
    (&_S6)->st0_0 = _S4.st0_1;
    (&_S6)->st1_0 = _S4.st1_1;
    (&_S6)->clip_0 = _S4.clip_1;
    (&_S6)->local_0 = _S4.local_1;
    float4 _S7 = ofMap_0(&_S6, &kernelContext_2);
    pixelOutput_0 _S8 = { _S7 };
    return _S8;
}

