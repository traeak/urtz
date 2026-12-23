// Sharpening (r_sharpen): what differs from the pixels around it differs more,
// in brightness only.  How far it can leave their range is limited, or edges
// would get a bright outline.
// Drawn over the whole target with present.slang's vertex shader.

struct SharpenUniforms {
    float4 step;    // 1 / width, 1 / height of the scene; one of the window's pixels over and down, 0 to 1
    float4 view;    // left, top, right, bottom in pixels: all else stays as it is
    float amount;   // 0 to 1
    float3 unused;
};
[[vk::binding(0, 3)]] ConstantBuffer<SharpenUniforms> u : register(b0, space3);
[[vk::binding(0, 2)]] Sampler2D scene : register(t0, space2) : register(s0, space2); // linear

// how much of the difference is added at most
static const float MOST = 2.0;
// how far it can go past the brightest and darkest around: as a part of the
// brightest, so that dark places don't get noisy, and at most
static const float PAST = 0.2;
static const float PAST_MOST = 0.06;

// a step of one of the 255 levels isn't detail, and would become a line across
// what is smooth and dark: from which difference on, and from where fully
static const float FLAT = 1.5 / 255;
static const float DETAIL = 5.0 / 255;

float luma(float2 uv) {
    // nothing from outside the view
    uv = clamp(uv, (u.view.xy + 0.5) * u.step.xy, (u.view.zw - 0.5) * u.step.xy);
    return dot(scene.SampleLevel(uv, 0).rgb, float3(0.299, 0.587, 0.114));
}

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * u.step.xy;
    float4 here = scene.SampleLevel(uv, 0);
    if (any(pos.xy < u.view.xy) || any(u.view.zw < pos.xy)) return here;

    float m = luma(uv);
    float n = luma(uv - float2(0, u.step.w));
    float s = luma(uv + float2(0, u.step.w));
    float w = luma(uv - float2(u.step.z, 0));
    float e = luma(uv + float2(u.step.z, 0));
    float least = min(m, min(min(n, s), min(w, e)));
    float most = max(m, max(max(n, s), max(w, e)));
    float amount = u.amount * smoothstep(FLAT, DETAIL, most - least);
    float past = amount * min(PAST * most, PAST_MOST);
    float sharp = m + amount * MOST * (m - (n + s + w + e) / 4);
    sharp = clamp(sharp, least - past, most + past);
    // brighter or darker, and of the same colour
    return float4(saturate(here.rgb * (max(sharp, 0) / max(m, 1.0 / 255))), here.a);
}
