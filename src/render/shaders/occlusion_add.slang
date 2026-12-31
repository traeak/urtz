// Ambient occlusion: what the scene's colours are multiplied by, from the four
// pixels of the occlusion around, of which those on the same surface count
#include "occlusion.slang"
[[vk::binding(1, 2)]] Sampler2D occlusion : register(t1, space2) : register(s1, space2); // nearest, clamped; the light is its alpha
[[vk::binding(2, 2)]] Sampler2D halves : register(t2, space2) : register(s2, space2);    // the depths it is of

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * u.texel;
    float2 pixel = floor(uv / u.depthTexel);
    float2 first = floor(pixel / 2);
    // the four at once, from the corner where they meet: of the left and the
    // right below, then the right and the left above
    float2 middle = (first + 1) * u.along;
    float4 light = occlusion.GatherAlpha(middle);
    if (all(1 <= light)) discard; // most of a picture: nothing changes
    float z = depthAt(uv);
    if (!counts(z)) discard;
    float dist = distanceOf(z);
    float2 change = slope((pixel + 0.5) * u.depthTexel, z);
    float2 part = pixel / 2 - first; // 0 or a half
    float4 there = halves.GatherRed((first + 1) * u.cells);
    float4 x = float4(0, 1, 1, 0), y = float4(1, 1, 0, 0);
    float4 w = lerp(1 - part.x, part.x, x) * lerp(1 - part.y, part.y, y);
    float4 off = there - z - (x * 2 - part.x * 2) * change.x - (y * 2 - part.y * 2) * change.y;
    float4 on = saturate(1 - abs(off) * unitsPerDepth(dist) / (0.1 * u.radius + 0.01 * dist)) + 0.001;
    w *= select(0.3 < there && there < 1, on, float4(0));
    float sum = dot(w, 1);
    if (sum <= 0) discard;
    float c = dot(w, light) / sum;
    return float4(c, c, c, 1);
}
