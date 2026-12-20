// Fixed-function replacement for the Quake 3 renderer: one transform, then
// GL_MODULATE on unit 0, the unit-1 texture environment and the GL alpha test.
//
// Single source for every SDL GPU backend: `zig build shaders` compiles it to
// SPIR-V (Vulkan), MSL (Metal) and DXIL (D3D12).  Bindings follow
// SDL_CreateGPUShader's rules:
//   vertex uniforms    set 1 | [[buffer(0)]]                 | b0, space1
//   fragment samplers  set 2 | [[texture(n)]]+[[sampler(n)]] | tn+sn, space2
//   fragment uniforms  set 3 | [[buffer(0)]]                 | b0, space3
// Non-system semantics are TEXCOORDn: SDL's D3D12 input layout names every
// vertex attribute TEXCOORD<location>.
//
// Matrices arrive in OpenGL conventions (column-major, clip z in -w..w);
// SDL GPU wants clip z in 0..w on every backend, so remap z here.  SDL
// handles the y differences between backends itself.

struct VSIn {
    [[vk::location(0)]] float3 pos : TEXCOORD0;
    [[vk::location(1)]] float4 color : TEXCOORD1;   // UBYTE4_NORM
    [[vk::location(2)]] float2 st0 : TEXCOORD2;
    [[vk::location(3)]] float2 st1 : TEXCOORD3;
};

struct VSOut {
    float4 pos : SV_Position;
    float4 color : TEXCOORD0;
    float2 st0 : TEXCOORD1;
    float2 st1 : TEXCOORD2;
    float clip : TEXCOORD3;     // signed distance to the clip plane
};

struct VSUniforms {
    column_major float4x4 proj;
    column_major float4x4 modelview;
    float4 clipPlane;           // eye space; GL keeps dot(plane, eye) >= 0
    float4 flags;               // x: clip plane enabled
};
[[vk::binding(0, 1)]] ConstantBuffer<VSUniforms> vs : register(b0, space1);

[shader("vertex")]
VSOut vsMain(VSIn i) {
    float4 eye = mul(vs.modelview, float4(i.pos, 1.0));
    float4 p = mul(vs.proj, eye);
    p.z = (p.z + p.w) * 0.5;

    VSOut o;
    o.pos = p;
    o.color = i.color;
    o.st0 = i.st0;
    o.st1 = i.st1;
    o.clip = vs.flags.x > 0.5 ? dot(vs.clipPlane, eye) : 1.0;
    return o;
}

[[vk::binding(0, 2)]] Sampler2D tex0 : register(t0, space2) : register(s0, space2);
[[vk::binding(1, 2)]] Sampler2D tex1 : register(t1, space2) : register(s1, space2);

struct FSUniforms {
    int4 mode;  // x: texenv (0 none 1 modulate 2 add 3 replace 4 decal)
                // y: alpha test (0 none 1 GT0 2 LT80 3 GE80)
                // z: 1 = alpha to coverage instead of the test at 0.5
};
[[vk::binding(0, 3)]] ConstantBuffer<FSUniforms> fs : register(b0, space3);

[shader("fragment")]
float4 fsMain(VSOut i) : SV_Target {
    if (i.clip < 0.0)
        discard;

    float4 c = tex0.Sample(i.st0) * i.color;
    int env = fs.mode.x;
    if (env != 0) {
        float4 t = tex1.Sample(i.st1);
        if (env == 1)
            c *= t;
        else if (env == 2)
            c = float4(c.rgb + t.rgb, c.a * t.a);
        else if (env == 3)
            c = t;
        else
            c.rgb = lerp(c.rgb, t.rgb, t.a);
    }

    int at = fs.mode.y;
    if (fs.mode.z != 0 && (at == 2 || at == 3)) {
        // the samples of the pixel that are covered: the edge at 0.5 becomes
        // a pixel wide instead of a step (for fences, grates and leaves)
        float a = (c.a - 0.5) / max(fwidth(c.a), 0.0001) + 0.5;
        c.a = saturate(at == 3 ? a : 1.0 - a);
        if (c.a <= 0.0)
            discard;
        return c;
    }
    if ((at == 1 && c.a <= 0.0) || (at == 2 && c.a >= 0.5) || (at == 3 && c.a < 0.5))
        discard;

    return c;
}
