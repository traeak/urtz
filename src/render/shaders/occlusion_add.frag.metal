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
    int each_0;
    int smallest_0;
    float2 cells_0;
    float2 unused_0;
};

struct KernelContext_0
{
    OcclusionUniforms_0 constant* u_0;
    texture2d<float, access::sample> occlusion_texture_0;
    sampler occlusion_sampler_0;
    texture2d<float, access::sample> depths_texture_0;
    sampler depths_sampler_0;
    texture2d<float, access::sample> halves_texture_0;
    sampler halves_sampler_0;
};

float depthAt_0(float2 uv_0, KernelContext_0 thread* kernelContext_0)
{
    return ((kernelContext_0->depths_texture_0).sample((kernelContext_0->depths_sampler_0), (uv_0), level((0.0f)))).x;
}

bool counts_0(float z_0)
{
    bool _S1;
    if(0.30000001192092896f < z_0)
    {
        _S1 = z_0 < 1.0f;
    }
    else
    {
        _S1 = false;
    }
    return _S1;
}

float distanceOf_0(float z_1, KernelContext_0 thread* kernelContext_1)
{
    return kernelContext_1->u_0->range_0.y / (2.0f * z_1 - 1.0f + kernelContext_1->u_0->range_0.x);
}

float2 slope_0(float2 uv_1, float z_2, KernelContext_0 thread* kernelContext_2)
{
    float2 d_0 = kernelContext_2->u_0->depthTexel_0;
    float2 _S2 = float2(kernelContext_2->u_0->depthTexel_0.x, 0.0f);
    float _S3 = depthAt_0(uv_1 - _S2, kernelContext_2);
    float l_0 = z_2 - _S3;
    float _S4 = depthAt_0(uv_1 + _S2, kernelContext_2);
    float r_0 = _S4 - z_2;
    float2 _S5 = float2(0.0f, d_0.y);
    float _S6 = depthAt_0(uv_1 - _S5, kernelContext_2);
    float t_0 = z_2 - _S6;
    float _S7 = depthAt_0(uv_1 + _S5, kernelContext_2);
    float b_0 = _S7 - z_2;
    float _S8;
    if((abs(l_0)) < (abs(r_0)))
    {
        _S8 = l_0;
    }
    else
    {
        _S8 = r_0;
    }
    float _S9;
    if((abs(t_0)) < (abs(b_0)))
    {
        _S9 = t_0;
    }
    else
    {
        _S9 = b_0;
    }
    return float2(_S8, _S9);
}

float unitsPerDepth_0(float dist_0, KernelContext_0 thread* kernelContext_3)
{
    return 2.0f * dist_0 * dist_0 / abs(kernelContext_3->u_0->range_0.y);
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], OcclusionUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> occlusion_texture_1 [[texture(1)]], sampler occlusion_sampler_1 [[sampler(1)]], texture2d<float, access::sample> depths_texture_1 [[texture(0)]], sampler depths_sampler_1 [[sampler(0)]], texture2d<float, access::sample> halves_texture_1 [[texture(2)]], sampler halves_sampler_1 [[sampler(2)]])
{
    thread KernelContext_0 kernelContext_4;
    (&kernelContext_4)->u_0 = u_1;
    (&kernelContext_4)->occlusion_texture_0 = occlusion_texture_1;
    (&kernelContext_4)->occlusion_sampler_0 = occlusion_sampler_1;
    (&kernelContext_4)->depths_texture_0 = depths_texture_1;
    (&kernelContext_4)->depths_sampler_0 = depths_sampler_1;
    (&kernelContext_4)->halves_texture_0 = halves_texture_1;
    (&kernelContext_4)->halves_sampler_0 = halves_sampler_1;
    float2 uv_2 = pos_0.xy * u_1->texel_0;
    float2 pixel_0 = floor(uv_2 / u_1->depthTexel_0);
    float2 _S10 = float2(2.0f) ;
    float2 first_0 = floor(pixel_0 / _S10);
    float2 _S11 = first_0 + float2(1.0f) ;
    float4 _S12 = ((occlusion_texture_1).gather((occlusion_sampler_1), (_S11 * u_1->along_0), int2(0), metal::component((int(3)))));
    float4 _S13 = float4(1.0f) ;
    if(all(_S13 <= _S12))
    {
        discard_fragment();
    }
    float _S14 = depthAt_0(uv_2, &kernelContext_4);
    if(!counts_0(_S14))
    {
        discard_fragment();
    }
    float _S15 = distanceOf_0(_S14, &kernelContext_4);
    float2 _S16 = slope_0((pixel_0 + float2(0.5f) ) * u_1->depthTexel_0, _S14, &kernelContext_4);
    float2 part_0 = pixel_0 / _S10 - first_0;
    float4 _S17 = (((&kernelContext_4)->halves_texture_0).gather(((&kernelContext_4)->halves_sampler_0), (_S11 * (&kernelContext_4)->u_0->cells_0), int2(0), metal::component((int(0)))));
    float4 x_0 = float4(0.0f, 1.0f, 1.0f, 0.0f);
    float4 y_0 = float4(1.0f, 1.0f, 0.0f, 0.0f);
    float _S18 = part_0.x;
    float _S19 = part_0.y;
    float4 w_0 = mix(float4((1.0f - _S18)) , float4(_S18) , x_0) * mix(float4((1.0f - _S19)) , float4(_S19) , y_0);
    float4 _S20 = float4(2.0f) ;
    float4 _S21 = abs(_S17 - float4(_S14)  - (x_0 * _S20 - float4((_S18 * 2.0f)) ) * float4(_S16.x)  - (y_0 * _S20 - float4((_S19 * 2.0f)) ) * float4(_S16.y) );
    float _S22 = unitsPerDepth_0(_S15, &kernelContext_4);
    float4 w_1 = w_0 * select(float4(int4(int(0)) ), saturate(_S13 - _S21 * float4(_S22)  / float4((0.10000000149011612f * (&kernelContext_4)->u_0->radius_0 + 0.0099999997764825821f * _S15)) ) + float4(0.0010000000474974513f) , ((float4(0.30000001192092896f) ) < _S17) && (_S17 < _S13));
    float sum_0 = dot(w_1, float4(int4(int(1)) ));
    if(sum_0 <= 0.0f)
    {
        discard_fragment();
    }
    float c_0 = dot(w_1, _S12) / sum_0;
    pixelOutput_0 _S23 = { float4(c_0, c_0, c_0, 1.0f) };
    return _S23;
}

