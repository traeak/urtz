// The scene's picture into all samples of its pixels: what has been changed in
// the picture alone, before something is drawn on it with samples again.
// Drawn over the whole target with present.slang's vertex shader.
struct SpreadUniforms { float2 texel; float2 unused; }; // 1 / the size
[[vk::binding(0, 3)]] ConstantBuffer<SpreadUniforms> u : register(b0, space3);
[[vk::binding(0, 2)]] Sampler2D scene : register(t0, space2) : register(s0, space2); // of the same size, nearest

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target { return scene.SampleLevel(pos.xy * u.texel, 0); }
