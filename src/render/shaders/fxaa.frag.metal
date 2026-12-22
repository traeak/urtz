#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
constant array<float, int(12)> STEP_0 = { { 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.5f, 2.0f, 2.0f, 2.0f, 2.0f, 4.0f, 8.0f } };
float luma_0(float3 c_0)
{
    return dot(c_0, float3(0.29899999499320984f, 0.58700001239776611f, 0.11400000005960464f));
}

struct FxaaUniforms_0
{
    float4 metrics_0;
    float4 view_0;
};

struct KernelContext_0
{
    FxaaUniforms_0 constant* fxaa_0;
    texture2d<float, access::sample> scene_texture_0;
    sampler scene_sampler_0;
};

float lumaAt_0(float2 uv_0, KernelContext_0 thread* kernelContext_0)
{
    return luma_0(((kernelContext_0->scene_texture_0).sample((kernelContext_0->scene_sampler_0), (uv_0), level((0.0f)))).xyz);
}

struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain(float4 pos_0 [[position]], FxaaUniforms_0 constant* fxaa_1 [[buffer(0)]], texture2d<float, access::sample> scene_texture_1 [[texture(0)]], sampler scene_sampler_1 [[sampler(0)]])
{
    thread KernelContext_0 kernelContext_1;
    (&kernelContext_1)->fxaa_0 = fxaa_1;
    (&kernelContext_1)->scene_texture_0 = scene_texture_1;
    (&kernelContext_1)->scene_sampler_0 = scene_sampler_1;
    float2 px_0 = fxaa_1->metrics_0.xy;
    float2 _S1 = pos_0.xy;
    float2 uv_1 = _S1 * px_0;
    float4 _S2 = ((scene_texture_1).sample((scene_sampler_1), (uv_1), level((0.0f))));
    bool end_back_0;
    if(any(_S1 < (fxaa_1->view_0.xy)))
    {
        end_back_0 = true;
    }
    else
    {
        end_back_0 = any((fxaa_1->view_0.zw) < _S1);
    }
    if(end_back_0)
    {
        pixelOutput_0 _S3 = { _S2 };
        return _S3;
    }
    float m_0 = luma_0(_S2.xyz);
    float _S4 = px_0.y;
    float _S5 = - _S4;
    float _S6 = lumaAt_0(uv_1 + float2(0.0f, _S5), &kernelContext_1);
    float2 _S7 = float2(0.0f, _S4);
    float _S8 = lumaAt_0(uv_1 + _S7, &kernelContext_1);
    float _S9 = px_0.x;
    float _S10 = - _S9;
    float _S11 = lumaAt_0(uv_1 + float2(_S10, 0.0f), &kernelContext_1);
    float2 _S12 = float2(_S9, 0.0f);
    float _S13 = lumaAt_0(uv_1 + _S12, &kernelContext_1);
    float _S14 = max(m_0, max(max(_S6, _S8), max(_S11, _S13)));
    float range_0 = _S14 - min(m_0, min(min(_S6, _S8), min(_S11, _S13)));
    if(range_0 < (max(0.031199999153614044f, _S14 * 0.125f)))
    {
        pixelOutput_0 _S15 = { _S2 };
        return _S15;
    }
    float _S16 = lumaAt_0(uv_1 + float2(_S10, _S5), &kernelContext_1);
    float _S17 = lumaAt_0(uv_1 + float2(_S9, _S5), &kernelContext_1);
    float _S18 = lumaAt_0(uv_1 + float2(_S10, _S4), &kernelContext_1);
    float _S19 = lumaAt_0(uv_1 + float2(_S9, _S4), &kernelContext_1);
    float _S20 = _S6 + _S8;
    float _S21 = 2.0f * m_0;
    bool level_0 = (abs(_S16 + _S17 - 2.0f * _S6) + 2.0f * abs(_S11 + _S13 - _S21) + abs(_S18 + _S19 - 2.0f * _S8)) <= (abs(_S16 + _S18 - 2.0f * _S11) + 2.0f * abs(_S20 - _S21) + abs(_S17 + _S19 - 2.0f * _S13));
    float before_0;
    if(level_0)
    {
        before_0 = _S6;
    }
    else
    {
        before_0 = _S11;
    }
    float after_0;
    if(level_0)
    {
        after_0 = _S8;
    }
    else
    {
        after_0 = _S13;
    }
    float _S22 = abs(after_0 - m_0);
    float _S23 = abs(before_0 - m_0);
    bool first_0 = _S22 <= _S23;
    float2 side_0;
    if(level_0)
    {
        side_0 = _S7;
    }
    else
    {
        side_0 = _S12;
    }
    if(first_0)
    {
        side_0 = - side_0;
    }
    if(first_0)
    {
    }
    else
    {
        before_0 = after_0;
    }
    float edge_0 = 0.5f * (m_0 + before_0);
    float _S24 = 0.25f * max(_S23, _S22);
    float2 _S25;
    if(level_0)
    {
        _S25 = _S12;
    }
    else
    {
        _S25 = _S7;
    }
    float2 _S26 = uv_1 + float2(0.5f)  * side_0;
    end_back_0 = false;
    bool end_forth_0 = false;
    float at_back_0 = 0.0f;
    float at_forth_0 = 0.0f;
    int i_0 = int(0);
    float back_0 = 0.0f;
    float forth_0 = 0.0f;
    for(;;)
    {
        bool _S27;
        if(i_0 < int(12))
        {
            if(end_back_0)
            {
                _S27 = end_forth_0;
            }
            else
            {
                _S27 = false;
            }
            _S27 = !_S27;
        }
        else
        {
            _S27 = false;
        }
        if(_S27)
        {
        }
        else
        {
            break;
        }
        if(!end_back_0)
        {
            float back_1 = back_0 + STEP_0[i_0];
            float _S28 = lumaAt_0(_S26 - _S25 * float2(back_1) , &kernelContext_1);
            float at_back_1 = _S28 - edge_0;
            end_back_0 = _S24 <= (abs(at_back_1));
            at_back_0 = at_back_1;
            back_0 = back_1;
        }
        if(!end_forth_0)
        {
            float forth_1 = forth_0 + STEP_0[i_0];
            float _S29 = lumaAt_0(_S26 + _S25 * float2(forth_1) , &kernelContext_1);
            float at_forth_1 = _S29 - edge_0;
            end_forth_0 = _S24 <= (abs(at_forth_1));
            at_forth_0 = at_forth_1;
            forth_0 = forth_1;
        }
        i_0 = i_0 + int(1);
    }
    float nearer_0;
    if(back_0 < forth_0)
    {
        nearer_0 = at_back_0;
    }
    else
    {
        nearer_0 = at_forth_0;
    }
    float move_0;
    if((m_0 < edge_0) != (nearer_0 < 0.0f))
    {
        move_0 = 0.5f - min(back_0, forth_0) / (back_0 + forth_0);
    }
    else
    {
        move_0 = 0.0f;
    }
    float lone_0 = smoothstep(0.0f, 1.0f, saturate(abs((2.0f * (_S20 + _S11 + _S13) + _S16 + _S17 + _S18 + _S19) / 12.0f - m_0) / range_0));
    pixelOutput_0 _S30 = { float4((((&kernelContext_1)->scene_texture_0).sample(((&kernelContext_1)->scene_sampler_0), (uv_1 + side_0 * float2(max(move_0, lone_0 * lone_0 * 0.75f)) ), level((0.0f)))).xyz, _S2.w) };
    return _S30;
}

