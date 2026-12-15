// Scene -> swapchain through the engine's 256-entry gamma ramps (what
// GLimp_SetGamma loaded into the display hardware on the GL path):
// r_gamma and r_overBrightBits, on every platform.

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

[shader("fragment")]
float4 fsMain(VSOut i) : SV_Target {
    float3 c = scene.Sample(i.uv).rgb;
    float3 idx = (floor(c * 255.0 + 0.5) + 0.5) / 256.0;
    return float4(ramp.Sample(float2(idx.r, 0.5)).r,
                  ramp.Sample(float2(idx.g, 0.5)).g,
                  ramp.Sample(float2(idx.b, 0.5)).b, 1.0);
}
