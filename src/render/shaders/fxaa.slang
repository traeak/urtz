// FXAA: finds edges by brightness and moves the place a pixel is read from
// towards the other side of its edge, by where along the edge it is.  After
// the method of Timothy Lottes' FXAA 3.11 ("quality"), written anew.
// Drawn over the whole target with present.slang's vertex shader.

struct FxaaUniforms {
    float4 metrics; // 1 / width, 1 / height, width, height
    float4 view;    // left, top, right, bottom in pixels: all else stays as it is
};
[[vk::binding(0, 3)]] ConstantBuffer<FxaaUniforms> fxaa : register(b0, space3);
[[vk::binding(0, 2)]] Sampler2D scene : register(t0, space2) : register(s0, space2); // linear

// what differs less than this, or than this part of the brightest, is no edge
static const float LEAST = 0.0312;
static const float LEAST_PART = 0.125;
// how much of a lone pixel goes into those around it
static const float LONE = 0.75;
// how far each step along an edge goes, in pixels
static const int STEPS = 12;
static const float STEP[STEPS] = { 1.0, 1.0, 1.0, 1.0, 1.0, 1.5, 2.0, 2.0, 2.0, 2.0, 4.0, 8.0 };

float luma(float3 c) {
    return dot(c, float3(0.299, 0.587, 0.114));
}

float lumaAt(float2 uv) {
    return luma(scene.SampleLevel(uv, 0).rgb);
}

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 px = fxaa.metrics.xy;
    float2 uv = pos.xy * px;
    float4 here = scene.SampleLevel(uv, 0);
    if (any(pos.xy < fxaa.view.xy) || any(fxaa.view.zw < pos.xy)) return here;

    float m = luma(here.rgb);
    float n = lumaAt(uv + float2(0, -px.y));
    float s = lumaAt(uv + float2(0, px.y));
    float w = lumaAt(uv + float2(-px.x, 0));
    float e = lumaAt(uv + float2(px.x, 0));
    float most = max(m, max(max(n, s), max(w, e)));
    float range = most - min(m, min(min(n, s), min(w, e)));
    if (range < max(LEAST, most * LEAST_PART)) return here;

    float nw = lumaAt(uv + float2(-px.x, -px.y));
    float ne = lumaAt(uv + float2(px.x, -px.y));
    float sw = lumaAt(uv + float2(-px.x, px.y));
    float se = lumaAt(uv + float2(px.x, px.y));

    // does the edge go across or up?
    float across = abs(nw + sw - 2 * w) + 2 * abs(n + s - 2 * m) + abs(ne + se - 2 * e);
    float up = abs(nw + ne - 2 * n) + 2 * abs(w + e - 2 * m) + abs(sw + se - 2 * s);
    bool level = up <= across;

    // the side of the pixel it is on: the one that differs more
    float before = level ? n : w;
    float after = level ? s : e;
    bool first = abs(after - m) <= abs(before - m);
    float2 side = level ? float2(0, px.y) : float2(px.x, 0);
    if (first) side = -side;
    float edge = 0.5 * (m + (first ? before : after)); // the brightness on the edge itself
    float enough = 0.25 * max(abs(before - m), abs(after - m));

    // along the edge, both ways, to where it ends
    float2 along = level ? float2(px.x, 0) : float2(0, px.y);
    float2 start = uv + 0.5 * side;
    float back = 0, forth = 0;       // how far, in pixels
    float at_back = 0, at_forth = 0; // the brightness there, against the edge's
    bool end_back = false, end_forth = false;
    for (int i = 0; i < STEPS && !(end_back && end_forth); i++) {
        if (!end_back) {
            back += STEP[i];
            at_back = lumaAt(start - along * back) - edge;
            end_back = enough <= abs(at_back);
        }
        if (!end_forth) {
            forth += STEP[i];
            at_forth = lumaAt(start + along * forth) - edge;
            end_forth = enough <= abs(at_forth);
        }
    }

    // at the nearer end the edge steps to one side; only the pixels on the
    // other side of it have some of what is beyond the edge
    float nearer = back < forth ? at_back : at_forth;
    float move = (m < edge) != (nearer < 0) ? 0.5 - min(back, forth) / (back + forth) : 0;

    // a lone pixel, or a line thinner than one
    float around = (2 * (n + s + w + e) + nw + ne + sw + se) / 12;
    float lone = smoothstep(0, 1, saturate(abs(around - m) / range));
    move = max(move, lone * lone * LONE);

    return float4(scene.SampleLevel(uv + side * move, 0).rgb, here.a);
}
