// Shiny surfaces: puts the reflections, half as large, on the scene: from the
// four pixels around, those on the same surface
#include "occlusion.slang"
[[vk::binding(1, 2)]] Sampler2D mask : register(t1, space2) : register(s1, space2);        // nearest, clamped
[[vk::binding(2, 2)]] Sampler2D reflected : register(t2, space2) : register(s2, space2);   // nearest, clamped

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * u.texel;
    if (mask.SampleLevel(uv, 0).r <= 0) discard;
    float z = depthAt(uv);
    if (!counts(z)) discard;
    float dist = distanceOf(z);
    float2 pixel = floor(uv / u.depthTexel);
    float2 change = slope((pixel + 0.5) * u.depthTexel, z);
    float2 first = floor(pixel / 2);
    float2 part = pixel / 2 - first;
    float4 sum = 0;
    float all = 0;
    for (int y = 0; y < 2; y++)
        for (int x = 0; x < 2; x++) {
            float2 cell = first + float2(x, y);
            float2 at = center(cell);
            float2 off = cell * 2 - pixel;
            float w = (x == 0 ? 1 - part.x : part.x) * (y == 0 ? 1 - part.y : part.y);
            w *= mask.SampleLevel(at, 0).r <= 0 ? 0
                : saturate(1 - abs(depthAt(at) - z - dot(off, change)) * unitsPerDepth(dist) / (4 + 0.01 * dist)) + 0.001;
            sum += w * reflected.SampleLevel((cell + 0.5) * u.along, 0);
            all += w;
        }
    return all <= 0 ? 0 : sum / all;
}
