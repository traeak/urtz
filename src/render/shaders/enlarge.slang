// A view of the world drawn with fewer pixels than the window has (r_supersample
// below 1), onto the window: Catmull-Rom, which keeps edges sharper than the
// linear filter does.
// Drawn over the view with present.slang's vertex shader.

struct EnlargeUniforms {
    float4 from;    // the view in the small picture, in pixels: left, top, right, bottom
    float2 to;      // its left and top in the window
    float2 ratio;   // the small picture's pixels for one of the window
    float2 texel;   // 1 / width, 1 / height of the small picture
    float2 unused;
};
[[vk::binding(0, 3)]] ConstantBuffer<EnlargeUniforms> u : register(b0, space3);
[[vk::binding(0, 2)]] Sampler2D small : register(t0, space2) : register(s0, space2); // linear

float4 at(float2 p) {
    // nothing from outside the view
    return small.SampleLevel(clamp(p, u.from.xy + 0.5, u.from.zw - 0.5) * u.texel, 0);
}

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 p = (pos.xy - u.to) * u.ratio + u.from.xy;
    // the pixel's middle left of and above it, and how far it is from there
    float2 c = floor(p - 0.5) + 0.5;
    float2 f = p - c;

    // how much of the pixels before, here, next and after that
    float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
    float2 w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
    float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
    float2 w3 = f * f * (-0.5 + 0.5 * f);
    // the linear filter does the two in the middle at once
    float2 w12 = w1 + w2;
    float2 mid = c + w2 / w12;

    // without the four corners, which count for next to nothing
    float4 center = at(mid);
    float3 sum = center.rgb * (w12.x * w12.y);
    sum += at(float2(c.x - 1.0, mid.y)).rgb * (w0.x * w12.y);
    sum += at(float2(c.x + 2.0, mid.y)).rgb * (w3.x * w12.y);
    sum += at(float2(mid.x, c.y - 1.0)).rgb * (w12.x * w0.y);
    sum += at(float2(mid.x, c.y + 2.0)).rgb * (w12.x * w3.y);
    float all = w12.x * w12.y + (w0.x + w3.x) * w12.y + w12.x * (w0.y + w3.y);

    // no brighter or darker than the four around it: no outlines
    float3 a = at(c).rgb;
    float3 b = at(c + float2(1, 0)).rgb;
    float3 d = at(c + float2(0, 1)).rgb;
    float3 e = at(c + float2(1, 1)).rgb;
    return float4(clamp(sum / all, min(min(a, b), min(d, e)), max(max(a, b), max(d, e))), center.a);
}
