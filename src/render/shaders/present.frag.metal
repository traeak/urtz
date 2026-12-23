#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
uint bayer_0(uint2 p_0)
{
    uint _S1 = p_0.y;
    uint a_0 = (p_0.x) ^ _S1;
    return ((((((a_0 & 1U) << 5U) | ((_S1 & 1U) << 4U)) | ((a_0 & 2U) << 2U)) | ((_S1 & 2U) << 1U)) | ((a_0 & 4U) >> 1U)) | ((_S1 & 4U) >> 2U);
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct pixelInput_0
{
    float2 uv_0 [[user(TEXCOORD)]];
};

struct SLANG_ParameterGroup_Look_0
{
    float contrast_0;
    float saturation_0;
    float2 unused_0;
};

struct KernelContext_0
{
    texture2d<float, access::sample> scene_texture_0;
    sampler scene_sampler_0;
    texture2d<float, access::sample> ramp_texture_0;
    sampler ramp_sampler_0;
    SLANG_ParameterGroup_Look_0 constant* Look_0;
};

[[fragment]] pixelOutput_0 fsMain(pixelInput_0 _S2 [[stage_in]], float4 pos_0 [[position]], texture2d<float, access::sample> scene_texture_1 [[texture(0)]], sampler scene_sampler_1 [[sampler(0)]], texture2d<float, access::sample> ramp_texture_1 [[texture(1)]], sampler ramp_sampler_1 [[sampler(1)]], SLANG_ParameterGroup_Look_0 constant* Look_1 [[buffer(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->scene_texture_0 = scene_texture_1;
    (&kernelContext_0)->scene_sampler_0 = scene_sampler_1;
    (&kernelContext_0)->ramp_texture_0 = ramp_texture_1;
    (&kernelContext_0)->ramp_sampler_0 = ramp_sampler_1;
    (&kernelContext_0)->Look_0 = Look_1;
    ;
    float3 _S3 = float3(255.0f) ;
    float3 idx_0 = ((((&kernelContext_0)->scene_texture_0).sample(((&kernelContext_0)->scene_sampler_0), (_S2.uv_0))).xyz * _S3 + float3(0.5f) ) / float3(256.0f) ;
    float2 _S4 = float2(idx_0.x, 0.5f);
    ;
    float _S5 = (((&kernelContext_0)->ramp_texture_0).sample(((&kernelContext_0)->ramp_sampler_0), (_S4))).x;
    float2 _S6 = float2(idx_0.y, 0.5f);
    ;
    float _S7 = (((&kernelContext_0)->ramp_texture_0).sample(((&kernelContext_0)->ramp_sampler_0), (_S6))).y;
    float2 _S8 = float2(idx_0.z, 0.5f);
    ;
    float3 c_0 = float3(_S5, _S7, (((&kernelContext_0)->ramp_texture_0).sample(((&kernelContext_0)->ramp_sampler_0), (_S8))).z);
    float3 c_1 = mix(c_0, c_0 * c_0 * (float3(3.0f)  - float3(2.0f)  * c_0), float3((&kernelContext_0)->Look_0->contrast_0) );
    pixelOutput_0 _S9 = { float4(floor(saturate(mix(float3(dot(c_1, float3(0.29899999499320984f, 0.58700001239776611f, 0.11400000005960464f))) , c_1, float3((&kernelContext_0)->Look_0->saturation_0) )) * _S3 + float3(((float(bayer_0(uint2(pos_0.xy))) + 0.5f) / 64.0f)) ) / _S3, 1.0f) };
    return _S9;
}

