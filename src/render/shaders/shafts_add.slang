// Sun shafts: onto the scene
#include "shafts.slang"

static const float MOST = 0.35;
static const float GAIN = 2; // so that r_sunShafts 1 is enough

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float3 c = source.SampleLevel(pos.xy * shafts.texel, 0).rgb * (GAIN * shafts.strength);
    // never more than MOST: who stands in the light must still be seen
    c /= 1 + max(c.r, max(c.g, c.b)) / MOST;
    // uneven, as in bloom_up.slang
    float noise = frac(52.9829189 * frac(dot(pos.xy, float2(0.06711056, 0.00583715)))) - 0.5;
    return float4(max(c + noise / 255 * saturate(c * 255), 0), 0); // the alpha stays
}
