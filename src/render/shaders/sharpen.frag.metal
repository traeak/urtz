#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct SharpenUniforms_0
{
    float4 step_0;
    float4 view_0;
    float amount_0;
    float3 unused_0;
};

struct KernelContext_0
{
    SharpenUniforms_0 constant* u_0;
    texture2d<float, access::sample> scene_texture_0;
    sampler scene_sampler_0;
};

float luma_0(float2 uv_0, KernelContext_0 thread* kernelContext_0)
{
    float2 _S1 = float2(0.5f) ;
    return dot(((kernelContext_0->scene_texture_0).sample((kernelContext_0->scene_sampler_0), (clamp(uv_0, (kernelContext_0->u_0->view_0.xy + _S1) * kernelContext_0->u_0->step_0.xy, (kernelContext_0->u_0->view_0.zw - _S1) * kernelContext_0->u_0->step_0.xy)), level((0.0f)))).xyz, float3(0.29899999499320984f, 0.58700001239776611f, 0.11400000005960464f));
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], SharpenUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> scene_texture_1 [[texture(0)]], sampler scene_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_1;
    (&kernelContext_1)->u_0 = u_1;
    (&kernelContext_1)->scene_texture_0 = scene_texture_1;
    (&kernelContext_1)->scene_sampler_0 = scene_sampler_1;
    float2 _S2 = pos_0.xy;
    float2 uv_1 = _S2 * u_1->step_0.xy;
    float4 _S3 = ((scene_texture_1).sample((scene_sampler_1), (uv_1), level((0.0f))));
    bool _S4;
    if(any(_S2 < (u_1->view_0.xy)))
    {
        _S4 = true;
    }
    else
    {
        _S4 = any((u_1->view_0.zw) < _S2);
    }
    if(_S4)
    {
        pixelOutput_0 _S5 = { _S3 };
        return _S5;
    }
    float _S6 = luma_0(uv_1, &kernelContext_1);
    float _S7 = luma_0(uv_1 - float2(0.0f, u_1->step_0.w), &kernelContext_1);
    float _S8 = luma_0(uv_1 + float2(0.0f, u_1->step_0.w), &kernelContext_1);
    float _S9 = luma_0(uv_1 - float2(u_1->step_0.z, 0.0f), &kernelContext_1);
    float _S10 = luma_0(uv_1 + float2(u_1->step_0.z, 0.0f), &kernelContext_1);
    float _S11 = min(_S6, min(min(_S7, _S8), min(_S9, _S10)));
    float _S12 = max(_S6, max(max(_S7, _S8), max(_S9, _S10)));
    float amount_1 = (&kernelContext_1)->u_0->amount_0 * smoothstep(0.0058823530562222004f, 0.019607843831181526f, _S12 - _S11);
    float past_0 = amount_1 * min(0.20000000298023224f * _S12, 0.059999998658895493f);
    pixelOutput_0 _S13 = { float4(saturate(_S3.xyz * float3((max(clamp(_S6 + amount_1 * 2.0f * (_S6 - (_S7 + _S8 + _S9 + _S10) / 4.0f), _S11 - past_0, _S12 + past_0), 0.0f) / max(_S6, 0.0039215688593685627f))) ), _S3.w) };
    return _S13;
}

