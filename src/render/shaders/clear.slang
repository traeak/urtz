// Viewport-limited clear (GL clears honour the scissor; render-pass clears
// can't): a full-viewport triangle at the far plane in a uniform colour.

struct VSIn {
    [[vk::location(0)]] float3 pos : TEXCOORD0;
};

[shader("vertex")]
float4 vsMain(VSIn i) : SV_Position {
    return float4(i.pos.xy, 1.0, 1.0);
}

struct FSUniforms {
    float4 color;
};
[[vk::binding(0, 3)]] ConstantBuffer<FSUniforms> fs : register(b0, space3);

[shader("fragment")]
float4 fsMain() : SV_Target {
    return fs.color;
}
