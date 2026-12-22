#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct OcclusionUniforms_0
{
    float4 view_0;
    float4 lens_0;
    float2 range_0;
    float radius_0;
    float strength_0;
    float2 depthTexel_0;
    float2 texel_0;
    float2 along_0;
    float2 unused_0;
};

struct KernelContext_0
{
    OcclusionUniforms_0 constant* u_0;
    texture2d<float, access::sample> depths_texture_0;
    sampler depths_sampler_0;
};

float2 center_0(float2 pixel_0, KernelContext_0 thread* kernelContext_0)
{
    return (floor(pixel_0) * float2(2.0f)  + float2(0.5f) ) * kernelContext_0->u_0->depthTexel_0;
}

float depthAt_0(float2 uv_0, KernelContext_0 thread* kernelContext_1)
{
    return ((kernelContext_1->depths_texture_0).sample((kernelContext_1->depths_sampler_0), (uv_0), level((0.0f)))).x;
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], OcclusionUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> depths_texture_1 [[texture(0)]], sampler depths_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_2;
    (&kernelContext_2)->u_0 = u_1;
    (&kernelContext_2)->depths_texture_0 = depths_texture_1;
    (&kernelContext_2)->depths_sampler_0 = depths_sampler_1;
    float2 _S1 = center_0(pos_0.xy, &kernelContext_2);
    float _S2 = depthAt_0(_S1, &kernelContext_2);
    pixelOutput_0 _S3 = { float4(_S2, 0.0f, 0.0f, 1.0f) };
    return _S3;
}

