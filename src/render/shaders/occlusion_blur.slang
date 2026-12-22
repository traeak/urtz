// Ambient occlusion: blurred in one direction, but not over an edge.  The
// weights are such that four pixels in a row count the same.
#include "occlusion.slang"
[[vk::binding(1, 2)]] Sampler2D occlusion : register(t1, space2) : register(s1, space2); // nearest, clamped

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * u.texel;
    float z = depthAt(uv);
    if (!counts(z)) return 1;
    float dist = distanceOf(z);
    float change = dot(slope(uv, z), u.along);
    float sum = 0, all = 0;
    for (int i = -3; i <= 3; i++) {
        float2 at = uv + i * u.along * u.texel;
        float there = depthAt(at);
        float w = (4 - abs(i)) * (counts(there) ? same(there - z - i * change, dist) : 0);
        sum += w * occlusion.SampleLevel(at, 0).r;
        all += w;
    }
    return sum / max(all, 0.0001); // (the middle one always counts)
}
