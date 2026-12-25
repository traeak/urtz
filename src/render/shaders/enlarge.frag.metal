#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct EnlargeUniforms_0
{
    float4 from_0;
    float2 to_0;
    float2 ratio_0;
    float2 texel_0;
    float2 unused_0;
};

struct KernelContext_0
{
    EnlargeUniforms_0 constant* u_0;
    texture2d<float, access::sample> small_texture_0;
    sampler small_sampler_0;
};

float4 at_0(float2 p_0, KernelContext_0 thread* kernelContext_0)
{
    float2 _S1 = float2(0.5f) ;
    return ((kernelContext_0->small_texture_0).sample((kernelContext_0->small_sampler_0), (clamp(p_0, kernelContext_0->u_0->from_0.xy + _S1, kernelContext_0->u_0->from_0.zw - _S1) * kernelContext_0->u_0->texel_0), level((0.0f))));
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], EnlargeUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> small_texture_1 [[texture(0)]], sampler small_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_1;
    (&kernelContext_1)->u_0 = u_1;
    (&kernelContext_1)->small_texture_0 = small_texture_1;
    (&kernelContext_1)->small_sampler_0 = small_sampler_1;
    float2 p_1 = (pos_0.xy - u_1->to_0) * u_1->ratio_0 + u_1->from_0.xy;
    float2 _S2 = float2(0.5f) ;
    float2 c_0 = floor(p_1 - _S2) + _S2;
    float2 f_0 = p_1 - c_0;
    float2 _S3 = _S2 * f_0;
    float2 _S4 = float2(1.0f) ;
    float2 _S5 = float2(-0.5f) ;
    float2 w0_0 = f_0 * (_S5 + f_0 * (_S4 - _S3));
    float2 _S6 = f_0 * f_0;
    float2 _S7 = float2(1.5f)  * f_0;
    float2 w2_0 = f_0 * (_S2 + f_0 * (float2(2.0f)  - _S7));
    float2 w3_0 = _S6 * (_S5 + _S3);
    float2 w12_0 = _S4 + _S6 * (float2(-2.5f)  + _S7) + w2_0;
    float2 mid_0 = c_0 + w2_0 / w12_0;
    float4 _S8 = at_0(mid_0, &kernelContext_1);
    float _S9 = w12_0.x;
    float _S10 = w12_0.y;
    float _S11 = _S9 * _S10;
    float3 sum_0 = _S8.xyz * float3(_S11) ;
    float _S12 = c_0.x;
    float _S13 = mid_0.y;
    float4 _S14 = at_0(float2(_S12 - 1.0f, _S13), &kernelContext_1);
    float _S15 = w0_0.x;
    float3 sum_1 = sum_0 + _S14.xyz * float3((_S15 * _S10)) ;
    float4 _S16 = at_0(float2(_S12 + 2.0f, _S13), &kernelContext_1);
    float _S17 = w3_0.x;
    float3 sum_2 = sum_1 + _S16.xyz * float3((_S17 * _S10)) ;
    float _S18 = mid_0.x;
    float _S19 = c_0.y;
    float4 _S20 = at_0(float2(_S18, _S19 - 1.0f), &kernelContext_1);
    float _S21 = w0_0.y;
    float3 sum_3 = sum_2 + _S20.xyz * float3((_S9 * _S21)) ;
    float4 _S22 = at_0(float2(_S18, _S19 + 2.0f), &kernelContext_1);
    float _S23 = w3_0.y;
    float3 sum_4 = sum_3 + _S22.xyz * float3((_S9 * _S23)) ;
    float all_0 = _S11 + (_S15 + _S17) * _S10 + _S9 * (_S21 + _S23);
    float4 _S24 = at_0(c_0, &kernelContext_1);
    float3 a_0 = _S24.xyz;
    float4 _S25 = at_0(c_0 + float2(1.0f, 0.0f), &kernelContext_1);
    float3 b_0 = _S25.xyz;
    float4 _S26 = at_0(c_0 + float2(0.0f, 1.0f), &kernelContext_1);
    float3 d_0 = _S26.xyz;
    float4 _S27 = at_0(c_0 + float2(1.0f, 1.0f), &kernelContext_1);
    float3 e_0 = _S27.xyz;
    pixelOutput_0 _S28 = { float4(clamp(sum_4 / float3(all_0) , min(min(a_0, b_0), min(d_0, e_0)), max(max(a_0, b_0), max(d_0, e_0))), _S8.w) };
    return _S28;
}

