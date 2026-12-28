// Ambient occlusion: how much of what is above a surface, near it, is taken up
// by other surfaces, from their depths (after McGuire, Mara and Luebke,
// "Scalable Ambient Obscurance", 2012)
#include "occlusion.slang"

static const int SAMPLES = 16;
static const int CLOSE = 4; // up to 2 to the power of this + 1 pixels away, all of them are looked at
static const float FADE = 1000, FAR = 2500; // no longer seen well, and fog may be there

float3 place(float2 uv, float z) {
    float dist = distanceOf(z);
    float2 p = (uv - u.view.xy) / (u.view.zw - u.view.xy) * 2 - 1;
    return float3((p + u.lens.zw * float2(1, -1)) * dist * u.lens.xy, dist);
}

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * u.depthTexel;
    float z = depthAt(uv);
    if (!counts(z)) return 1;
    float3 p = place(uv, z);
    if (FAR <= p.z) return 1;

    float2 s = slope(uv, z);
    float3 right = place(uv + float2(u.depthTexel.x, 0), z + s.x) - p;
    float3 down = place(uv + float2(0, u.depthTexel.y), z + s.y) - p;
    float3 normal = normalize(cross(right, down));
    if (0 < dot(normal, p)) normal = -normal;

    // the radius in pixels, not too many
    float2 size = (u.view.zw - u.view.xy) / u.depthTexel;
    float pixels = u.radius / (p.z * u.lens.y) * 0.5 * size.y;
    if (pixels < 1) return 1;
    // Closer than some pixels, how near something is isn't known: far away a
    // pixel of the floor is so long that the dark along a wall would jump with
    // every turn of the head.  So there it is spread, as over 8 pixels.
    float unsure = 8 * u.radius / pixels;
    float most = 0.2 * size.y;
    float radius = u.radius * min(1, most / pixels);
    pixels = min(pixels, most);

    // each pixel of four by four looks elsewhere; the blur takes them together
    int2 four = int2(pos.xy) & 3;
    static const float turn[16] = { 0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5 };
    float t = (turn[four.y * 4 + four.x] + 0.5) / 16;

    int2 all = int2(1 / u.depthTexel + 0.5);
    float sum = 0;
    float r2 = radius * radius;
    float bias = 0.25 + 0.002 * p.z;
    for (int i = 0; i < SAMPLES; i++) {
        float a = i * 2.39996323 + t * 6.2831853;
        float away = max(pixels * (i + t) / SAMPLES, 1);
        float2 at = uv + float2(cos(a), sin(a)) * away * u.depthTexel;
        if (any(at < u.view.xy) || any(u.view.zw < at)) continue;
        // Far away in a smaller copy: what pixels side by side look at is all over
        // the picture, but there it is close together, which the card reads faster
        int level = clamp(int(log2(away)) - CLOSE, 0, u.smallest);
        int2 size_there = max(all >> level, 1);
        int2 cell = min(int2(at / u.depthTexel) >> level, size_there - 1);
        at = (float2(cell << level) + 0.5) * u.depthTexel;
#ifdef URT_SPIRV
        float there = depths.Load(int3(cell, level)).r; // faster
#else // (Slang gets that wrong for Direct3D)
        float there = depths.SampleLevel((cell + 0.5) / size_there, level).r;
#endif
        if (!counts(there)) continue;
        float3 v = place(at, there) - p;
        float d2 = dot(v, v);
        float near = saturate(1 - d2 / r2);
        sum += near * near * max(dot(v, normal) - bias, 0) / (d2 + 1 + unsure * unsure) * radius;
    }
    float dark = saturate(u.strength * sum / SAMPLES * 1.5) * saturate((FAR - p.z) / (FAR - FADE));
    return 1 - dark;
}
