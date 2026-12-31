#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
uint firstbithigh_0(uint value_0)
{
    if(value_0 == 0U)
    {
        return 4294967295U;
    }
    uint _S1 = clz(value_0);
    return 31U - _S1;
}

constant array<float, int(16)> turn_0 = { { 0.0f, 8.0f, 2.0f, 10.0f, 12.0f, 4.0f, 14.0f, 6.0f, 3.0f, 11.0f, 1.0f, 9.0f, 15.0f, 7.0f, 13.0f, 5.0f } };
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
    texture2d<float, access::sample> depths_texture_0;
    sampler depths_sampler_0;
};

float depthAt_0(float2 uv_0, KernelContext_0 thread* kernelContext_0)
{
    return ((kernelContext_0->depths_texture_0).sample((kernelContext_0->depths_sampler_0), (uv_0), level((0.0f)))).x;
}

bool counts_0(float z_0)
{
    bool _S2;
    if(0.30000001192092896f < z_0)
    {
        _S2 = z_0 < 1.0f;
    }
    else
    {
        _S2 = false;
    }
    return _S2;
}

float4 pack_0(float light_0, float z_1)
{
    uint d_0 = uint(z_1 * 1.6777215e+07f + 0.5f);
    return float4(float3(float(d_0 >> 16U), float((d_0 >> 8U) & 255U), float(d_0 & 255U)) / float3(255.0f) , light_0);
}

float distanceOf_0(float z_2, KernelContext_0 thread* kernelContext_1)
{
    return kernelContext_1->u_0->range_0.y / (2.0f * z_2 - 1.0f + kernelContext_1->u_0->range_0.x);
}

float2 slope_0(float2 uv_1, float z_3, KernelContext_0 thread* kernelContext_2)
{
    float2 d_1 = kernelContext_2->u_0->depthTexel_0;
    float2 _S3 = float2(kernelContext_2->u_0->depthTexel_0.x, 0.0f);
    float _S4 = depthAt_0(uv_1 - _S3, kernelContext_2);
    float l_0 = z_3 - _S4;
    float _S5 = depthAt_0(uv_1 + _S3, kernelContext_2);
    float r_0 = _S5 - z_3;
    float2 _S6 = float2(0.0f, d_1.y);
    float _S7 = depthAt_0(uv_1 - _S6, kernelContext_2);
    float t_0 = z_3 - _S7;
    float _S8 = depthAt_0(uv_1 + _S6, kernelContext_2);
    float b_0 = _S8 - z_3;
    float _S9;
    if((abs(l_0)) < (abs(r_0)))
    {
        _S9 = l_0;
    }
    else
    {
        _S9 = r_0;
    }
    float _S10;
    if((abs(t_0)) < (abs(b_0)))
    {
        _S10 = t_0;
    }
    else
    {
        _S10 = b_0;
    }
    return float2(_S9, _S10);
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], OcclusionUniforms_0 constant* u_1 [[buffer(0)]], texture2d<float, access::sample> depths_texture_1 [[texture(0)]], sampler depths_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_3;
    (&kernelContext_3)->u_0 = u_1;
    (&kernelContext_3)->depths_texture_0 = depths_texture_1;
    (&kernelContext_3)->depths_sampler_0 = depths_sampler_1;
    float2 _S11 = pos_0.xy;
    float _S12 = depthAt_0(_S11 * u_1->depthTexel_0, &kernelContext_3);
    if(!counts_0(_S12))
    {
        pixelOutput_0 _S13 = { pack_0(1.0f, 0.0f) };
        return _S13;
    }
    float2 low_0 = (&kernelContext_3)->u_0->view_0.xy * (&kernelContext_3)->u_0->cells_0;
    float2 size_0 = ((&kernelContext_3)->u_0->view_0.zw - (&kernelContext_3)->u_0->view_0.xy) * (&kernelContext_3)->u_0->cells_0;
    float2 wide_0 = float2(2.0f)  / size_0 * (&kernelContext_3)->u_0->lens_0.xy;
    float2 from_0 = - low_0 * wide_0 + ((&kernelContext_3)->u_0->lens_0.zw * float2(1.0f, -1.0f) - float2(1.0f) ) * (&kernelContext_3)->u_0->lens_0.xy;
    float2 across_0 = _S11 * wide_0 + from_0;
    float3 _S14 = float3(across_0, 1.0f);
    float _S15 = distanceOf_0(_S12, &kernelContext_3);
    float3 p_0 = _S14 * float3(_S15) ;
    float _S16 = p_0.z;
    if(2500.0f <= _S16)
    {
        pixelOutput_0 _S17 = { pack_0(1.0f, _S12) };
        return _S17;
    }
    float2 _S18 = slope_0(_S11 * u_1->depthTexel_0, _S12, &kernelContext_3);
    float _S19 = across_0.x;
    float _S20 = across_0.y;
    float3 _S21 = float3(_S19 + wide_0.x, _S20, 1.0f);
    float _S22 = distanceOf_0(_S12 + _S18.x, &kernelContext_3);
    float3 right_0 = _S21 * float3(_S22)  - p_0;
    float3 _S23 = float3(_S19, _S20 + wide_0.y, 1.0f);
    float _S24 = distanceOf_0(_S12 + _S18.y, &kernelContext_3);
    float3 normal_0 = normalize(cross(right_0, _S23 * float3(_S24)  - p_0));
    float3 normal_1;
    if(0.0f < (dot(normal_0, p_0)))
    {
        normal_1 = - normal_0;
    }
    else
    {
        normal_1 = normal_0;
    }
    float _S25 = size_0.y;
    float pixels_0 = (&kernelContext_3)->u_0->radius_0 / (_S16 * (&kernelContext_3)->u_0->lens_0.y) * 0.5f * _S25;
    if(pixels_0 < 1.0f)
    {
        pixelOutput_0 _S26 = { pack_0(1.0f, _S12) };
        return _S26;
    }
    float unsure_0 = 8.0f * (&kernelContext_3)->u_0->radius_0 / pixels_0;
    float most_0 = 0.20000000298023224f * _S25;
    float radius_1 = (&kernelContext_3)->u_0->radius_0 * min(1.0f, most_0 / pixels_0);
    float _S27 = min(pixels_0, most_0);
    int2 four_0 = int2(_S11) & (int2(int(3)) );
    float t_1 = (turn_0[four_0.y * int(4) + four_0.x] + 0.5f) / 16.0f;
    float2 _S28 = max(low_0, float2(int2(int(0)) ));
    float2 _S29 = float2(0.5f) ;
    float2 _S30 = (_S28 + min(low_0 + size_0, (&kernelContext_3)->u_0->cells_0)) * _S29;
    float2 _S31 = _S30 - _S28;
    float _S32 = t_1 * 6.2831854820251465f;
    thread float2 way_0;
    thread float _S33 = way_0.x;
    float _S34 = (sincos((_S32), *(&_S33)));
    way_0.x = _S33;
    way_0.y = _S34;
    float step_0 = _S27 / 16.0f;
    float _S35 = step_0 * t_1;
    float _S36 = 1.0f / (radius_1 * radius_1);
    float _S37 = -0.25f - 0.0020000000949949026f * _S16 - dot(p_0, normal_1);
    float _S38 = 1.0f + unsure_0 * unsure_0;
    float2 _S39 = float2((&kernelContext_3)->u_0->range_0.x - 1.0f, 2.0f) / float2((&kernelContext_3)->u_0->range_0.y) ;
    float _S40 = max(_S35, 1.0f);
    float2 at_0 = _S11 + way_0 * float2(_S40) ;
    float far_0 = _S35 + step_0;
    float2 _S41 = float2(-0.7373688817024231f) ;
    float2 _S42 = float2(0.67549031972885132f) ;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_0 = clamp(int(firstbithigh_0(uint(_S40))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S43 = uint(level_0);
    uint2 _S44 = uint2(_S43) ;
    int2 cell_0 = int2(at_0) >> _S44;
    float _S45 = _S39.x;
    float _S46 = _S39.y;
    float3 other_0 = float3((float2(cell_0 << _S44) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_0) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S43)) ), level((float(level_0))))).x)) ;
    float3 v_0 = other_0 - p_0;
    float d2_0 = dot(v_0, v_0);
    float near_0 = saturate(1.0f - d2_0 * _S36);
    float dark_0 = near_0 * near_0 * max(dot(other_0, normal_1) + _S37, 0.0f) / (d2_0 + _S38);
    float _S47;
    if(all((abs(at_0 - _S30)) <= _S31))
    {
        _S47 = dark_0;
    }
    else
    {
        _S47 = 0.0f;
    }
    float _S48 = max(far_0, 1.0f);
    float2 at_1 = _S11 + way_0 * float2(_S48) ;
    float far_1 = far_0 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_1 = clamp(int(firstbithigh_0(uint(_S48))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S49 = uint(level_1);
    uint2 _S50 = uint2(_S49) ;
    int2 cell_1 = int2(at_1) >> _S50;
    float3 other_1 = float3((float2(cell_1 << _S50) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_1) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S49)) ), level((float(level_1))))).x)) ;
    float3 v_1 = other_1 - p_0;
    float d2_1 = dot(v_1, v_1);
    float near_1 = saturate(1.0f - d2_1 * _S36);
    float dark_1 = near_1 * near_1 * max(dot(other_1, normal_1) + _S37, 0.0f) / (d2_1 + _S38);
    float _S51;
    if(all((abs(at_1 - _S30)) <= _S31))
    {
        _S51 = dark_1;
    }
    else
    {
        _S51 = 0.0f;
    }
    float sum_0 = _S47 + _S51;
    float _S52 = max(far_1, 1.0f);
    float2 at_2 = _S11 + way_0 * float2(_S52) ;
    float far_2 = far_1 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_2 = clamp(int(firstbithigh_0(uint(_S52))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S53 = uint(level_2);
    uint2 _S54 = uint2(_S53) ;
    int2 cell_2 = int2(at_2) >> _S54;
    float3 other_2 = float3((float2(cell_2 << _S54) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_2) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S53)) ), level((float(level_2))))).x)) ;
    float3 v_2 = other_2 - p_0;
    float d2_2 = dot(v_2, v_2);
    float near_2 = saturate(1.0f - d2_2 * _S36);
    float dark_2 = near_2 * near_2 * max(dot(other_2, normal_1) + _S37, 0.0f) / (d2_2 + _S38);
    if(all((abs(at_2 - _S30)) <= _S31))
    {
        _S47 = dark_2;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_1 = sum_0 + _S47;
    float _S55 = max(far_2, 1.0f);
    float2 at_3 = _S11 + way_0 * float2(_S55) ;
    float far_3 = far_2 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_3 = clamp(int(firstbithigh_0(uint(_S55))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S56 = uint(level_3);
    uint2 _S57 = uint2(_S56) ;
    int2 cell_3 = int2(at_3) >> _S57;
    float3 other_3 = float3((float2(cell_3 << _S57) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_3) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S56)) ), level((float(level_3))))).x)) ;
    float3 v_3 = other_3 - p_0;
    float d2_3 = dot(v_3, v_3);
    float near_3 = saturate(1.0f - d2_3 * _S36);
    float dark_3 = near_3 * near_3 * max(dot(other_3, normal_1) + _S37, 0.0f) / (d2_3 + _S38);
    if(all((abs(at_3 - _S30)) <= _S31))
    {
        _S47 = dark_3;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_2 = sum_1 + _S47;
    float _S58 = max(far_3, 1.0f);
    float2 at_4 = _S11 + way_0 * float2(_S58) ;
    float far_4 = far_3 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_4 = clamp(int(firstbithigh_0(uint(_S58))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S59 = uint(level_4);
    uint2 _S60 = uint2(_S59) ;
    int2 cell_4 = int2(at_4) >> _S60;
    float3 other_4 = float3((float2(cell_4 << _S60) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_4) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S59)) ), level((float(level_4))))).x)) ;
    float3 v_4 = other_4 - p_0;
    float d2_4 = dot(v_4, v_4);
    float near_4 = saturate(1.0f - d2_4 * _S36);
    float dark_4 = near_4 * near_4 * max(dot(other_4, normal_1) + _S37, 0.0f) / (d2_4 + _S38);
    if(all((abs(at_4 - _S30)) <= _S31))
    {
        _S47 = dark_4;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_3 = sum_2 + _S47;
    float _S61 = max(far_4, 1.0f);
    float2 at_5 = _S11 + way_0 * float2(_S61) ;
    float far_5 = far_4 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_5 = clamp(int(firstbithigh_0(uint(_S61))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S62 = uint(level_5);
    uint2 _S63 = uint2(_S62) ;
    int2 cell_5 = int2(at_5) >> _S63;
    float3 other_5 = float3((float2(cell_5 << _S63) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_5) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S62)) ), level((float(level_5))))).x)) ;
    float3 v_5 = other_5 - p_0;
    float d2_5 = dot(v_5, v_5);
    float near_5 = saturate(1.0f - d2_5 * _S36);
    float dark_5 = near_5 * near_5 * max(dot(other_5, normal_1) + _S37, 0.0f) / (d2_5 + _S38);
    if(all((abs(at_5 - _S30)) <= _S31))
    {
        _S47 = dark_5;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_4 = sum_3 + _S47;
    float _S64 = max(far_5, 1.0f);
    float2 at_6 = _S11 + way_0 * float2(_S64) ;
    float far_6 = far_5 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_6 = clamp(int(firstbithigh_0(uint(_S64))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S65 = uint(level_6);
    uint2 _S66 = uint2(_S65) ;
    int2 cell_6 = int2(at_6) >> _S66;
    float3 other_6 = float3((float2(cell_6 << _S66) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_6) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S65)) ), level((float(level_6))))).x)) ;
    float3 v_6 = other_6 - p_0;
    float d2_6 = dot(v_6, v_6);
    float near_6 = saturate(1.0f - d2_6 * _S36);
    float dark_6 = near_6 * near_6 * max(dot(other_6, normal_1) + _S37, 0.0f) / (d2_6 + _S38);
    if(all((abs(at_6 - _S30)) <= _S31))
    {
        _S47 = dark_6;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_5 = sum_4 + _S47;
    float _S67 = max(far_6, 1.0f);
    float2 at_7 = _S11 + way_0 * float2(_S67) ;
    float far_7 = far_6 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_7 = clamp(int(firstbithigh_0(uint(_S67))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S68 = uint(level_7);
    uint2 _S69 = uint2(_S68) ;
    int2 cell_7 = int2(at_7) >> _S69;
    float3 other_7 = float3((float2(cell_7 << _S69) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_7) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S68)) ), level((float(level_7))))).x)) ;
    float3 v_7 = other_7 - p_0;
    float d2_7 = dot(v_7, v_7);
    float near_7 = saturate(1.0f - d2_7 * _S36);
    float dark_7 = near_7 * near_7 * max(dot(other_7, normal_1) + _S37, 0.0f) / (d2_7 + _S38);
    if(all((abs(at_7 - _S30)) <= _S31))
    {
        _S47 = dark_7;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_6 = sum_5 + _S47;
    float _S70 = max(far_7, 1.0f);
    float2 at_8 = _S11 + way_0 * float2(_S70) ;
    float far_8 = far_7 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_8 = clamp(int(firstbithigh_0(uint(_S70))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S71 = uint(level_8);
    uint2 _S72 = uint2(_S71) ;
    int2 cell_8 = int2(at_8) >> _S72;
    float3 other_8 = float3((float2(cell_8 << _S72) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_8) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S71)) ), level((float(level_8))))).x)) ;
    float3 v_8 = other_8 - p_0;
    float d2_8 = dot(v_8, v_8);
    float near_8 = saturate(1.0f - d2_8 * _S36);
    float dark_8 = near_8 * near_8 * max(dot(other_8, normal_1) + _S37, 0.0f) / (d2_8 + _S38);
    if(all((abs(at_8 - _S30)) <= _S31))
    {
        _S47 = dark_8;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_7 = sum_6 + _S47;
    float _S73 = max(far_8, 1.0f);
    float2 at_9 = _S11 + way_0 * float2(_S73) ;
    float far_9 = far_8 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_9 = clamp(int(firstbithigh_0(uint(_S73))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S74 = uint(level_9);
    uint2 _S75 = uint2(_S74) ;
    int2 cell_9 = int2(at_9) >> _S75;
    float3 other_9 = float3((float2(cell_9 << _S75) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_9) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S74)) ), level((float(level_9))))).x)) ;
    float3 v_9 = other_9 - p_0;
    float d2_9 = dot(v_9, v_9);
    float near_9 = saturate(1.0f - d2_9 * _S36);
    float dark_9 = near_9 * near_9 * max(dot(other_9, normal_1) + _S37, 0.0f) / (d2_9 + _S38);
    if(all((abs(at_9 - _S30)) <= _S31))
    {
        _S47 = dark_9;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_8 = sum_7 + _S47;
    float _S76 = max(far_9, 1.0f);
    float2 at_10 = _S11 + way_0 * float2(_S76) ;
    float far_10 = far_9 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_10 = clamp(int(firstbithigh_0(uint(_S76))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S77 = uint(level_10);
    uint2 _S78 = uint2(_S77) ;
    int2 cell_10 = int2(at_10) >> _S78;
    float3 other_10 = float3((float2(cell_10 << _S78) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_10) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S77)) ), level((float(level_10))))).x)) ;
    float3 v_10 = other_10 - p_0;
    float d2_10 = dot(v_10, v_10);
    float near_10 = saturate(1.0f - d2_10 * _S36);
    float dark_10 = near_10 * near_10 * max(dot(other_10, normal_1) + _S37, 0.0f) / (d2_10 + _S38);
    if(all((abs(at_10 - _S30)) <= _S31))
    {
        _S47 = dark_10;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_9 = sum_8 + _S47;
    float _S79 = max(far_10, 1.0f);
    float2 at_11 = _S11 + way_0 * float2(_S79) ;
    float far_11 = far_10 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_11 = clamp(int(firstbithigh_0(uint(_S79))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S80 = uint(level_11);
    uint2 _S81 = uint2(_S80) ;
    int2 cell_11 = int2(at_11) >> _S81;
    float3 other_11 = float3((float2(cell_11 << _S81) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_11) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S80)) ), level((float(level_11))))).x)) ;
    float3 v_11 = other_11 - p_0;
    float d2_11 = dot(v_11, v_11);
    float near_11 = saturate(1.0f - d2_11 * _S36);
    float dark_11 = near_11 * near_11 * max(dot(other_11, normal_1) + _S37, 0.0f) / (d2_11 + _S38);
    if(all((abs(at_11 - _S30)) <= _S31))
    {
        _S47 = dark_11;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_10 = sum_9 + _S47;
    float _S82 = max(far_11, 1.0f);
    float2 at_12 = _S11 + way_0 * float2(_S82) ;
    float far_12 = far_11 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_12 = clamp(int(firstbithigh_0(uint(_S82))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S83 = uint(level_12);
    uint2 _S84 = uint2(_S83) ;
    int2 cell_12 = int2(at_12) >> _S84;
    float3 other_12 = float3((float2(cell_12 << _S84) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_12) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S83)) ), level((float(level_12))))).x)) ;
    float3 v_12 = other_12 - p_0;
    float d2_12 = dot(v_12, v_12);
    float near_12 = saturate(1.0f - d2_12 * _S36);
    float dark_12 = near_12 * near_12 * max(dot(other_12, normal_1) + _S37, 0.0f) / (d2_12 + _S38);
    if(all((abs(at_12 - _S30)) <= _S31))
    {
        _S47 = dark_12;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_11 = sum_10 + _S47;
    float _S85 = max(far_12, 1.0f);
    float2 at_13 = _S11 + way_0 * float2(_S85) ;
    float far_13 = far_12 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_13 = clamp(int(firstbithigh_0(uint(_S85))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S86 = uint(level_13);
    uint2 _S87 = uint2(_S86) ;
    int2 cell_13 = int2(at_13) >> _S87;
    float3 other_13 = float3((float2(cell_13 << _S87) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_13) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S86)) ), level((float(level_13))))).x)) ;
    float3 v_13 = other_13 - p_0;
    float d2_13 = dot(v_13, v_13);
    float near_13 = saturate(1.0f - d2_13 * _S36);
    float dark_13 = near_13 * near_13 * max(dot(other_13, normal_1) + _S37, 0.0f) / (d2_13 + _S38);
    if(all((abs(at_13 - _S30)) <= _S31))
    {
        _S47 = dark_13;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_12 = sum_11 + _S47;
    float _S88 = max(far_13, 1.0f);
    float2 at_14 = _S11 + way_0 * float2(_S88) ;
    float far_14 = far_13 + step_0;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_14 = clamp(int(firstbithigh_0(uint(_S88))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S89 = uint(level_14);
    uint2 _S90 = uint2(_S89) ;
    int2 cell_14 = int2(at_14) >> _S90;
    float3 other_14 = float3((float2(cell_14 << _S90) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_14) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S89)) ), level((float(level_14))))).x)) ;
    float3 v_14 = other_14 - p_0;
    float d2_14 = dot(v_14, v_14);
    float near_14 = saturate(1.0f - d2_14 * _S36);
    float dark_14 = near_14 * near_14 * max(dot(other_14, normal_1) + _S37, 0.0f) / (d2_14 + _S38);
    if(all((abs(at_14 - _S30)) <= _S31))
    {
        _S47 = dark_14;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_13 = sum_12 + _S47;
    float _S91 = max(far_14, 1.0f);
    float2 at_15 = _S11 + way_0 * float2(_S91) ;
    way_0 = way_0 * _S41 + float2(- way_0.y, way_0.x) * _S42;
    int level_15 = clamp(int(firstbithigh_0(uint(_S91))) - int(4), int(0), (&kernelContext_3)->u_0->smallest_0);
    uint _S92 = uint(level_15);
    uint2 _S93 = uint2(_S92) ;
    int2 cell_15 = int2(at_15) >> _S93;
    float3 other_15 = float3((float2(cell_15 << _S93) + _S29) * wide_0 + from_0, 1.0f) / float3((_S45 + _S46 * (((&kernelContext_3)->depths_texture_0).sample(((&kernelContext_3)->depths_sampler_0), ((float2(cell_15) + _S29) * u_1->depthTexel_0 * float2(float(int(1) << _S92)) ), level((float(level_15))))).x)) ;
    float3 v_15 = other_15 - p_0;
    float d2_15 = dot(v_15, v_15);
    float near_15 = saturate(1.0f - d2_15 * _S36);
    float dark_15 = near_15 * near_15 * max(dot(other_15, normal_1) + _S37, 0.0f) / (d2_15 + _S38);
    if(all((abs(at_15 - _S30)) <= _S31))
    {
        _S47 = dark_15;
    }
    else
    {
        _S47 = 0.0f;
    }
    float sum_14 = sum_13 + _S47;
    pixelOutput_0 _S94 = { pack_0(1.0f - saturate((&kernelContext_3)->u_0->strength_0 * sum_14 * radius_1 / 16.0f * 1.5f) * saturate((2500.0f - _S16) / 1500.0f), _S12) };
    return _S94;
}

