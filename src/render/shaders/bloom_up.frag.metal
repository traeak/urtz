#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

struct BloomUniforms_0
{
    float2 texel_0;
    float2 from_0;
    float4 view_0;
    float threshold_0;
    float strength_0;
    float2 unused_0;
};

struct KernelContext_0
{
    BloomUniforms_0 constant* bloom_0;
    texture2d<float, access::sample> source_texture_0;
    sampler source_sampler_0;
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], BloomUniforms_0 constant* bloom_1 [[buffer(0)]], texture2d<float, access::sample> source_texture_1 [[texture(0)]], sampler source_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->bloom_0 = bloom_1;
    (&kernelContext_0)->source_texture_0 = source_texture_1;
    (&kernelContext_0)->source_sampler_0 = source_sampler_1;
    float2 _S1 = pos_0.xy;
    float2 _S2 = _S1 * bloom_1->texel_0;
    float2 _S3 = bloom_1->from_0;
    float3 _S4 = float3(int3(int(0)) );
    int y_0 = int(-1);
    float3 c_0 = _S4;
    for(;;)
    {
        if(y_0 <= int(1))
        {
        }
        else
        {
            break;
        }
        int x_0 = int(-1);
        for(;;)
        {
            if(x_0 <= int(1))
            {
            }
            else
            {
                break;
            }
            float3 c_1 = c_0 + (((&kernelContext_0)->source_texture_0).sample(((&kernelContext_0)->source_sampler_0), (_S2 + _S3 * float2(float(x_0), float(y_0))), level((0.0f)))).xyz * float3((float((int(2) - abs(x_0)) * (int(2) - abs(y_0))) / 16.0f)) ;
            x_0 = x_0 + int(1);
            c_0 = c_1;
        }
        y_0 = y_0 + int(1);
    }
    float3 c_2 = c_0 * float3((&kernelContext_0)->bloom_0->strength_0) ;
    if(((&kernelContext_0)->bloom_0->threshold_0) < 0.0f)
    {
        pixelOutput_0 _S5 = { float4(c_2, 0.0f) };
        return _S5;
    }
    float3 c_3 = c_2 / float3((1.0f + max(c_2.x, max(c_2.y, c_2.z)) / 0.5f)) ;
    pixelOutput_0 _S6 = { float4(max(c_3 + float3(((fract(52.982917785644531f * fract(dot(_S1, float2(0.067110560834407806f, 0.0058371499180793762f)))) - 0.5f) / 255.0f))  * saturate(c_3 * float3(255.0f) ), _S4), 0.0f) };
    return _S6;
}

