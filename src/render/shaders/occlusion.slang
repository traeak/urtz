// What the ambient occlusion shaders share.  Depth is as in the depth buffer,
// 0 to 1, which changes evenly over a flat surface on the screen.

struct OcclusionUniforms {
    float4 view;     // left, top, right, bottom of the view, 0 to 1
    float4 lens;     // 1 / the projection's x and y scale; its x and y offset
    float2 range;    // the projection's two numbers for z
    float radius;    // how far what darkens can be, in the game's units
    float strength;
    float2 depthTexel;  // 1 / the size of the picture of depths that is read
    float2 texel;       // 1 / the target's size
    float2 along;       // the blur's direction; 1 / the occlusion's size when it is added
    int each;           // of how many pixels of the depths, each way, one is taken
    int smallest;       // of the half as large depths, the last level
    float2 cells;       // the occlusion's size; 1 / that of the half as large depths when it is added
    float2 unused;
};
[[vk::binding(0, 3)]] ConstantBuffer<OcclusionUniforms> u : register(b0, space3);
[[vk::binding(0, 2)]] Sampler2D depths : register(t0, space2) : register(s0, space2); // nearest, clamped

// The player's weapon is drawn in the nearest 0.3 of the range, where nothing
// else is; the sky is at 1.  Neither gets darker nor makes darker.
bool counts(float z) { return 0.3 < z && z < 1; }

float depthAt(float2 uv) { return depths.SampleLevel(uv, 0).r; }

float distanceOf(float z) { return u.range.y / (2 * z - 1 + u.range.x); }

// How much the distance changes for a small change of depth there
float unitsPerDepth(float dist) { return 2 * dist * dist / abs(u.range.y); }

// Of the surface at uv, how depth changes with a pixel to the right and down:
// of both sides the one that changes less, as the other can be another surface
float2 slope(float2 uv, float z) {
    float2 d = u.depthTexel;
    float l = z - depthAt(uv - float2(d.x, 0)), r = depthAt(uv + float2(d.x, 0)) - z;
    float t = z - depthAt(uv - float2(0, d.y)), b = depthAt(uv + float2(0, d.y)) - z;
    return float2(abs(l) < abs(r) ? l : r, abs(t) < abs(b) ? t : b);
}

// Whether what is `off` units of depth off a surface is still on it
float same(float off, float dist) {
    return saturate(1 - abs(off) * unitsPerDepth(dist) / (0.1 * u.radius + 0.01 * dist));
}

// The light that is left and the depth it is at, in one texel, as the blur needs
// both of many.  The depth has 24 bits; it is 0 for what doesn't count.
float4 pack(float light, float z) {
    uint d = uint(z * 16777215.0 + 0.5);
    return float4(float3(d >> 16, d >> 8 & 255, d & 255) / 255.0, light);
}
float depthIn(float4 packed) {
    return dot(packed.rgb, float3(255.0 * 65536.0, 255.0 * 256.0, 255.0) / 16777215.0);
}

// The middle of the pixel of the full picture of depths that a pixel of the
// half one, and of the occlusion, is about
float2 center(float2 pixel) { return (floor(pixel) * 2 + 0.5) * u.depthTexel; }
