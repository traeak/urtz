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
    float3 local_0 [[user(TEXCOORD_4)]];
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

[[fragment]] pixelOutput_0 fsMain(pixelInput_0 _S1 [[stage_in]], float4 pos_0 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], FSUniforms_0 constant* fs_1 [[buffer(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_0)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_0)->fs_0 = fs_1;
    if((_S1.clip_0) < 0.0f)
    {
        discard_fragment();
    }
    ;
    float a_0 = (((&kernelContext_0)->tex0_texture_0).sample(((&kernelContext_0)->tex0_sampler_0), (_S1.st0_0))).w * _S1.color_0.w;
    bool _S2;
    if(((&kernelContext_0)->fs_0->mode_0.y) == int(1))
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
    if(((&kernelContext_0)->fs_0->mode_0.y) == int(2))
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
    if(((&kernelContext_0)->fs_0->mode_0.y) == int(3))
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
    float _S3;
    if(((&kernelContext_0)->fs_0->soft_0.x) < 0.0f)
    {
        _S3 = 1.0f;
    }
    else
    {
        _S3 = pos_0.z;
    }
    pixelOutput_0 _S4 = { float4(_S3, 0.0f, 0.0f, 1.0f) };
    return _S4;
}

