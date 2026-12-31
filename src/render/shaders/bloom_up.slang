// Bloom, on the way up: what is read, blurred, is added to the next larger
// copy, and at last to the scene.
#include "bloom.slang"

static const float MOST = 0.5;

// Onto the scene: the largest copy is blurred already, so one place will do
float4 onScene(float2 pos) {
    float3 c = source.SampleLevel(pos * bloom.texel, 0).rgb;
    c *= bloom.strength;
    // never more than MOST, or a shot in a bright room would blind
    c /= 1 + max(c.r, max(c.g, c.b)) / MOST;
    // the scene has 256 steps of brightness: uneven, so that a wide glow
    // doesn't show them as rings, but nothing where there is no glow
    float noise = frac(52.9829189 * frac(dot(pos, float2(0.06711056, 0.00583715)))) - 0.5;
    c = max(c + noise / 255 * saturate(c * 255), 0);
    return float4(c, 0); // the alpha stays
}

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    if (0 <= bloom.threshold) return onScene(pos.xy);
    // Three by three places a pixel apart, the middle ones counting twice.  Read
    // between pixels, those are four by four pixels, and four places will do: in
    // each direction one between the first two, one between the last two
    float2 at = pos.xy * bloom.texel / bloom.from - 0.5;
    float2 t = frac(at);
    float2 before = (floor(at) - 0.5 + (2 - t) / (3 - 2 * t)) * bloom.from;
    float2 after = (floor(at) + 1.5 + t / (1 + 2 * t)) * bloom.from;
    float2 w = (3 - 2 * t) / 4;
    float3 c = lerp(
        lerp(source.SampleLevel(after, 0).rgb, source.SampleLevel(float2(before.x, after.y), 0).rgb, w.x),
        lerp(source.SampleLevel(float2(after.x, before.y), 0).rgb, source.SampleLevel(before, 0).rgb, w.x), w.y);
    return float4(c * bloom.strength, 0);
}
