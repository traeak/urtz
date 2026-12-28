// Player shadows: what the scene's colours are multiplied by
struct AddUniforms { float2 texel; float2 unused; };
[[vk::binding(0, 3)]] ConstantBuffer<AddUniforms> u : register(b0, space3);
[[vk::binding(0, 2)]] Sampler2D mask : register(t0, space2) : register(s0, space2);

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float c = mask.SampleLevel(pos.xy * u.texel, 0).r;
    if (1 <= c) discard; // nothing changes
    return float4(c, c, c, 1);
}
