// Shiny surfaces: what each pixel of one reflects, of what is on the screen:
// the way of the light is followed over the picture of depths
#include "occlusion.slang"
[[vk::binding(1, 2)]] Sampler2D mask : register(t1, space2) : register(s1, space2);   // nearest, clamped
[[vk::binding(2, 2)]] Sampler2D scene : register(t2, space2) : register(s2, space2);  // with smaller ones, clamped

static const int MOST = 120;  // steps, and how many pixels one is if that's enough
static const float STEP = 4;

float3 place(float2 uv, float z) {
    float dist = distanceOf(z);
    float2 p = (uv - u.view.xy) / (u.view.zw - u.view.xy) * 2 - 1;
    return float3((p + u.lens.zw * float2(1, -1)) * dist * u.lens.xy, dist);
}

// The other way around: where on the screen, and the depth there
float3 onScreen(float3 p) {
    float2 at = p.xy / (p.z * u.lens.xy) - u.lens.zw * float2(1, -1);
    return float3(u.view.xy + (at + 1) / 2 * (u.view.zw - u.view.xy), (u.range.y / p.z - u.range.x + 1) / 2);
}

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = center(pos.xy);
    float2 shine = mask.SampleLevel(uv, 0).rg;
    float z = depthAt(uv);
    if (shine.x <= 0 || !counts(z)) return 0;
    float3 p = place(uv, z);
    float2 s = slope(uv, z);
    float3 right = place(uv + float2(u.depthTexel.x, 0), z + s.x) - p;
    float3 down = place(uv + float2(0, u.depthTexel.y), z + s.y) - p;
    float3 normal = normalize(cross(right, down));
    if (0 < dot(normal, p)) normal = -normal;

    float3 look = normalize(p);
    float3 away = reflect(look, normal);
    // at a flat angle everything reflects more; towards the eye, what would be
    // reflected is mostly not on the screen
    float w = shine.x * u.strength * lerp(0.12, 1, pow(1 - saturate(-dot(normal, look)), 3));
    w *= saturate(1 + 2 * away.z);
    w = saturate(w);
    if (w <= 0.004) return 0;

    float3 from = p + normal * (0.5 + 0.004 * p.z);
    float reach = u.radius;
    if (away.z < 0) reach = min(reach, (from.z - 8) / -away.z);
    if (reach <= 0) return 0;
    // on the screen it is a straight line, over which depth changes evenly
    float3 a = onScreen(from), d = onScreen(from + away * reach) - a;
    float2 room = (float2(0 < d.x ? u.view.z : u.view.x, 0 < d.y ? u.view.w : u.view.y) - a.xy) / select(abs(d.xy) < 1e-7, float2(1e-7), d.xy);
    float all = min(1, min(abs(room.x), abs(room.y)));

    float before = 0, found = -1, passed = -1;
    int steps = int(clamp(length(d.xy * all / u.depthTexel) / STEP, 8, MOST));
    for (int i = 1; i <= steps && found < 0; i++) {
        float part = (float)i / steps;
        float t = all * part * lerp(part, 1, 0.6); // closer ones first
        float3 q = a + d * t;
        float there = depthAt(q.xy);
        if (counts(there) && there < q.z) {
            if (passed < 0) passed = t;
            float far = distanceOf(q.z), step = abs(far - distanceOf(a.z + d.z * before));
            if (far - distanceOf(there) < 24 + 2 * step) {
                float lo = before, hi = t;
                for (int k = 0; k < 6; k++) {
                    float mid = (lo + hi) / 2;
                    float m = depthAt(a.xy + d.xy * mid);
                    if (counts(m) && m < a.z + d.z * mid) hi = mid; else lo = mid;
                }
                float3 h = a + d * hi;
                if (abs(distanceOf(h.z) - distanceOf(depthAt(h.xy))) < 8 + 0.02 * far) found = hi;
            }
        }
        before = t;
    }
    if (found < 0) {
        // Nothing in the way as far as can be seen: the sky, if that is there.
        // Or the first thing it went behind, which hides what is reflected and
        // mostly looks like it; without it there would be holes of its shape.
        if (1 <= depthAt(a.xy + d.xy * all * 0.999)) found = all;
        else if (0 < passed) found = passed;
        else return 0;
    }
    float3 hit = a + d * found;
    float2 edge = min(hit.xy - u.view.xy, u.view.zw - hit.xy) / (u.view.zw - u.view.xy);
    w *= smoothstep(0, 0.12, edge.x) * smoothstep(0, 0.12, edge.y);

    // what is further from the surface is more blurred
    float3 q = place(hit.xy, min(hit.z, 0.99999));
    float wide = shine.y * length(q - from) / (length(q - from) + p.z) / u.lens.y * (u.view.w - u.view.y) / u.texel.y / 2;
    return float4(scene.SampleLevel(hit.xy, log2(max(wide, 1))).rgb * w, w);
}
