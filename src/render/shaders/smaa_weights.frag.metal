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
    texture2d<float, access::sample> edges_texture_0;
    sampler edges_sampler_0;
    texture2d<float, access::sample> area_texture_0;
    sampler area_sampler_0;
    texture2d<float, access::sample> search_texture_0;
    sampler search_sampler_0;
};

float2 texcoordOf_0(float4 pos_0, KernelContext_0 thread* kernelContext_0)
{
    return pos_0.xy * kernelContext_0->smaa_0->metrics_0.xy;
}

void SMAABlendingWeightCalculationVS_0(float2 texcoord_0, float2 thread* pixcoord_0, array<float4, int(3)> thread* offset_0, KernelContext_0 thread* kernelContext_1)
{
    *pixcoord_0 = texcoord_0 * kernelContext_1->smaa_0->metrics_0.zw;
    float4 _S1 = texcoord_0.xyxy;
    float4 _S2 = fma(kernelContext_1->smaa_0->metrics_0.xyxy, float4(-0.25f, -0.125f, 1.25f, -0.125f), _S1);
    (*offset_0)[int(0)] = _S2;
    float4 _S3 = fma(kernelContext_1->smaa_0->metrics_0.xyxy, float4(-0.125f, -0.25f, -0.125f, 1.25f), _S1);
    (*offset_0)[int(1)] = _S3;
    (*offset_0)[int(2)] = fma(kernelContext_1->smaa_0->metrics_0.xxyy, float4(-2.0f, 2.0f, -2.0f, 2.0f) * float4(32.0f) , float4(_S2.xz, _S3.yw));
    return;
}

float2 SMAASearchDiag1_0(texture2d<float, access::sample> edgesTex_texture_0, sampler edgesTex_sampler_0, float2 texcoord_1, float2 dir_0, float2 thread* e_0, KernelContext_0 thread* kernelContext_2)
{
    thread float4 coord_0 = float4(texcoord_1, -1.0f, 1.0f);
    float3 _S4 = float3(kernelContext_2->smaa_0->metrics_0.xy, 1.0f);
    for(;;)
    {
        bool _S5;
        if((coord_0.z) < 15.0f)
        {
            _S5 = (coord_0.w) > 0.89999997615814209f;
        }
        else
        {
            _S5 = false;
        }
        if(_S5)
        {
        }
        else
        {
            break;
        }
        coord_0.xyz = fma(_S4, float3(dir_0, 1.0f), coord_0.xyz);
        float2 _S6 = ((edgesTex_texture_0).sample((edgesTex_sampler_0), (coord_0.xy), level((0.0f)))).xy;
        *e_0 = _S6;
        coord_0.w = dot(_S6, float2(0.5f, 0.5f));
    }
    return coord_0.zw;
}

float4 SMAADecodeDiagBilinearAccess_0(float4 e_1)
{
    thread float4 _S7 = e_1;
    float2 _S8 = e_1.xz;
    _S7.xz = _S8 * abs(float2(5.0f)  * _S8 - float2(3.75f) );
    return round(_S7);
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

float2 SMAAAreaDiag_0(texture2d<float, access::sample> areaTex_texture_0, sampler areaTex_sampler_0, float2 dist_0, float2 e_2, float offset_1)
{
    float2 _S9 = float2(160.0f, 560.0f);
    float2 _S10 = float2(1.0f) ;
    thread float2 texcoord_2 = fma(_S10 / _S9, fma(float2(20.0f, 20.0f), e_2, dist_0), float2(0.5f)  * (_S10 / _S9));
    texcoord_2.x = texcoord_2.x + 0.5f;
    texcoord_2.y = texcoord_2.y + 0.1428571492433548f * offset_1;
    return ((areaTex_texture_0).sample((areaTex_sampler_0), (texcoord_2), level((0.0f)))).xy;
}

float2 SMAADecodeDiagBilinearAccess_1(float2 e_3)
{
    thread float2 _S11 = e_3;
    float _S12 = e_3.x;
    _S11.x = _S12 * abs(5.0f * _S12 - 3.75f);
    return round(_S11);
}

float2 SMAASearchDiag2_0(texture2d<float, access::sample> edgesTex_texture_1, sampler edgesTex_sampler_1, float2 texcoord_3, float2 dir_1, float2 thread* e_4, KernelContext_0 thread* kernelContext_3)
{
    thread float4 coord_1 = float4(texcoord_3, -1.0f, 1.0f);
    coord_1.x = coord_1.x + 0.25f * kernelContext_3->smaa_0->metrics_0.x;
    float3 _S13 = float3(kernelContext_3->smaa_0->metrics_0.xy, 1.0f);
    for(;;)
    {
        bool _S14;
        if((coord_1.z) < 15.0f)
        {
            _S14 = (coord_1.w) > 0.89999997615814209f;
        }
        else
        {
            _S14 = false;
        }
        if(_S14)
        {
        }
        else
        {
            break;
        }
        coord_1.xyz = fma(_S13, float3(dir_1, 1.0f), coord_1.xyz);
        float2 _S15 = SMAADecodeDiagBilinearAccess_1(((edgesTex_texture_1).sample((edgesTex_sampler_1), (coord_1.xy), level((0.0f)))).xy);
        *e_4 = _S15;
        coord_1.w = dot(_S15, float2(0.5f, 0.5f));
    }
    return coord_1.zw;
}

float2 SMAACalculateDiagWeights_0(texture2d<float, access::sample> edgesTex_texture_2, sampler edgesTex_sampler_2, texture2d<float, access::sample> areaTex_texture_1, sampler areaTex_sampler_1, float2 texcoord_4, float2 e_5, float4 subsampleIndices_0, KernelContext_0 thread* kernelContext_4)
{
    float2 weights_0 = float2(0.0f, 0.0f);
    thread float4 d_0;
    thread float2 end_0;
    if((e_5.x) > 0.0f)
    {
        float2 _S16 = SMAASearchDiag1_0(edgesTex_texture_2, edgesTex_sampler_2, texcoord_4, float2(-1.0f, 1.0f), &end_0, kernelContext_4);
        d_0.xz = _S16;
        d_0.x = d_0.x + float((end_0.y) > 0.89999997615814209f);
    }
    else
    {
        d_0.xz = weights_0;
    }
    float2 _S17 = SMAASearchDiag1_0(edgesTex_texture_2, edgesTex_sampler_2, texcoord_4, float2(1.0f, -1.0f), &end_0, kernelContext_4);
    d_0.yw = _S17;
    float2 weights_1;
    if((d_0.x + d_0.y) > 2.0f)
    {
        float4 coords_0 = fma(float4(- d_0.x + 0.25f, d_0.x, d_0.y, - d_0.y - 0.25f), kernelContext_4->smaa_0->metrics_0.xyxy, texcoord_4.xyxy);
        thread float4 c_0;
        c_0.xy = ((edgesTex_texture_2).sample((edgesTex_sampler_2), (coords_0.xy), level((0.0f)), (int2(int(-1), int(0))))).xy;
        c_0.zw = ((edgesTex_texture_2).sample((edgesTex_sampler_2), (coords_0.zw), level((0.0f)), (int2(int(1), int(0))))).xy;
        c_0.yxwz = SMAADecodeDiagBilinearAccess_0(c_0.xyzw);
        thread float2 cc_0 = fma(float2(2.0f, 2.0f), c_0.xz, c_0.yw);
        SMAAMovc_0((step(float2(0.89999997615814209f) , d_0.zw)) != (float2(0.0f) ), &cc_0, weights_0);
        weights_1 = SMAAAreaDiag_0(areaTex_texture_1, areaTex_sampler_1, d_0.xy, cc_0, subsampleIndices_0.z);
    }
    else
    {
        weights_1 = weights_0;
    }
    float2 _S18 = SMAASearchDiag2_0(edgesTex_texture_2, edgesTex_sampler_2, texcoord_4, float2(-1.0f, -1.0f), &end_0, kernelContext_4);
    d_0.xz = _S18;
    int2 _S19 = int2(int(1), int(0));
    if((((edgesTex_texture_2).sample((edgesTex_sampler_2), (texcoord_4), level((0.0f)), (_S19))).x) > 0.0f)
    {
        float2 _S20 = SMAASearchDiag2_0(edgesTex_texture_2, edgesTex_sampler_2, texcoord_4, float2(1.0f, 1.0f), &end_0, kernelContext_4);
        d_0.yw = _S20;
        d_0.y = d_0.y + float((end_0.y) > 0.89999997615814209f);
    }
    else
    {
        d_0.yw = weights_0;
    }
    if((d_0.x + d_0.y) > 2.0f)
    {
        float4 coords_1 = fma(float4(- d_0.x, - d_0.x, d_0.y, d_0.y), kernelContext_4->smaa_0->metrics_0.xyxy, texcoord_4.xyxy);
        thread float4 c_1;
        float2 _S21 = coords_1.xy;
        c_1.x = ((edgesTex_texture_2).sample((edgesTex_sampler_2), (_S21), level((0.0f)), (int2(int(-1), int(0))))).y;
        c_1.y = ((edgesTex_texture_2).sample((edgesTex_sampler_2), (_S21), level((0.0f)), (int2(int(0), int(-1))))).x;
        c_1.zw = ((edgesTex_texture_2).sample((edgesTex_sampler_2), (coords_1.zw), level((0.0f)), (_S19))).yx;
        thread float2 cc_1 = fma(float2(2.0f, 2.0f), c_1.xz, c_1.yw);
        SMAAMovc_0((step(float2(0.89999997615814209f) , d_0.zw)) != (float2(0.0f) ), &cc_1, weights_0);
        weights_1 = weights_1 + SMAAAreaDiag_0(areaTex_texture_1, areaTex_sampler_1, d_0.xy, cc_1, subsampleIndices_0.w).yx;
    }
    return weights_1;
}

float SMAASearchLength_0(texture2d<float, access::sample> searchTex_texture_0, sampler searchTex_sampler_0, float2 e_6, float offset_2)
{
    float2 _S22 = float2(66.0f, 33.0f);
    float2 _S23 = float2(64.0f, 16.0f);
    float2 _S24 = float2(1.0f) ;
    return ((searchTex_texture_0).sample((searchTex_sampler_0), (fma((_S22 * float2(0.5f, -1.0f) + float2(-1.0f, 1.0f)) * (_S24 / _S23), e_6, (_S22 * float2(offset_2, 1.0f) + float2(0.5f, -0.5f)) * (_S24 / _S23))), level((0.0f)))).x;
}

float SMAASearchXLeft_0(texture2d<float, access::sample> edgesTex_texture_3, sampler edgesTex_sampler_3, texture2d<float, access::sample> searchTex_texture_1, sampler searchTex_sampler_1, float2 texcoord_5, float end_1, KernelContext_0 thread* kernelContext_5)
{
    float _S25;
    float2 _S26 = float2(0.0f, 1.0f);
    float2 _S27 = texcoord_5;
    float2 e_7 = _S26;
    for(;;)
    {
        float _S28 = _S27.x;
        _S25 = _S28;
        bool _S29;
        if(_S28 > end_1)
        {
            _S29 = (e_7.y) > 0.82810002565383911f;
        }
        else
        {
            _S29 = false;
        }
        bool _S30;
        if(_S29)
        {
            _S30 = (e_7.x) == 0.0f;
        }
        else
        {
            _S30 = false;
        }
        if(_S30)
        {
        }
        else
        {
            break;
        }
        float2 _S31 = ((edgesTex_texture_3).sample((edgesTex_sampler_3), (_S27), level((0.0f)))).xy;
        _S27 = fma(- float2(2.0f, 0.0f), kernelContext_5->smaa_0->metrics_0.xy, _S27);
        e_7 = _S31;
    }
    return fma(kernelContext_5->smaa_0->metrics_0.x, fma(-2.0078740119934082f, SMAASearchLength_0(searchTex_texture_1, searchTex_sampler_1, e_7, 0.0f), 3.25f), _S25);
}

float SMAASearchXRight_0(texture2d<float, access::sample> edgesTex_texture_4, sampler edgesTex_sampler_4, texture2d<float, access::sample> searchTex_texture_2, sampler searchTex_sampler_2, float2 texcoord_6, float end_2, KernelContext_0 thread* kernelContext_6)
{
    float _S32;
    float2 _S33 = float2(0.0f, 1.0f);
    float2 _S34 = texcoord_6;
    float2 e_8 = _S33;
    for(;;)
    {
        float _S35 = _S34.x;
        _S32 = _S35;
        bool _S36;
        if(_S35 < end_2)
        {
            _S36 = (e_8.y) > 0.82810002565383911f;
        }
        else
        {
            _S36 = false;
        }
        bool _S37;
        if(_S36)
        {
            _S37 = (e_8.x) == 0.0f;
        }
        else
        {
            _S37 = false;
        }
        if(_S37)
        {
        }
        else
        {
            break;
        }
        float2 _S38 = ((edgesTex_texture_4).sample((edgesTex_sampler_4), (_S34), level((0.0f)))).xy;
        _S34 = fma(float2(2.0f, 0.0f), kernelContext_6->smaa_0->metrics_0.xy, _S34);
        e_8 = _S38;
    }
    return fma(- kernelContext_6->smaa_0->metrics_0.x, fma(-2.0078740119934082f, SMAASearchLength_0(searchTex_texture_2, searchTex_sampler_2, e_8, 0.5f), 3.25f), _S32);
}

float2 SMAAArea_0(texture2d<float, access::sample> areaTex_texture_2, sampler areaTex_sampler_2, float2 dist_1, float e1_0, float e2_0, float offset_3)
{
    float2 _S39 = float2(160.0f, 560.0f);
    float2 _S40 = float2(1.0f) ;
    float2 _S41 = fma(_S40 / _S39, fma(float2(16.0f, 16.0f), round(float2(4.0f)  * float2(e1_0, e2_0)), dist_1), float2(0.5f)  * (_S40 / _S39));
    thread float2 texcoord_7 = _S41;
    texcoord_7.y = fma(0.1428571492433548f, offset_3, _S41.y);
    return ((areaTex_texture_2).sample((areaTex_sampler_2), (texcoord_7), level((0.0f)))).xy;
}

void SMAADetectHorizontalCornerPattern_0(texture2d<float, access::sample> edgesTex_texture_5, sampler edgesTex_sampler_5, float2 thread* weights_2, float4 texcoord_8, float2 d_1)
{
    float2 leftRight_0 = step(d_1.xy, d_1.yx);
    float2 rounding_0 = float2(0.75f)  * leftRight_0 / float2((leftRight_0.x + leftRight_0.y)) ;
    thread float2 factor_0 = float2(1.0f, 1.0f);
    float _S42 = rounding_0.x;
    float2 _S43 = texcoord_8.xy;
    float _S44 = rounding_0.y;
    float2 _S45 = texcoord_8.zw;
    factor_0.x = factor_0.x - _S42 * ((edgesTex_texture_5).sample((edgesTex_sampler_5), (_S43), level((0.0f)), (int2(int(0), int(1))))).x - _S44 * ((edgesTex_texture_5).sample((edgesTex_sampler_5), (_S45), level((0.0f)), (int2(int(1), int(1))))).x;
    factor_0.y = factor_0.y - _S42 * ((edgesTex_texture_5).sample((edgesTex_sampler_5), (_S43), level((0.0f)), (int2(int(0), int(-2))))).x - _S44 * ((edgesTex_texture_5).sample((edgesTex_sampler_5), (_S45), level((0.0f)), (int2(int(1), int(-2))))).x;
    *weights_2 = *weights_2 * saturate(factor_0);
    return;
}

float SMAASearchYUp_0(texture2d<float, access::sample> edgesTex_texture_6, sampler edgesTex_sampler_6, texture2d<float, access::sample> searchTex_texture_3, sampler searchTex_sampler_3, float2 texcoord_9, float end_3, KernelContext_0 thread* kernelContext_7)
{
    float _S46;
    float2 _S47 = float2(1.0f, 0.0f);
    float2 _S48 = texcoord_9;
    float2 e_9 = _S47;
    for(;;)
    {
        float _S49 = _S48.y;
        _S46 = _S49;
        bool _S50;
        if(_S49 > end_3)
        {
            _S50 = (e_9.x) > 0.82810002565383911f;
        }
        else
        {
            _S50 = false;
        }
        bool _S51;
        if(_S50)
        {
            _S51 = (e_9.y) == 0.0f;
        }
        else
        {
            _S51 = false;
        }
        if(_S51)
        {
        }
        else
        {
            break;
        }
        float2 _S52 = ((edgesTex_texture_6).sample((edgesTex_sampler_6), (_S48), level((0.0f)))).xy;
        _S48 = fma(- float2(0.0f, 2.0f), kernelContext_7->smaa_0->metrics_0.xy, _S48);
        e_9 = _S52;
    }
    return fma(kernelContext_7->smaa_0->metrics_0.y, fma(-2.0078740119934082f, SMAASearchLength_0(searchTex_texture_3, searchTex_sampler_3, e_9.yx, 0.0f), 3.25f), _S46);
}

float SMAASearchYDown_0(texture2d<float, access::sample> edgesTex_texture_7, sampler edgesTex_sampler_7, texture2d<float, access::sample> searchTex_texture_4, sampler searchTex_sampler_4, float2 texcoord_10, float end_4, KernelContext_0 thread* kernelContext_8)
{
    float _S53;
    float2 _S54 = float2(1.0f, 0.0f);
    float2 _S55 = texcoord_10;
    float2 e_10 = _S54;
    for(;;)
    {
        float _S56 = _S55.y;
        _S53 = _S56;
        bool _S57;
        if(_S56 < end_4)
        {
            _S57 = (e_10.x) > 0.82810002565383911f;
        }
        else
        {
            _S57 = false;
        }
        bool _S58;
        if(_S57)
        {
            _S58 = (e_10.y) == 0.0f;
        }
        else
        {
            _S58 = false;
        }
        if(_S58)
        {
        }
        else
        {
            break;
        }
        float2 _S59 = ((edgesTex_texture_7).sample((edgesTex_sampler_7), (_S55), level((0.0f)))).xy;
        _S55 = fma(float2(0.0f, 2.0f), kernelContext_8->smaa_0->metrics_0.xy, _S55);
        e_10 = _S59;
    }
    return fma(- kernelContext_8->smaa_0->metrics_0.y, fma(-2.0078740119934082f, SMAASearchLength_0(searchTex_texture_4, searchTex_sampler_4, e_10.yx, 0.5f), 3.25f), _S53);
}

void SMAADetectVerticalCornerPattern_0(texture2d<float, access::sample> edgesTex_texture_8, sampler edgesTex_sampler_8, float2 thread* weights_3, float4 texcoord_11, float2 d_2)
{
    float2 leftRight_1 = step(d_2.xy, d_2.yx);
    float2 rounding_1 = float2(0.75f)  * leftRight_1 / float2((leftRight_1.x + leftRight_1.y)) ;
    thread float2 factor_1 = float2(1.0f, 1.0f);
    float _S60 = rounding_1.x;
    float2 _S61 = texcoord_11.xy;
    float _S62 = rounding_1.y;
    float2 _S63 = texcoord_11.zw;
    factor_1.x = factor_1.x - _S60 * ((edgesTex_texture_8).sample((edgesTex_sampler_8), (_S61), level((0.0f)), (int2(int(1), int(0))))).y - _S62 * ((edgesTex_texture_8).sample((edgesTex_sampler_8), (_S63), level((0.0f)), (int2(int(1), int(1))))).y;
    factor_1.y = factor_1.y - _S60 * ((edgesTex_texture_8).sample((edgesTex_sampler_8), (_S61), level((0.0f)), (int2(int(-2), int(0))))).y - _S62 * ((edgesTex_texture_8).sample((edgesTex_sampler_8), (_S63), level((0.0f)), (int2(int(-2), int(1))))).y;
    *weights_3 = *weights_3 * saturate(factor_1);
    return;
}

float4 SMAABlendingWeightCalculationPS_0(float2 texcoord_12, float2 pixcoord_1, const array<float4, int(3)> thread* offset_4, texture2d<float, access::sample> edgesTex_texture_9, sampler edgesTex_sampler_9, texture2d<float, access::sample> areaTex_texture_3, sampler areaTex_sampler_3, texture2d<float, access::sample> searchTex_texture_5, sampler searchTex_sampler_5, float4 subsampleIndices_1, KernelContext_0 thread* kernelContext_9)
{
    thread float4 weights_4 = float4(0.0f, 0.0f, 0.0f, 0.0f);
    float2 _S64 = ((edgesTex_texture_9).sample((edgesTex_sampler_9), (texcoord_12), level((0.0f)))).xy;
    thread float2 e_11 = _S64;
    if((_S64.y) > 0.0f)
    {
        float2 _S65 = SMAACalculateDiagWeights_0(edgesTex_texture_9, edgesTex_sampler_9, areaTex_texture_3, areaTex_sampler_3, texcoord_12, e_11, subsampleIndices_1, kernelContext_9);
        weights_4.xy = _S65;
        if((weights_4.x) == (- weights_4.y))
        {
            thread float3 coords_2;
            float4 _S66 = (*offset_4)[int(0)];
            float4 _S67 = (*offset_4)[int(2)];
            float _S68 = SMAASearchXLeft_0(edgesTex_texture_9, edgesTex_sampler_9, searchTex_texture_5, searchTex_sampler_5, (*offset_4)[int(0)].xy, (*offset_4)[int(2)].x, kernelContext_9);
            coords_2.x = _S68;
            coords_2.y = (*offset_4)[int(1)].y;
            thread float2 d_3;
            d_3.x = coords_2.x;
            float e1_1 = ((edgesTex_texture_9).sample((edgesTex_sampler_9), (coords_2.xy), level((0.0f)))).x;
            float _S69 = SMAASearchXRight_0(edgesTex_texture_9, edgesTex_sampler_9, searchTex_texture_5, searchTex_sampler_5, _S66.zw, _S67.y, kernelContext_9);
            coords_2.z = _S69;
            d_3.y = coords_2.z;
            float2 _S70 = abs(round(fma(kernelContext_9->smaa_0->metrics_0.zz, d_3, - pixcoord_1.xx)));
            d_3 = _S70;
            weights_4.xy = SMAAArea_0(areaTex_texture_3, areaTex_sampler_3, sqrt(_S70), e1_1, ((edgesTex_texture_9).sample((edgesTex_sampler_9), (coords_2.zy), level((0.0f)), (int2(int(1), int(0))))).x, subsampleIndices_1.y);
            coords_2.y = texcoord_12.y;
            thread float2 _S71 = weights_4.xy;
            SMAADetectHorizontalCornerPattern_0(edgesTex_texture_9, edgesTex_sampler_9, &_S71, coords_2.xyzy, _S70);
            weights_4.xy = _S71;
        }
        else
        {
            e_11.x = 0.0f;
        }
    }
    if((e_11.x) > 0.0f)
    {
        thread float3 coords_3;
        float4 _S72 = (*offset_4)[int(1)];
        float4 _S73 = (*offset_4)[int(2)];
        float _S74 = SMAASearchYUp_0(edgesTex_texture_9, edgesTex_sampler_9, searchTex_texture_5, searchTex_sampler_5, (*offset_4)[int(1)].xy, (*offset_4)[int(2)].z, kernelContext_9);
        coords_3.y = _S74;
        coords_3.x = (*offset_4)[int(0)].x;
        thread float2 d_4;
        d_4.x = coords_3.y;
        float e1_2 = ((edgesTex_texture_9).sample((edgesTex_sampler_9), (coords_3.xy), level((0.0f)))).y;
        float _S75 = SMAASearchYDown_0(edgesTex_texture_9, edgesTex_sampler_9, searchTex_texture_5, searchTex_sampler_5, _S72.zw, _S73.w, kernelContext_9);
        coords_3.z = _S75;
        d_4.y = coords_3.z;
        float2 _S76 = abs(round(fma(kernelContext_9->smaa_0->metrics_0.ww, d_4, - pixcoord_1.yy)));
        d_4 = _S76;
        weights_4.zw = SMAAArea_0(areaTex_texture_3, areaTex_sampler_3, sqrt(_S76), e1_2, ((edgesTex_texture_9).sample((edgesTex_sampler_9), (coords_3.xz), level((0.0f)), (int2(int(0), int(1))))).y, subsampleIndices_1.x);
        coords_3.x = texcoord_12.x;
        thread float2 _S77 = weights_4.zw;
        SMAADetectVerticalCornerPattern_0(edgesTex_texture_9, edgesTex_sampler_9, &_S77, coords_3.xyxz, _S76);
        weights_4.zw = _S77;
    }
    return weights_4;
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_1 [[position]], SmaaUniforms_0 constant* smaa_1 [[buffer(0)]], texture2d<float, access::sample> edges_texture_1 [[texture(0)]], sampler edges_sampler_1 [[sampler(0)]], texture2d<float, access::sample> area_texture_1 [[texture(1)]], sampler area_sampler_1 [[sampler(1)]], texture2d<float, access::sample> search_texture_1 [[texture(2)]], sampler search_sampler_1 [[sampler(2)]])
{
    thread KernelContext_0 kernelContext_10;
    (&kernelContext_10)->smaa_0 = smaa_1;
    (&kernelContext_10)->edges_texture_0 = edges_texture_1;
    (&kernelContext_10)->edges_sampler_0 = edges_sampler_1;
    (&kernelContext_10)->area_texture_0 = area_texture_1;
    (&kernelContext_10)->area_sampler_0 = area_sampler_1;
    (&kernelContext_10)->search_texture_0 = search_texture_1;
    (&kernelContext_10)->search_sampler_0 = search_sampler_1;
    float2 _S78 = texcoordOf_0(pos_1, &kernelContext_10);
    thread float2 pixcoord_2;
    thread array<float4, int(3)> offset_5;
    SMAABlendingWeightCalculationVS_0(_S78, &pixcoord_2, &offset_5, &kernelContext_10);
    float4 _S79 = float4(0.0f, 0.0f, 0.0f, 0.0f);
    thread array<float4, int(3)> _S80 = offset_5;
    float4 _S81 = SMAABlendingWeightCalculationPS_0(_S78, pixcoord_2, &_S80, (&kernelContext_10)->edges_texture_0, (&kernelContext_10)->edges_sampler_0, (&kernelContext_10)->area_texture_0, (&kernelContext_10)->area_sampler_0, (&kernelContext_10)->search_texture_0, (&kernelContext_10)->search_sampler_0, _S79, &kernelContext_10);
    pixelOutput_0 _S82 = { _S81 };
    return _S82;
}

