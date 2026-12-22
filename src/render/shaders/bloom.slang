// What bloom_down.slang and bloom_up.slang share.  They are drawn over the
// whole target with present.slang's vertex shader.

struct BloomUniforms {
    float2 texel;    // 1 / the target's size
    float2 from;     // 1 / the size of what is read
    float4 view;     // left, top, right, bottom of the view, 0 to 1
    float threshold; // what is darker doesn't glow; less than 0: all does
    float strength;
    float2 unused;
};
[[vk::binding(0, 3)]] ConstantBuffer<BloomUniforms> bloom : register(b0, space3);
[[vk::binding(0, 2)]] Sampler2D source : register(t0, space2) : register(s0, space2); // linear, clamped
