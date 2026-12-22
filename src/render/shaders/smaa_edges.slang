// SMAA, first pass: which pixels differ from the one to the left (red) and the
// one above (green).
#include "smaa/smaa.slang"

[[vk::binding(0, 2)]] Sampler2D scene : register(t0, space2) : register(s0, space2); // point

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 texcoord = texcoordOf(pos);
    float4 offset[3];
    SMAAEdgeDetectionVS(texcoord, offset);
    return float4(SMAAColorEdgeDetectionPS(texcoord, offset, scene), 0.0, 0.0);
}
