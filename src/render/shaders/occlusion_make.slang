// Ambient occlusion: how much of what is above a surface, near it, is taken up
// by other surfaces, from their depths (after McGuire, Mara and Luebke,
// "Scalable Ambient Obscurance", 2012)
#include "occlusion.slang"

static const int SAMPLES = 16;
static const int CLOSE = 4; // up to 2 to the power of this + 1 pixels away, all of them are looked at
static const float FADE = 1000, FAR = 2500; // no longer seen well, and fog may be there

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    // The depths here are `cells` pixels, and some more that make every level
    // half of the one before.  All is counted in those pixels.
    float z = depthAt(pos.xy * u.depthTexel);
    if (!counts(z)) return pack(1, 0);
    // where a pixel is, seen from the eye, one unit away
    float2 low = u.view.xy * u.cells, size = (u.view.zw - u.view.xy) * u.cells;
    float2 wide = 2 / size * u.lens.xy;
    float2 from = -low * wide + (u.lens.zw * float2(1, -1) - 1) * u.lens.xy;
    float2 across = pos.xy * wide + from;
    float3 p = float3(across, 1) * distanceOf(z);
    if (FAR <= p.z) return pack(1, z);

    float2 s = slope(pos.xy * u.depthTexel, z);
    float3 right = float3(across.x + wide.x, across.y, 1) * distanceOf(z + s.x) - p;
    float3 down = float3(across.x, across.y + wide.y, 1) * distanceOf(z + s.y) - p;
    float3 normal = normalize(cross(right, down));
    if (0 < dot(normal, p)) normal = -normal;

    // the radius in pixels, not too many
    float pixels = u.radius / (p.z * u.lens.y) * 0.5 * size.y;
    if (pixels < 1) return pack(1, z);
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

    // This is done sixteen times for every pixel, and what can be is done
    // before it: slow cards take as long as there are instructions in it.
    float2 middle = max(low, 0) + min(low + size, u.cells);
    float2 reach = middle * 0.5 - max(low, 0);
    middle *= 0.5;
    float2 way;
    sincos(t * 6.2831853, way.y, way.x);
    float step = pixels / SAMPLES, far = step * t;
    float fall = 1 / (radius * radius);
    float above = -0.25 - 0.002 * p.z - dot(p, normal);
    float least = 1 + unsure * unsure;
    float2 close = float2(u.range.x - 1, 2) / u.range.y; // 1 / the distance is close.x + close.y * depth
    float sum = 0;
    [ForceUnroll]
    for (int i = 0; i < SAMPLES; i++) {
        float away = max(far, 1);
        float2 at = pos.xy + way * away;
        far += step;
        way = way * -0.73736888 + float2(-way.y, way.x) * 0.67549029; // 2.39996323 on
        // Far away in a smaller copy: what pixels side by side look at is all over
        // the picture, but there it is close together, which the card reads faster
        int level = clamp(int(firstbithigh(uint(away))) - CLOSE, 0, u.smallest);
        int2 cell = int2(at) >> level;
        float2 corner = float2(cell << level) + 0.5;
#ifdef URT_SPIRV
        float there = depths.Load(int3(cell, level)).r; // faster
#else // (Slang gets that wrong for Direct3D)
        float there = depths.SampleLevel((cell + 0.5) * u.depthTexel * float(1 << level), level).r;
#endif
        // (the sky and the weapon are too far away to count)
        float3 other = float3(corner * wide + from, 1) / (close.x + close.y * there);
        float3 v = other - p;
        float d2 = dot(v, v);
        float near = saturate(1 - d2 * fall);
        float dark = near * near * max(dot(other, normal) + above, 0) / (d2 + least);
        sum += all(abs(at - middle) <= reach) ? dark : 0;
    }
    float dark = saturate(u.strength * sum * radius / SAMPLES * 1.5) * saturate((FAR - p.z) / (FAR - FADE));
    return pack(1 - dark, z);
}
