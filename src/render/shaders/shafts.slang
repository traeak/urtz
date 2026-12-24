// What the shaders of r_sunShafts share.  They are drawn over the whole target
// with present.slang's vertex shader.

struct ShaftUniforms {
    float4 view;     // left, top, right, bottom of the view, 0 to 1
    float4 sun;      // where the sun is: right, up, ahead
    float2 slope;    // how far right and up the view goes, one ahead
    float2 texel;    // 1 / the target's size
    float2 center;   // the sun's place in the picture, also outside of it
    float span;      // shafts_blur.slang: how far to look
    float strength;
    // shafts_ease.slang
    float4 turn[3];  // from right, up and ahead to what they were in the last frame
    float2 old_slope; // its slope
    float up, down;  // how far to go to more light, and to less
    float old;       // 1 if the last frame's light counts
};
[[vk::binding(0, 3)]] ConstantBuffer<ShaftUniforms> shafts : register(b0, space3);
[[vk::binding(0, 2)]] Sampler2D source : register(t0, space2) : register(s0, space2); // linear, clamped

bool outside(float2 uv) {
    return any(uv < shafts.view.xy) || any(shafts.view.zw < uv);
}
