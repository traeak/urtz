// Ambient occlusion: blurred in one direction, but not over an edge.  The
// weights are such that four pixels in a row count the same.
#include "occlusion.slang"
// (depths is the light and the depth in one, here)

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * u.texel;
    float2 step = u.along * u.texel;
    float4 here = depths.SampleLevel(uv, 0);
    float z = depthIn(here);
    if (!counts(z)) return here;
    float dist = distanceOf(z);
    // the surface's slope, as in slope(), but only the way it is blurred
    float4 before = depths.SampleLevel(uv - step, 0), after = depths.SampleLevel(uv + step, 0);
    float l = z - depthIn(before), r = depthIn(after) - z;
    float change = abs(l) < abs(r) ? l : r;

    float sum = 4 * here.a, all = 4;
    for (int i = -3; i <= 3; i++) {
        if (i == 0) continue;
        float4 it = i == -1 ? before : i == 1 ? after : depths.SampleLevel(uv + i * step, 0);
        float there = depthIn(it);
        float w = (4 - abs(i)) * (counts(there) ? same(there - z - i * change, dist) : 0);
        sum += w * it.a;
        all += w;
    }
    return float4(here.rgb, sum / all);
}
