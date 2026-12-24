// Sun shafts: the light as it is shown, which comes and goes over some frames
// (src/render/shaft_ease.zig).  Never more than MOST: who stands in it must
// still be seen.
#include "shafts.slang"
[[vk::binding(1, 2)]] Sampler2D shown : register(t1, space2) : register(s1, space2); // the last frame's

static const float MOST = 0.35;
static const float GAIN = 2; // so that r_sunShafts 1 is enough

float most(float3 c) {
    return max(c.r, max(c.g, c.b));
}

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * shafts.texel;
    float3 now = 0;
    if (0 < shafts.strength) {
        now = source.SampleLevel(uv, 0).rgb * (GAIN * shafts.strength);
        now /= 1 + most(now) / MOST;
    }
    float3 old = 0;
    if (0 < shafts.old) {
        // where in the last view this was
        float2 p = 2 * (uv - shafts.view.xy) / (shafts.view.zw - shafts.view.xy) - 1;
        float3 way = float3(p.x * shafts.slope.x, -p.y * shafts.slope.y, 1);
        float3 to = float3(dot(shafts.turn[0].xyz, way), dot(shafts.turn[1].xyz, way), dot(shafts.turn[2].xyz, way));
        if (0.05 < to.z) {
            float2 at = to.xy / to.z / shafts.old_slope;
            // outside of it, as at its edge, but less and less
            float2 beyond = max(abs(at) - 1, 0);
            float2 edge = 0.5 * shafts.texel;
            float2 there = lerp(shafts.view.xy, shafts.view.zw, 0.5 + 0.5 * at * float2(1, -1));
            old = shown.SampleLevel(clamp(there, shafts.view.xy + edge, shafts.view.zw - edge), 0).rgb * saturate(1 - 2 * max(beyond.x, beyond.y));
        }
    }
    return float4(lerp(old, now, most(old) < most(now) ? shafts.up : shafts.down), 0);
}
