// Ambient occlusion: blurred in one direction, but not over an edge.  The
// weights are such that four pixels in a row count the same.
#include "occlusion.slang"
[[vk::binding(1, 2)]] Sampler2D occlusion : register(t1, space2) : register(s1, space2); // nearest, clamped

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * u.texel;
    float2 step = u.along * u.texel;
    float z = depthAt(uv);
    if (!counts(z)) return 1;
    float dist = distanceOf(z);
    // the surface's slope, as in slope(), but only the way it is blurred
    float before = depthAt(uv - step), after = depthAt(uv + step);
    float l = z - before, r = after - z;
    float change = abs(l) < abs(r) ? l : r;

    float sum = 4 * occlusion.SampleLevel(uv, 0).r, all = 4;
    for (int i = -3; i <= 3; i++) {
        if (i == 0) continue;
        float2 at = uv + i * step;
        float there = i == -1 ? before : i == 1 ? after : depthAt(at);
        float w = (4 - abs(i)) * (counts(there) ? same(there - z - i * change, dist) : 0);
        sum += w * occlusion.SampleLevel(at, 0).r;
        all += w;
    }
    return sum / all;
}
