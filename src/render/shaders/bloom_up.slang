// Bloom, on the way up: what is read, blurred, is added to the next larger
// copy, and at last to the scene.
#include "bloom.slang"

static const float MOST = 0.5;

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * bloom.texel;
    float2 d = bloom.from;
    float3 c = 0;
    for (int y = -1; y <= 1; y++)
        for (int x = -1; x <= 1; x++)
            c += source.SampleLevel(uv + d * float2(x, y), 0).rgb * ((2 - abs(x)) * (2 - abs(y)) / 16.0);
    c *= bloom.strength;
    if (bloom.threshold < 0) return float4(c, 0);
    // never more than MOST, or a shot in a bright room would blind
    c /= 1 + max(c.r, max(c.g, c.b)) / MOST;
    // the scene has 256 steps of brightness: uneven, so that a wide glow
    // doesn't show them as rings, but nothing where there is no glow
    float noise = frac(52.9829189 * frac(dot(pos.xy, float2(0.06711056, 0.00583715)))) - 0.5;
    c = max(c + noise / 255 * saturate(c * 255), 0);
    return float4(c, 0); // the alpha stays
}
