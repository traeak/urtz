#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct SmaaUniforms_0
{
    float4 metrics_0;
};

struct KernelContext_0
{
    SmaaUniforms_0 constant* smaa_0;
    texture2d<float, access::sample> scene_texture_0;
    sampler scene_sampler_0;
    texture2d<float, access::sample> weights_texture_0;
    sampler weights_sampler_0;
};

float2 texcoordOf_0(float4 pos_0, KernelContext_0 thread* kernelContext_0)
{
    return pos_0.xy * kernelContext_0->smaa_0->metrics_0.xy;
}

void SMAANeighborhoodBlendingVS_0(float2 texcoord_0, float4 thread* offset_0, KernelContext_0 thread* kernelContext_1)
{
    *offset_0 = fma(kernelContext_1->smaa_0->metrics_0.xyxy, float4(1.0f, 0.0f, 0.0f, 1.0f), texcoord_0.xyxy);
    return;
}

void SMAAMovc_0(bool2 cond_0, float2 thread* variable_0, float2 value_0)
{
    if(cond_0.x)
    {
        (*variable_0).x = value_0.x;
    }
    if(cond_0.y)
    {
        (*variable_0).y = value_0.y;
    }
    return;
}

void SMAAMovc_1(bool4 cond_1, float4 thread* variable_1, float4 value_1)
{
    bool2 _S1 = cond_1.xy;
    thread float2 _S2 = (*variable_1).xy;
    SMAAMovc_0(_S1, &_S2, value_1.xy);
    (*variable_1).xy = _S2;
    bool2 _S3 = cond_1.zw;
    thread float2 _S4 = (*variable_1).zw;
    SMAAMovc_0(_S3, &_S4, value_1.zw);
    (*variable_1).zw = _S4;
    return;
}

float4 SMAANeighborhoodBlendingPS_0(float2 texcoord_1, float4 offset_1, texture2d<float, access::sample> colorTex_texture_0, sampler colorTex_sampler_0, texture2d<float, access::sample> blendTex_texture_0, sampler blendTex_sampler_0, KernelContext_0 thread* kernelContext_2)
{
    thread float4 a_0;
    a_0.x = ((blendTex_texture_0).sample((blendTex_sampler_0), (offset_1.xy), level((0.0f)))).w;
    a_0.y = ((blendTex_texture_0).sample((blendTex_sampler_0), (offset_1.zw), level((0.0f)))).y;
    a_0.wz = ((blendTex_texture_0).sample((blendTex_sampler_0), (texcoord_1), level((0.0f)))).xz;
    if((dot(a_0, float4(1.0f, 1.0f, 1.0f, 1.0f))) < 9.9999997473787516e-06f)
    {
        return ((colorTex_texture_0).sample((colorTex_sampler_0), (texcoord_1), level((0.0f))));
    }
    else
    {
        bool h_0 = (max(a_0.x, a_0.z)) > (max(a_0.y, a_0.w));
        thread float4 blendingOffset_0 = float4(0.0f, a_0.y, 0.0f, a_0.w);
        thread float2 blendingWeight_0 = a_0.yw;
        SMAAMovc_1(bool4(h_0, h_0, h_0, h_0), &blendingOffset_0, float4(a_0.x, 0.0f, a_0.z, 0.0f));
        SMAAMovc_0(bool2(h_0, h_0), &blendingWeight_0, a_0.xz);
        float2 _S5 = blendingWeight_0 / float2(dot(blendingWeight_0, float2(1.0f, 1.0f))) ;
        blendingWeight_0 = _S5;
        float4 blendingCoord_0 = fma(blendingOffset_0, float4(kernelContext_2->smaa_0->metrics_0.xy, - kernelContext_2->smaa_0->metrics_0.xy), texcoord_1.xyxy);
        return float4(_S5.x)  * ((colorTex_texture_0).sample((colorTex_sampler_0), (blendingCoord_0.xy), level((0.0f)))) + float4(_S5.y)  * ((colorTex_texture_0).sample((colorTex_sampler_0), (blendingCoord_0.zw), level((0.0f))));
    }
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_1 [[position]], SmaaUniforms_0 constant* smaa_1 [[buffer(0)]], texture2d<float, access::sample> scene_texture_1 [[texture(0)]], sampler scene_sampler_1 [[sampler(0)]], texture2d<float, access::sample> weights_texture_1 [[texture(1)]], sampler weights_sampler_1 [[sampler(1)]])
{
    thread KernelContext_0 kernelContext_3;
    (&kernelContext_3)->smaa_0 = smaa_1;
    (&kernelContext_3)->scene_texture_0 = scene_texture_1;
    (&kernelContext_3)->scene_sampler_0 = scene_sampler_1;
    (&kernelContext_3)->weights_texture_0 = weights_texture_1;
    (&kernelContext_3)->weights_sampler_0 = weights_sampler_1;
    float2 _S6 = texcoordOf_0(pos_1, &kernelContext_3);
    thread float4 offset_2;
    SMAANeighborhoodBlendingVS_0(_S6, &offset_2, &kernelContext_3);
    float4 _S7 = SMAANeighborhoodBlendingPS_0(_S6, offset_2, (&kernelContext_3)->scene_texture_0, (&kernelContext_3)->scene_sampler_0, (&kernelContext_3)->weights_texture_0, (&kernelContext_3)->weights_sampler_0, &kernelContext_3);
    pixelOutput_0 _S8 = { _S7 };
    return _S8;
}

