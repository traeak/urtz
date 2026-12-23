// Scene -> swapchain, or what a screenshot or a video reads: through the
// engine's 256-entry gamma ramps (what GLimp_SetGamma loaded into the display
// hardware on the GL path: r_gamma and r_overBrightBits, on every platform),
// then r_contrast and r_saturation, and to eight bits a colour.

// gl_VertexIndex for SPIR-V (SV_VertexID would subtract BaseVertex and need
// DrawParameters, which Vulkan 1.0 lacks); SV_VertexID elsewhere.
#ifdef URT_SPIRV
#define VERTEX_ID SV_VulkanVertexID
#else
#define VERTEX_ID SV_VertexID
#endif

struct VSOut {
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
};

// Full-screen triangle, no vertex input.
[shader("vertex")]
VSOut vsMain(uint id : VERTEX_ID) {
    float2 p = float2(float((id << 1) & 2), float(id & 2));
    VSOut o;
    o.uv = float2(p.x, 1.0 - p.y);      // SDL GPU texture origin is top-left
    o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0);
    return o;
}

[[vk::binding(0, 2)]] Sampler2D scene : register(t0, space2) : register(s0, space2);
[[vk::binding(1, 2)]] Sampler2D ramp : register(t1, space2) : register(s1, space2);  // 256x1, r/g/b ramps in r/g/b

[[vk::binding(0, 3)]] cbuffer Look : register(b0, space3) {
    float contrast;     // 0: as it is; to 1 more, below 0 less
    float saturation;   // 1: as it is; 0: grey
    float2 unused;
};

// 0 to 63, each once in a square of 8 by 8 pixels, near ones far apart:
// Bayer's matrix, from the bits of the place
uint bayer(uint2 p) {
    uint a = p.x ^ p.y;
    return (a & 1) << 5 | (p.y & 1) << 4 | (a & 2) << 2 | (p.y & 2) << 1 | (a & 4) >> 1 | (p.y & 4) >> 2;
}

[shader("fragment")]
float4 fsMain(VSOut i) : SV_Target {
    // between two entries of a ramp for what is between two of its 256 steps
    float3 idx = (scene.Sample(i.uv).rgb * 255.0 + 0.5) / 256.0;
    float3 c = float3(ramp.Sample(float2(idx.r, 0.5)).r,
                      ramp.Sample(float2(idx.g, 0.5)).g,
                      ramp.Sample(float2(idx.b, 0.5)).b);

    // an S from black to white: neither ever gets cut off
    c = lerp(c, c * c * (3.0 - 2.0 * c), contrast);
    c = saturate(lerp(dot(c, float3(0.299, 0.587, 0.114)).xxx, c, saturation));

    // What is between two steps of eight bits gets the upper one in as many
    // pixels as it's near to it, instead of an edge where it's half way.  A
    // whole step stays as it is.
    float rise = (float(bayer(uint2(i.pos.xy))) + 0.5) / 64.0;
    return float4(floor(c * 255.0 + rise) / 255.0, 1.0);
}
