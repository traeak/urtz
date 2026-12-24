// Shiny surfaces: how shiny what q3.slang draws is, with its vertex shader and
// its alpha test, where it isn't hidden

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
    float4 soft;    // of shine_mask.slang: how strongly it reflects, how blurred
};
[[vk::binding(0, 3)]] ConstantBuffer<FSUniforms> fs : register(b0, space3);

// By q3.slang's alpha test
bool hidden(VSOut i) {
    float a = tex0.Sample(i.st0).a * i.color.a;
    return i.clip < 0.0 || (fs.mode.y == 1 && a <= 0.0) || (fs.mode.y == 2 && 0.5 <= a) || (fs.mode.y == 3 && a < 0.5);
}

[shader("fragment")]
float4 fsMain(VSOut i) : SV_Target {
    if (hidden(i)) discard;
    return float4(fs.soft.x, fs.soft.y, 0, 1);
}
