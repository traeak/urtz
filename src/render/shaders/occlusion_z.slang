// Ambient occlusion: the depth of what q3.slang draws, with its vertex shader
// and its alpha test, as a picture that can be read

struct VSOut { // q3.slang's
    float4 pos : SV_Position;
    float4 color : TEXCOORD0;
    float2 st0 : TEXCOORD1;
    float2 st1 : TEXCOORD2;
    float clip : TEXCOORD3;
    float3 local : TEXCOORD4;
};
[[vk::binding(0, 2)]] Sampler2D tex0 : register(t0, space2) : register(s0, space2);

struct FSUniforms { // q3.slang's
    int4 mode;
    float4 light;
    float4 lightColor;
    float4 soft;    // x below 0: something that smoke doesn't fade towards
};
[[vk::binding(0, 3)]] ConstantBuffer<FSUniforms> fs : register(b0, space3);

void cut(VSOut i) {
    if (i.clip < 0.0) discard;
    float a = tex0.Sample(i.st0).a * i.color.a;
    if (fs.mode.y == 1 && a <= 0.0) discard;
    if (fs.mode.y == 2 && 0.5 <= a) discard;
    if (fs.mode.y == 3 && a < 0.5) discard;
}

float4 ofMap(VSOut i) { return float4(fs.soft.x < 0 ? 1.0 : i.pos.z, 0, 0, 1); }

[shader("fragment")]
float4 fsMain(VSOut i) : SV_Target {
    cut(i);
    return ofMap(i);
}

// Where nothing is cut out, so that the GPU knows the depth before
[shader("fragment")]
float4 fsSolid(VSOut i) : SV_Target { return ofMap(i); }

// Two pictures at once: everything's depth, and the map's
struct Both {
    float4 all : SV_Target0;
    float4 map : SV_Target1;
};

[shader("fragment")]
Both fsBoth(VSOut i) {
    cut(i);
    return { float4(i.pos.z, 0, 0, 1), ofMap(i) };
}

[shader("fragment")]
Both fsBothSolid(VSOut i) { return { float4(i.pos.z, 0, 0, 1), ofMap(i) }; }
