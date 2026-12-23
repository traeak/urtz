// Sun shafts: the light on the way from a pixel to the sun, as in Kenny
// Mitchell, "Volumetric Light Scattering as a Post-Process" (GPU Gems 3,
// chapter 13).  Each pass looks at six places, six times as far apart as those
// of the pass before: three see 216.
#include "shafts.slang"

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 away = pos.xy * shafts.texel - shafts.center;
    float3 sum = 0;
    for (int i = 0; i < 6; i++) {
        float2 uv = shafts.center + away * exp(-shafts.span * i);
        if (!outside(uv)) sum += source.SampleLevel(uv, 0).rgb; // what isn't seen gives none
    }
    return float4(sum / 6, 0);
}
