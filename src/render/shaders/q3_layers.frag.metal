#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
float4 layered_0(float4 c_0, float4 shine_0)
{
    return mix(saturate(c_0 + shine_0), c_0, float4(c_0.w) );
}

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
    float2 texel_0;
    float detail_0;
    uint detailSize_0;
    float4 relief_0;
};

struct KernelContext_0
{
    texture2d<float, access::sample> tex0_texture_0;
    sampler tex0_sampler_0;
    texture2d<float, access::sample> tex1_texture_0;
    sampler tex1_sampler_0;
    FSUniforms_0 constant* fs_0;
};

[[fragment]] pixelOutput_0 fsLayers(pixelInput_0 _S1 [[stage_in]], float4 pos_0 [[position]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], texture2d<float, access::sample> tex1_texture_1 [[texture(1)]], sampler tex1_sampler_1 [[sampler(1)]], FSUniforms_0 constant* fs_1 [[buffer(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_0)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_0)->tex1_texture_0 = tex1_texture_1;
    (&kernelContext_0)->tex1_sampler_0 = tex1_sampler_1;
    (&kernelContext_0)->fs_0 = fs_1;
    ;
    float4 _S2 = (((&kernelContext_0)->tex0_texture_0).sample(((&kernelContext_0)->tex0_sampler_0), (_S1.st0_0))) * _S1.color_0;
    ;
    thread float4 c_1 = layered_0(_S2, (((&kernelContext_0)->tex1_texture_0).sample(((&kernelContext_0)->tex1_sampler_0), (_S1.st1_0))) * _S1.color_0);
    if(((&kernelContext_0)->fs_0->soft_0.x) > 0.0f)
    {
        c_1.xyz = pow(saturate(c_1.xyz), float3((&kernelContext_0)->fs_0->soft_0.x) );
    }
    pixelOutput_0 _S3 = { c_1 };
    return _S3;
}

