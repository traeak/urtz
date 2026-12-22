// Ambient occlusion: what the scene's colours are multiplied by, from the four
// pixels of the occlusion around, of which those on the same surface count
#include "occlusion.slang"
[[vk::binding(1, 2)]] Sampler2D occlusion : register(t1, space2) : register(s1, space2); // nearest, clamped

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * u.texel;
    float z = depthAt(uv);
    if (!counts(z)) return 1;
    float dist = distanceOf(z);
    float2 pixel = floor(uv / u.depthTexel);
    float2 change = slope((pixel + 0.5) * u.depthTexel, z);
    float2 first = floor(pixel / 2);
    float2 part = pixel / 2 - first; // 0 or a half
    float sum = 0, all = 0;
    for (int y = 0; y < 2; y++)
        for (int x = 0; x < 2; x++) {
            float2 cell = first + float2(x, y);
            float there = depthAt(center(cell));
            float2 away = cell * 2 - pixel;
            float w = (x == 0 ? 1 - part.x : part.x) * (y == 0 ? 1 - part.y : part.y);
            w *= counts(there) ? same(there - z - dot(away, change), dist) + 0.001 : 0;
            sum += w * occlusion.SampleLevel((cell + 0.5) * u.along, 0).r;
            all += w;
        }
    float c = all <= 0 ? 1 : sum / all;
    return float4(c, c, c, 1);
}
