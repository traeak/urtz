#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct vsMain_Result_0
{
    float4 pos_0 [[position]];
    float4 color_0 [[user(TEXCOORD)]];
    float2 st0_0 [[user(TEXCOORD_1)]];
    float2 st1_0 [[user(TEXCOORD_2)]];
    float clip_0 [[user(TEXCOORD_3)]];
    float3 local_0 [[user(TEXCOORD_4)]];
};

struct vertexInput_0
{
    float3 pos_1 [[attribute(0)]];
    float4 color_1 [[attribute(1)]];
    float2 st0_1 [[attribute(2)]];
    float2 st1_1 [[attribute(3)]];
};

struct _MatrixStorage_float4x4_ColMajornatural_0
{
    array<float4, int(4)> data_0;
};

struct VSUniforms_natural_0
{
    _MatrixStorage_float4x4_ColMajornatural_0 proj_0;
    _MatrixStorage_float4x4_ColMajornatural_0 modelview_0;
    float4 clipPlane_0;
    float4 flags_0;
};

struct KernelContext_0
{
    VSUniforms_natural_0 constant* vs_0;
};

struct VSOut_0
{
    float4 pos_2;
    float4 color_2;
    float2 st0_2;
    float2 st1_2;
    float clip_1;
    float3 local_1;
};

[[vertex]] vsMain_Result_0 vsMain(vertexInput_0 _S1 [[stage_in]], VSUniforms_natural_0 constant* vs_1 [[buffer(0)]])
{
    thread KernelContext_0 kernelContext_0;
    (&kernelContext_0)->vs_0 = vs_1;
    float4 eye_0 = (((float4(_S1.pos_1, 1.0f)) * (matrix<float,int(4),int(4)> (vs_1->modelview_0.data_0[int(0)][int(0)], vs_1->modelview_0.data_0[int(1)][int(0)], vs_1->modelview_0.data_0[int(2)][int(0)], vs_1->modelview_0.data_0[int(3)][int(0)], vs_1->modelview_0.data_0[int(0)][int(1)], vs_1->modelview_0.data_0[int(1)][int(1)], vs_1->modelview_0.data_0[int(2)][int(1)], vs_1->modelview_0.data_0[int(3)][int(1)], vs_1->modelview_0.data_0[int(0)][int(2)], vs_1->modelview_0.data_0[int(1)][int(2)], vs_1->modelview_0.data_0[int(2)][int(2)], vs_1->modelview_0.data_0[int(3)][int(2)], vs_1->modelview_0.data_0[int(0)][int(3)], vs_1->modelview_0.data_0[int(1)][int(3)], vs_1->modelview_0.data_0[int(2)][int(3)], vs_1->modelview_0.data_0[int(3)][int(3)]))));
    float4 _S2 = (((eye_0) * (matrix<float,int(4),int(4)> (vs_1->proj_0.data_0[int(0)][int(0)], vs_1->proj_0.data_0[int(1)][int(0)], vs_1->proj_0.data_0[int(2)][int(0)], vs_1->proj_0.data_0[int(3)][int(0)], vs_1->proj_0.data_0[int(0)][int(1)], vs_1->proj_0.data_0[int(1)][int(1)], vs_1->proj_0.data_0[int(2)][int(1)], vs_1->proj_0.data_0[int(3)][int(1)], vs_1->proj_0.data_0[int(0)][int(2)], vs_1->proj_0.data_0[int(1)][int(2)], vs_1->proj_0.data_0[int(2)][int(2)], vs_1->proj_0.data_0[int(3)][int(2)], vs_1->proj_0.data_0[int(0)][int(3)], vs_1->proj_0.data_0[int(1)][int(3)], vs_1->proj_0.data_0[int(2)][int(3)], vs_1->proj_0.data_0[int(3)][int(3)]))));
    thread float4 p_0 = _S2;
    p_0.z = (_S2.z + _S2.w) * 0.5f;
    thread VSOut_0 o_0;
    (&o_0)->pos_2 = p_0;
    (&o_0)->color_2 = _S1.color_1;
    (&o_0)->st0_2 = _S1.st0_1;
    (&o_0)->st1_2 = _S1.st1_1;
    (&o_0)->local_1 = _S1.pos_1;
    float _S3;
    if((vs_1->flags_0.x) > 0.5f)
    {
        _S3 = dot((&kernelContext_0)->vs_0->clipPlane_0, eye_0);
    }
    else
    {
        _S3 = 1.0f;
    }
    (&o_0)->clip_1 = _S3;
    VSOut_0 _S4 = o_0;
    thread vsMain_Result_0 _S5;
    (&_S5)->pos_0 = _S4.pos_2;
    (&_S5)->color_0 = _S4.color_2;
    (&_S5)->st0_0 = _S4.st0_2;
    (&_S5)->st1_0 = _S4.st1_2;
    (&_S5)->clip_0 = _S4.clip_1;
    (&_S5)->local_0 = _S4.local_1;
    return _S5;
}

