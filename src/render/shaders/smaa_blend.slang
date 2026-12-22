// SMAA, last pass: the scene, with that much of the pixels beside.
#include "smaa/smaa.slang"

// both linear
[[vk::binding(0, 2)]] Sampler2D scene : register(t0, space2) : register(s0, space2);
[[vk::binding(1, 2)]] Sampler2D weights : register(t1, space2) : register(s1, space2);

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 texcoord = texcoordOf(pos);
    float4 offset;
    SMAANeighborhoodBlendingVS(texcoord, offset);
    return SMAANeighborhoodBlendingPS(texcoord, offset, scene, weights);
}
