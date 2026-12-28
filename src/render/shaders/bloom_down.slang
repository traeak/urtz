// Bloom, on the way down: what is read, at half the size.  The first time it is
// the scene, of which only what is bright, and in the view, counts.  For
// reflections (threshold -2) the average of four pixels will do.
#include "bloom.slang"

float3 at(float2 uv) {
    float3 c = source.SampleLevel(uv, 0).rgb;
    if (bloom.threshold < 0) return c;
    if (any(uv < bloom.view.xy) || any(bloom.view.zw < uv)) return 0;
    // from nothing at the threshold to all of it at full brightness
    float most = max(c.r, max(c.g, c.b));
    float part = saturate((most - bloom.threshold) / (1 - bloom.threshold));
    return c * part * part;
}

// Four squares of four in the corners, one in the middle that counts as much
// as they do: small lights don't flicker as they move (Jorge Jimenez, "Next
// Generation Post Processing in Call of Duty: Advanced Warfare", 2014)
[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * bloom.texel;
    if (bloom.threshold < -1) return float4(source.SampleLevel(uv, 0).rgb, 0);
    float2 d = bloom.texel;
    float2 h = 0.5 * d;
    float3 inner = at(uv + float2(-h.x, -h.y)) + at(uv + float2(h.x, -h.y)) + at(uv + float2(-h.x, h.y)) + at(uv + float2(h.x, h.y));
    float3 corners = at(uv + float2(-d.x, -d.y)) + at(uv + float2(d.x, -d.y)) + at(uv + float2(-d.x, d.y)) + at(uv + float2(d.x, d.y));
    float3 sides = at(uv + float2(0, -d.y)) + at(uv + float2(-d.x, 0)) + at(uv + float2(d.x, 0)) + at(uv + float2(0, d.y));
    return float4(inner * 0.125 + corners * 0.03125 + sides * 0.0625 + at(uv) * 0.125, 0);
}
