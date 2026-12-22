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
};

float2 texcoordOf_0(float4 pos_0, KernelContext_0 thread* kernelContext_0)
{
    return pos_0.xy * kernelContext_0->smaa_0->metrics_0.xy;
}

void SMAAEdgeDetectionVS_0(float2 texcoord_0, array<float4, int(3)> thread* offset_0, KernelContext_0 thread* kernelContext_1)
{
    float4 _S1 = texcoord_0.xyxy;
    (*offset_0)[int(0)] = fma(kernelContext_1->smaa_0->metrics_0.xyxy, float4(-1.0f, 0.0f, 0.0f, -1.0f), _S1);
    (*offset_0)[int(1)] = fma(kernelContext_1->smaa_0->metrics_0.xyxy, float4(1.0f, 0.0f, 0.0f, 1.0f), _S1);
    (*offset_0)[int(2)] = fma(kernelContext_1->smaa_0->metrics_0.xyxy, float4(-2.0f, 0.0f, 0.0f, -2.0f), _S1);
    return;
}

float2 SMAAColorEdgeDetectionPS_0(float2 texcoord_1, const array<float4, int(3)> thread* offset_1, texture2d<float, access::sample> colorTex_texture_0, sampler colorTex_sampler_0)
{
    float2 threshold_0 = float2(0.05000000074505806f, 0.05000000074505806f);
    float3 C_0 = ((colorTex_texture_0).sample((colorTex_sampler_0), (texcoord_1), level((0.0f)))).xyz;
    float3 t_0 = abs(C_0 - ((colorTex_texture_0).sample((colorTex_sampler_0), ((*offset_1)[int(0)].xy), level((0.0f)))).xyz);
    thread float4 delta_0;
    delta_0.x = max(max(t_0.x, t_0.y), t_0.z);
    float3 t_1 = abs(C_0 - ((colorTex_texture_0).sample((colorTex_sampler_0), ((*offset_1)[int(0)].zw), level((0.0f)))).xyz);
    delta_0.y = max(max(t_1.x, t_1.y), t_1.z);
    float2 _S2 = step(threshold_0, delta_0.xy);
    thread float2 edges_0 = _S2;
    if((dot(_S2, float2(1.0f, 1.0f))) == 0.0f)
    {
        discard_fragment();
    }
    float3 t_2 = abs(C_0 - ((colorTex_texture_0).sample((colorTex_sampler_0), ((*offset_1)[int(1)].xy), level((0.0f)))).xyz);
    delta_0.z = max(max(t_2.x, t_2.y), t_2.z);
    float3 t_3 = abs(C_0 - ((colorTex_texture_0).sample((colorTex_sampler_0), ((*offset_1)[int(1)].zw), level((0.0f)))).xyz);
    delta_0.w = max(max(t_3.x, t_3.y), t_3.z);
    float2 _S3 = max(delta_0.xy, delta_0.zw);
    float3 t_4 = abs(C_0 - ((colorTex_texture_0).sample((colorTex_sampler_0), ((*offset_1)[int(2)].xy), level((0.0f)))).xyz);
    delta_0.z = max(max(t_4.x, t_4.y), t_4.z);
    float3 t_5 = abs(C_0 - ((colorTex_texture_0).sample((colorTex_sampler_0), ((*offset_1)[int(2)].zw), level((0.0f)))).xyz);
    delta_0.w = max(max(t_5.x, t_5.y), t_5.z);
    float2 _S4 = max(_S3.xy, delta_0.zw);
    edges_0.xy = edges_0.xy * step(float2(max(_S4.x, _S4.y)) , float2(2.0f)  * delta_0.xy);
    return edges_0;
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_1 [[position]], SmaaUniforms_0 constant* smaa_1 [[buffer(0)]], texture2d<float, access::sample> scene_texture_1 [[texture(0)]], sampler scene_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_2;
    (&kernelContext_2)->smaa_0 = smaa_1;
    (&kernelContext_2)->scene_texture_0 = scene_texture_1;
    (&kernelContext_2)->scene_sampler_0 = scene_sampler_1;
    float2 _S5 = texcoordOf_0(pos_1, &kernelContext_2);
    thread array<float4, int(3)> offset_2;
    SMAAEdgeDetectionVS_0(_S5, &offset_2, &kernelContext_2);
    thread array<float4, int(3)> _S6 = offset_2;
    float2 _S7 = SMAAColorEdgeDetectionPS_0(_S5, &_S6, (&kernelContext_2)->scene_texture_0, (&kernelContext_2)->scene_sampler_0);
    pixelOutput_0 _S8 = { float4(_S7, 0.0f, 0.0f) };
    return _S8;
}

