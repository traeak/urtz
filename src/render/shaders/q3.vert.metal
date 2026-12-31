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

float3 normalOf_0(const VSIn_0 thread* i_0)
{
    float2 bytes_0 = round(i_0->color_0.xy * float2(255.0f) );
    return float3(i_0->st1_0, (bytes_0.x + bytes_0.y * 256.0f - 32768.0f) / 16383.0f);
}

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
    float4 eye_0;
    float4 moved_0;
};

struct KernelContext_0
{
    VSUniforms_natural_0 constant* vs_0;
};

float3 modelLight_0(float3 normal_0, KernelContext_0 thread* kernelContext_0)
{
    float incoming_0 = dot(normal_0, kernelContext_0->vs_0->lightDir_0.xyz);
    if(incoming_0 <= 0.0f)
    {
        return kernelContext_0->vs_0->dark_0.xyz / float3(255.0f) ;
    }
    return floor(clamp(kernelContext_0->vs_0->ambient_0.xyz + float3(incoming_0)  * kernelContext_0->vs_0->directed_0.xyz, float3(0.0f) , float3(255.0f) )) / float3(255.0f) ;
}

float2 reflection_0(float3 pos_1, float3 normal_1, KernelContext_0 thread* kernelContext_1)
{
    float3 to_0 = normalize(kernelContext_1->vs_0->eye_0.xyz - pos_1);
    return float2(0.5f)  + float2(0.5f, -0.5f) * (normal_1.yz * float2((2.0f * dot(normal_1, to_0)))  - to_0.yz) + kernelContext_1->vs_0->moved_0.xy;
}

struct vsMain_Result_0
{
    float4 pos_2 [[position]];
    float4 color_1 [[user(TEXCOORD)]];
    float2 st0_1 [[user(TEXCOORD_1)]];
    float2 st1_1 [[user(TEXCOORD_2)]];
    float clip_0 [[user(TEXCOORD_3)]];
    float3 local_0 [[user(TEXCOORD_4)]];
};

struct vertexInput_0
{
    float3 pos_3 [[attribute(0)]];
    float4 color_2 [[attribute(1)]];
    float2 st0_2 [[attribute(2)]];
    float2 st1_2 [[attribute(3)]];
};

struct VSOut_0
{
    float4 pos_4;
    float4 color_3;
    float2 st0_3;
    float2 st1_3;
    float clip_1;
    float3 local_1;
};

[[vertex]] vsMain_Result_0 vsMain(vertexInput_0 _S1 [[stage_in]], VSUniforms_natural_0 constant* vs_1 [[buffer(0)]])
{
    thread KernelContext_0 kernelContext_2;
    (&kernelContext_2)->vs_0 = vs_1;
    float4 eye_1 = (((float4(_S1.pos_3, 1.0f)) * (matrix<float,int(4),int(4)> (vs_1->modelview_0.data_0[int(0)][int(0)], vs_1->modelview_0.data_0[int(1)][int(0)], vs_1->modelview_0.data_0[int(2)][int(0)], vs_1->modelview_0.data_0[int(3)][int(0)], vs_1->modelview_0.data_0[int(0)][int(1)], vs_1->modelview_0.data_0[int(1)][int(1)], vs_1->modelview_0.data_0[int(2)][int(1)], vs_1->modelview_0.data_0[int(3)][int(1)], vs_1->modelview_0.data_0[int(0)][int(2)], vs_1->modelview_0.data_0[int(1)][int(2)], vs_1->modelview_0.data_0[int(2)][int(2)], vs_1->modelview_0.data_0[int(3)][int(2)], vs_1->modelview_0.data_0[int(0)][int(3)], vs_1->modelview_0.data_0[int(1)][int(3)], vs_1->modelview_0.data_0[int(2)][int(3)], vs_1->modelview_0.data_0[int(3)][int(3)]))));
    float4 _S2 = (((eye_1) * (matrix<float,int(4),int(4)> (vs_1->proj_0.data_0[int(0)][int(0)], vs_1->proj_0.data_0[int(1)][int(0)], vs_1->proj_0.data_0[int(2)][int(0)], vs_1->proj_0.data_0[int(3)][int(0)], vs_1->proj_0.data_0[int(0)][int(1)], vs_1->proj_0.data_0[int(1)][int(1)], vs_1->proj_0.data_0[int(2)][int(1)], vs_1->proj_0.data_0[int(3)][int(1)], vs_1->proj_0.data_0[int(0)][int(2)], vs_1->proj_0.data_0[int(1)][int(2)], vs_1->proj_0.data_0[int(2)][int(2)], vs_1->proj_0.data_0[int(3)][int(2)], vs_1->proj_0.data_0[int(0)][int(3)], vs_1->proj_0.data_0[int(1)][int(3)], vs_1->proj_0.data_0[int(2)][int(3)], vs_1->proj_0.data_0[int(3)][int(3)]))));
    thread float4 p_0 = _S2;
    p_0.z = (_S2.z + _S2.w) * 0.5f;
    thread VSOut_0 o_0;
    (&o_0)->pos_4 = p_0;
    bool lit_0 = (vs_1->flags_0.y) > 0.5f;
    thread VSIn_0 _S3;
    (&_S3)->pos_0 = _S1.pos_3;
    (&_S3)->color_0 = _S1.color_2;
    (&_S3)->st0_0 = _S1.st0_2;
    (&_S3)->st1_0 = _S1.st1_2;
    float3 _S4 = normalOf_0(&_S3);
    float4 _S5;
    if(lit_0)
    {
        float3 _S6 = modelLight_0(_S4, &kernelContext_2);
        _S5 = float4(_S6, _S1.color_2.w);
    }
    else
    {
        _S5 = _S1.color_2;
    }
    (&o_0)->color_3 = _S5;
    (&o_0)->st0_3 = _S1.st0_2;
    float2 _S7;
    if(!lit_0)
    {
        _S7 = _S1.st1_2;
    }
    else
    {
        if(((&kernelContext_2)->vs_0->eye_0.w) > 0.5f)
        {
            float2 _S8 = reflection_0(_S1.pos_3, _S4, &kernelContext_2);
            _S7 = _S8;
        }
        else
        {
            _S7 = float2(0.0f) ;
        }
    }
    (&o_0)->st1_3 = _S7;
    (&o_0)->local_1 = _S1.pos_3;
    float _S9;
    if((vs_1->flags_0.x) > 0.5f)
    {
        _S9 = dot((&kernelContext_2)->vs_0->clipPlane_0, eye_1);
    }
    else
    {
        _S9 = 1.0f;
    }
    (&o_0)->clip_1 = _S9;
    VSOut_0 _S10 = o_0;
    thread vsMain_Result_0 _S11;
    (&_S11)->pos_2 = _S10.pos_4;
    (&_S11)->color_1 = _S10.color_3;
    (&_S11)->st0_1 = _S10.st0_3;
    (&_S11)->st1_1 = _S10.st1_3;
    (&_S11)->clip_0 = _S10.clip_1;
    (&_S11)->local_0 = _S10.local_1;
    return _S11;
}

