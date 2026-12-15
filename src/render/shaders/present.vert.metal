#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct vsMain_Result_0
{
    float4 pos_0 [[position]];
    float2 uv_0 [[user(TEXCOORD)]];
};

struct VSOut_0
{
    float4 pos_1;
    float2 uv_1;
};

[[vertex]] vsMain_Result_0 vsMain(uint id_0 [[vertex_id]])
{
    float _S1 = float((id_0 << 1U) & 2U);
    float _S2 = float(id_0 & 2U);
    float2 p_0 = float2(_S1, _S2);
    thread VSOut_0 o_0;
    (&o_0)->uv_1 = float2(_S1, 1.0f - _S2);
    (&o_0)->pos_1 = float4(p_0 * float2(2.0f)  - float2(1.0f) , 0.0f, 1.0f);
    thread vsMain_Result_0 _S3;
    (&_S3)->pos_0 = o_0.pos_1;
    (&_S3)->uv_0 = o_0.uv_1;
    return _S3;
}

