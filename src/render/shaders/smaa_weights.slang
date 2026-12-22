// SMAA, second pass: from the shape of the edges through a pixel, how much of
// the ones beside it belongs into it.
#include "smaa/smaa.slang"

// all linear
[[vk::binding(0, 2)]] Sampler2D edges : register(t0, space2) : register(s0, space2);
[[vk::binding(1, 2)]] Sampler2D area : register(t1, space2) : register(s1, space2);
[[vk::binding(2, 2)]] Sampler2D search : register(t2, space2) : register(s2, space2);

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 texcoord = texcoordOf(pos);
    float2 pixcoord;
    float4 offset[3];
    SMAABlendingWeightCalculationVS(texcoord, pixcoord, offset);
    return SMAABlendingWeightCalculationPS(texcoord, pixcoord, offset, edges, area, search, float4(0.0, 0.0, 0.0, 0.0));
}
