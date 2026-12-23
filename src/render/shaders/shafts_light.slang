// Sun shafts: the light that comes through, which is the sky's own, the more
// the closer to the sun it is, none from 25 degrees on: from all of the sky it
// would be a haze.  A dark sky gives little.
#include "shafts.slang"
[[vk::binding(1, 2)]] Sampler2D sky : register(t1, space2) : register(s1, space2);

float3 at(float2 uv) {
    if (outside(uv)) return 0;
    float3 c = source.SampleLevel(uv, 0).rgb * sky.SampleLevel(uv, 0).r;
    float most = max(c.r, max(c.g, c.b));
    return c * most * most;
}

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * shafts.texel;
    float2 d = 0.25 * shafts.texel;
    float3 c = 0.25 * (at(uv - d) + at(uv + d) + at(uv + float2(d.x, -d.y)) + at(uv + float2(-d.x, d.y)));

    float2 p = 2 * (uv - shafts.view.xy) / (shafts.view.zw - shafts.view.xy) - 1;
    float near = saturate((dot(normalize(float3(p.x * shafts.slope.x, -p.y * shafts.slope.y, 1)), shafts.sun.xyz) - 0.9) / 0.1);
    return float4(c * near * near, 0);
}
