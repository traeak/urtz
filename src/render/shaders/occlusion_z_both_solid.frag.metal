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
    FSUniforms_0 constant* fs_0;
};

float4 ofMap_0(const VSOut_0 thread* i_0, KernelContext_0 thread* kernelContext_0)
{
    float _S1;
    if((kernelContext_0->fs_0->soft_0.x) < 0.0f)
    {
        _S1 = 1.0f;
    }
    else
    {
        _S1 = i_0->pos_0.z;
    }
    return float4(_S1, 0.0f, 0.0f, 1.0f);
}

struct Both_0
{
    float4 all_0 [[color(0)]];
    float4 map_0 [[color(1)]];
};

Both_0 Both_x24init_0(float4 all_1, float4 map_1)
{
    thread Both_0 _S2;
    (&_S2)->all_0 = all_1;
    (&_S2)->map_0 = map_1;
    return _S2;
}

struct pixelInput_0
{
    float4 color_1 [[user(TEXCOORD)]];
    float2 st0_1 [[user(TEXCOORD_1)]];
    float2 st1_1 [[user(TEXCOORD_2)]];
    float clip_1 [[user(TEXCOORD_3)]];
    float3 local_1 [[user(TEXCOORD_4)]];
};

[[fragment]] Both_0 fsBothSolid(pixelInput_0 _S3 [[stage_in]], float4 pos_1 [[position]], FSUniforms_0 constant* fs_1 [[buffer(0)]])
{
    thread KernelContext_0 kernelContext_1;
    (&kernelContext_1)->fs_0 = fs_1;
    float4 _S4 = float4(pos_1.z, 0.0f, 0.0f, 1.0f);
    thread VSOut_0 _S5;
    (&_S5)->pos_0 = pos_1;
    (&_S5)->color_0 = _S3.color_1;
    (&_S5)->st0_0 = _S3.st0_1;
    (&_S5)->st1_0 = _S3.st1_1;
    (&_S5)->clip_0 = _S3.clip_1;
    (&_S5)->local_0 = _S3.local_1;
    float4 _S6 = ofMap_0(&_S5, &kernelContext_1);
    return Both_x24init_0(_S4, _S6);
}

