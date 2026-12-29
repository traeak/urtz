#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct Relief_0
{
    float2 st_0;
    float3 normal_0;
    float open_0;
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
    FSUniforms_0 constant* fs_0;
    texture2d<float, access::sample> rises_texture_0;
    sampler rises_sampler_0;
    texture2d<float, access::sample> tex1_texture_0;
    sampler tex1_sampler_0;
    texture2d<float, access::sample> tex0_texture_0;
    sampler tex0_sampler_0;
    texture2d<float, access::sample> third_texture_0;
    sampler third_sampler_0;
    texture2d<float, access::sample> from_texture_0;
    sampler from_sampler_0;
};

Relief_0 reliefOf_0(float3 place_0, float2 st_1, float3 flat_0, float amount_0, KernelContext_0 thread* kernelContext_0)
{
    float3 dx_0 = dfdx(place_0);
    float2 sx_0 = dfdx(st_1);
    float2 sy_0 = dfdy(st_1);
    float3 a_0 = cross(dfdy(place_0), flat_0);
    float3 b_0 = cross(flat_0, dx_0);
    float area_0 = dot(dx_0, a_0);
    float area_1;
    if((abs(area_0)) < 9.999999960041972e-13f)
    {
        area_1 = 9.999999960041972e-13f;
    }
    else
    {
        area_1 = area_0;
    }
    float3 s_0 = (a_0 * float3(sx_0.x)  + b_0 * float3(sy_0.x) ) / float3(area_1) ;
    float3 t_0 = (a_0 * float3(sx_0.y)  + b_0 * float3(sy_0.y) ) / float3(area_1) ;
    float3 eye_0 = kernelContext_0->fs_0->relief_0.xyz - place_0;
    float away_0 = length(eye_0);
    float3 eye_1 = eye_0 / float3(max(away_0, 0.0010000000474974513f)) ;
    float2 _S1 = float2(dot(s_0, eye_1), dot(t_0, eye_1)) / float2(max(dot(flat_0, eye_1), 0.30000001192092896f)) ;
    float reach_0 = 2.0f * amount_0 * saturate(2.0f - away_0 / 300.0f);
    thread Relief_0 r_0;
    (&r_0)->st_0 = st_1;
    if(reach_0 > 0.0f)
    {
        float down_0 = 0.0f;
        int n_0 = int(0);
        for(;;)
        {
            if(n_0 < int(3))
            {
            }
            else
            {
                break;
            }
            float down_1 = mix(down_0, (1.0f - ((kernelContext_0->rises_texture_0).sample((kernelContext_0->rises_sampler_0), ((&r_0)->st_0), gradient2d((sx_0), (sy_0)))).z) * reach_0, 0.69999998807907104f);
            (&r_0)->st_0 = st_1 - _S1 * float2(down_1) ;
            int _S2 = n_0 + int(1);
            down_0 = down_1;
            n_0 = _S2;
        }
    }
    float4 _S3 = ((kernelContext_0->rises_texture_0).sample((kernelContext_0->rises_sampler_0), ((&r_0)->st_0), gradient2d((sx_0), (sy_0))));
    float2 lean_0 = (_S3.xy * float2(255.0f)  - float2(128.0f) ) / float2(127.0f) ;
    float2 lean_1 = lean_0 * float2(amount_0) ;
    float3 _S4 = float3(9.99999968265522539e-21f) ;
    (&r_0)->normal_0 = normalize(normalize(s_0 + _S4) * float3(lean_1.x)  - normalize(t_0 + _S4) * float3(lean_1.y)  + flat_0 * float3(max(sqrt(saturate(1.0f - dot(lean_0, lean_0))), 0.05000000074505806f)) );
    (&r_0)->open_0 = mix(1.0f, _S3.w, min(amount_0, 1.0f));
    return r_0;
}

float grain_0(float3 p_0, KernelContext_0 thread* kernelContext_1)
{
    float3 cell_0 = floor(p_0);
    float3 f_0 = p_0 - cell_0;
    float3 u_0 = f_0 * f_0 * f_0 * (f_0 * (f_0 * float3(6.0f)  - float3(15.0f) ) + float3(10.0f) );
    float3 du_0 = float3(30.0f)  * f_0 * f_0 * (f_0 * (f_0 - float3(2.0f) ) + float3(1.0f) );
    float2 at_0 = fract((cell_0.xy + float2(37.0f, 17.0f) * float2(cell_0.z)  + float2(1.0f) ) / float2(256.0f) );
    float4 _S5 = ((kernelContext_1->third_texture_0).gather((kernelContext_1->third_sampler_0), (at_0), int2(0), metal::component((int(0)))));
    float4 _S6 = float4(2.0f) ;
    float4 _S7 = float4(1.0f) ;
    float4 l_0 = _S5 * _S6 - _S7;
    float4 _S8 = ((kernelContext_1->third_texture_0).gather((kernelContext_1->third_sampler_0), (at_0), int2(0), metal::component((int(1)))));
    float4 h_0 = _S8 * _S6 - _S7;
    float _S9 = l_0.w;
    float _S10 = l_0.z;
    float _S11 = l_0.x;
    float4 low_0 = float4(_S9, _S10 - _S9, _S11 - _S9, _S9 - _S10 - _S11 + l_0.y);
    float _S12 = h_0.w;
    float _S13 = h_0.z;
    float _S14 = h_0.x;
    float4 high_0 = float4(_S12, _S13 - _S12, _S14 - _S12, _S12 - _S13 - _S14 + h_0.y) - low_0;
    float4 z_0 = low_0 + high_0 * float4(u_0.z) ;
    float _S15 = z_0.y;
    float _S16 = u_0.x;
    float _S17 = z_0.z;
    float _S18 = u_0.y;
    float _S19 = z_0.w;
    float _S20 = _S19 * _S16;
    return 0.5f * (z_0.x + _S15 * _S16 + _S17 * _S18 + _S20 * _S18) + 0.30000001192092896f * dot(float3(_S15 + _S19 * _S18, _S17 + _S20, high_0.x + high_0.y * _S16 + high_0.z * _S18 + high_0.w * _S16 * _S18) * du_0, float3(0.44999998807907104f, 0.30000001192092896f, 0.8399999737739563f));
}

float grainOf_0(float3 place_1, float2 st_2, KernelContext_0 thread* kernelContext_2)
{
    float3 dx_1 = dfdx(place_1);
    float3 dy_0 = dfdy(place_1);
    float pixel_0 = sqrt(max(dot(dx_1, dx_1), dot(dy_0, dy_0)));
    float2 size_0 = float2(float((kernelContext_2->fs_0->detailSize_0) >> 16U), float((kernelContext_2->fs_0->detailSize_0) & 65535U));
    float2 tx_0 = dfdx(st_2) * size_0;
    float2 ty_0 = dfdy(st_2) * size_0;
    float _S21 = pixel_0 / max(sqrt(max(dot(tx_0, tx_0), dot(ty_0, ty_0))), 9.99999997475242708e-07f);
    int n_1 = int(0);
    float wide_0 = 1.6000000238418579f;
    float sum_0 = 0.0f;
    for(;;)
    {
        if(n_1 < int(4))
        {
        }
        else
        {
            break;
        }
        float _S22 = saturate(wide_0 / max(pixel_0, 9.99999997475242708e-07f) * 0.5f - 1.0f) * saturate(2.0f * _S21 / wide_0 - 0.5f);
        if(_S22 > 0.0f)
        {
            float _S23 = grain_0(place_1 / float3(wide_0)  + float3((float(n_1) * 17.299999237060547f)) , kernelContext_2);
            sum_0 = sum_0 + _S22 * _S23;
        }
        float wide_1 = wide_0 * 0.44999998807907104f;
        n_1 = n_1 + int(1);
        wide_0 = wide_1;
    }
    return sum_0;
}

float leaning_0(float3 normal_1, float3 flat_1, float3 to_0)
{
    float level_0 = dot(flat_1, to_0);
    return clamp(1.0f + (dot(normal_1, to_0) - level_0) / max(level_0, 0.34999999403953552f), 0.0f, 2.0f);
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

[[fragment]] pixelOutput_0 fsRelief(pixelInput_0 _S24 [[stage_in]], float4 pos_0 [[position]], FSUniforms_0 constant* fs_1 [[buffer(0)]], texture2d<float, access::sample> rises_texture_1 [[texture(3)]], sampler rises_sampler_1 [[sampler(3)]], texture2d<float, access::sample> tex1_texture_1 [[texture(1)]], sampler tex1_sampler_1 [[sampler(1)]], texture2d<float, access::sample> tex0_texture_1 [[texture(0)]], sampler tex0_sampler_1 [[sampler(0)]], texture2d<float, access::sample> third_texture_1 [[texture(2)]], sampler third_sampler_1 [[sampler(2)]], texture2d<float, access::sample> from_texture_1 [[texture(4)]], sampler from_sampler_1 [[sampler(4)]])
{
    thread KernelContext_0 kernelContext_3;
    (&kernelContext_3)->fs_0 = fs_1;
    (&kernelContext_3)->rises_texture_0 = rises_texture_1;
    (&kernelContext_3)->rises_sampler_0 = rises_sampler_1;
    (&kernelContext_3)->tex1_texture_0 = tex1_texture_1;
    (&kernelContext_3)->tex1_sampler_0 = tex1_sampler_1;
    (&kernelContext_3)->tex0_texture_0 = tex0_texture_1;
    (&kernelContext_3)->tex0_sampler_0 = tex0_sampler_1;
    (&kernelContext_3)->third_texture_0 = third_texture_1;
    (&kernelContext_3)->third_sampler_0 = third_sampler_1;
    (&kernelContext_3)->from_texture_0 = from_texture_1;
    (&kernelContext_3)->from_sampler_0 = from_sampler_1;
    float amount_1 = abs(fs_1->relief_0.w);
    bool second_0 = (fs_1->relief_0.w) < 0.0f;
    float2 st_3;
    if(second_0)
    {
        st_3 = _S24.st1_0;
    }
    else
    {
        st_3 = _S24.st0_0;
    }
    float2 at_1;
    if(second_0)
    {
        at_1 = _S24.st0_0;
    }
    else
    {
        at_1 = _S24.st1_0;
    }
    float3 flat_2 = normalize(cross(dfdx(_S24.local_0), dfdy(_S24.local_0)) + float3(9.99999968265522539e-21f) );
    float3 flat_3;
    if((dot(flat_2, fs_1->relief_0.xyz - _S24.local_0)) < 0.0f)
    {
        flat_3 = - flat_2;
    }
    else
    {
        flat_3 = flat_2;
    }
    Relief_0 _S25 = reliefOf_0(_S24.local_0, st_3, flat_3, amount_1, &kernelContext_3);
    float2 sx_1 = dfdx(st_3);
    float2 sy_1 = dfdy(st_3);
    thread float4 c_0;
    float4 _S26;
    if(second_0)
    {
        _S26 = (((&kernelContext_3)->tex1_texture_0).sample(((&kernelContext_3)->tex1_sampler_0), (_S25.st_0), gradient2d((sx_1), (sy_1))));
    }
    else
    {
        _S26 = (((&kernelContext_3)->tex0_texture_0).sample(((&kernelContext_3)->tex0_sampler_0), (_S25.st_0), gradient2d((sx_1), (sy_1))));
    }
    c_0 = _S26;
    if(second_0)
    {
        ;
        _S26 = (((&kernelContext_3)->tex0_texture_0).sample(((&kernelContext_3)->tex0_sampler_0), (at_1)));
    }
    else
    {
        ;
        _S26 = (((&kernelContext_3)->tex1_texture_0).sample(((&kernelContext_3)->tex1_sampler_0), (at_1)));
    }
    c_0 = c_0 * (_S24.color_0 * _S26);
    if(((&kernelContext_3)->fs_0->detail_0) != 0.0f)
    {
        float3 _S27 = c_0.xyz;
        float _S28 = abs((&kernelContext_3)->fs_0->detail_0);
        float _S29 = grainOf_0(_S24.local_0, st_3, &kernelContext_3);
        c_0.xyz = _S27 * float3(max(1.0f + _S28 * _S29, 0.0f)) ;
    }
    ;
    float3 to_1 = (((&kernelContext_3)->from_texture_0).sample(((&kernelContext_3)->from_sampler_0), (at_1))).xyz * float3(2.0f)  - float3(1.0f) ;
    float far_0 = length(to_1);
    if(far_0 > 0.25f)
    {
        c_0.xyz = c_0.xyz * float3(leaning_0(_S25.normal_0, flat_3, to_1 / float3(far_0) )) ;
    }
    c_0.xyz = c_0.xyz * float3(_S25.open_0) ;
    if(((&kernelContext_3)->fs_0->soft_0.x) > 0.0f)
    {
        c_0.xyz = pow(saturate(c_0.xyz), float3((&kernelContext_3)->fs_0->soft_0.x) );
    }
    pixelOutput_0 _S30 = { c_0 };
    return _S30;
}

