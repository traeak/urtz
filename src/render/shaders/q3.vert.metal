#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct VSIn_0
{
    float3 pos_0;
    float4 color_0;
    float2 st0_0;
    float2 st1_0;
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
    float4 ambient_0;
    float4 directed_0;
    float4 lightDir_0;
    float4 dark_0;
};

struct KernelContext_0
{
    VSUniforms_natural_0 constant* vs_0;
};

float3 modelLight_0(const VSIn_0 thread* i_0, KernelContext_0 thread* kernelContext_0)
{
    float2 bytes_0 = round(i_0->color_0.xy * float2(255.0f) );
    float incoming_0 = dot(float3(i_0->st1_0, (bytes_0.x + bytes_0.y * 256.0f - 32768.0f) / 16383.0f), kernelContext_0->vs_0->lightDir_0.xyz);
    if(incoming_0 <= 0.0f)
    {
        return kernelContext_0->vs_0->dark_0.xyz / float3(255.0f) ;
    }
    return floor(clamp(kernelContext_0->vs_0->ambient_0.xyz + float3(incoming_0)  * kernelContext_0->vs_0->directed_0.xyz, float3(0.0f) , float3(255.0f) )) / float3(255.0f) ;
}

struct vsMain_Result_0
{
    float4 pos_1 [[position]];
    float4 color_1 [[user(TEXCOORD)]];
    float2 st0_1 [[user(TEXCOORD_1)]];
    float2 st1_1 [[user(TEXCOORD_2)]];
    float clip_0 [[user(TEXCOORD_3)]];
    float3 local_0 [[user(TEXCOORD_4)]];
};

struct vertexInput_0
{
    float3 pos_2 [[attribute(0)]];
    float4 color_2 [[attribute(1)]];
    float2 st0_2 [[attribute(2)]];
    float2 st1_2 [[attribute(3)]];
};

struct VSOut_0
{
    float4 pos_3;
    float4 color_3;
    float2 st0_3;
    float2 st1_3;
    float clip_1;
    float3 local_1;
};

[[vertex]] vsMain_Result_0 vsMain(vertexInput_0 _S1 [[stage_in]], VSUniforms_natural_0 constant* vs_1 [[buffer(0)]])
{
    thread KernelContext_0 kernelContext_1;
    (&kernelContext_1)->vs_0 = vs_1;
    float4 eye_0 = (((float4(_S1.pos_2, 1.0f)) * (matrix<float,int(4),int(4)> (vs_1->modelview_0.data_0[int(0)][int(0)], vs_1->modelview_0.data_0[int(1)][int(0)], vs_1->modelview_0.data_0[int(2)][int(0)], vs_1->modelview_0.data_0[int(3)][int(0)], vs_1->modelview_0.data_0[int(0)][int(1)], vs_1->modelview_0.data_0[int(1)][int(1)], vs_1->modelview_0.data_0[int(2)][int(1)], vs_1->modelview_0.data_0[int(3)][int(1)], vs_1->modelview_0.data_0[int(0)][int(2)], vs_1->modelview_0.data_0[int(1)][int(2)], vs_1->modelview_0.data_0[int(2)][int(2)], vs_1->modelview_0.data_0[int(3)][int(2)], vs_1->modelview_0.data_0[int(0)][int(3)], vs_1->modelview_0.data_0[int(1)][int(3)], vs_1->modelview_0.data_0[int(2)][int(3)], vs_1->modelview_0.data_0[int(3)][int(3)]))));
    float4 _S2 = (((eye_0) * (matrix<float,int(4),int(4)> (vs_1->proj_0.data_0[int(0)][int(0)], vs_1->proj_0.data_0[int(1)][int(0)], vs_1->proj_0.data_0[int(2)][int(0)], vs_1->proj_0.data_0[int(3)][int(0)], vs_1->proj_0.data_0[int(0)][int(1)], vs_1->proj_0.data_0[int(1)][int(1)], vs_1->proj_0.data_0[int(2)][int(1)], vs_1->proj_0.data_0[int(3)][int(1)], vs_1->proj_0.data_0[int(0)][int(2)], vs_1->proj_0.data_0[int(1)][int(2)], vs_1->proj_0.data_0[int(2)][int(2)], vs_1->proj_0.data_0[int(3)][int(2)], vs_1->proj_0.data_0[int(0)][int(3)], vs_1->proj_0.data_0[int(1)][int(3)], vs_1->proj_0.data_0[int(2)][int(3)], vs_1->proj_0.data_0[int(3)][int(3)]))));
    thread float4 p_0 = _S2;
    p_0.z = (_S2.z + _S2.w) * 0.5f;
    thread VSOut_0 o_0;
    (&o_0)->pos_3 = p_0;
    bool lit_0 = (vs_1->flags_0.y) > 0.5f;
    float4 _S3;
    if(lit_0)
    {
        thread VSIn_0 _S4;
        (&_S4)->pos_0 = _S1.pos_2;
        (&_S4)->color_0 = _S1.color_2;
        (&_S4)->st0_0 = _S1.st0_2;
        (&_S4)->st1_0 = _S1.st1_2;
        float3 _S5 = modelLight_0(&_S4, &kernelContext_1);
        _S3 = float4(_S5, _S1.color_2.w);
    }
    else
    {
        _S3 = _S1.color_2;
    }
    (&o_0)->color_3 = _S3;
    (&o_0)->st0_3 = _S1.st0_2;
    float2 _S6;
    if(lit_0)
    {
        _S6 = float2(0.0f) ;
    }
    else
    {
        _S6 = _S1.st1_2;
    }
    (&o_0)->st1_3 = _S6;
    (&o_0)->local_1 = _S1.pos_2;
    float _S7;
    if((vs_1->flags_0.x) > 0.5f)
    {
        _S7 = dot((&kernelContext_1)->vs_0->clipPlane_0, eye_0);
    }
    else
    {
        _S7 = 1.0f;
    }
    (&o_0)->clip_1 = _S7;
    VSOut_0 _S8 = o_0;
    thread vsMain_Result_0 _S9;
    (&_S9)->pos_1 = _S8.pos_3;
    (&_S9)->color_1 = _S8.color_3;
    (&_S9)->st0_1 = _S8.st0_3;
    (&_S9)->st1_1 = _S8.st1_3;
    (&_S9)->clip_0 = _S8.clip_1;
    (&_S9)->local_0 = _S8.local_1;
    return _S9;
}

