// Sun shafts: the light on the way from a pixel to the sun, as in Kenny
// Mitchell, "Volumetric Light Scattering as a Post-Process" (GPU Gems 3,
// chapter 13).  Each pass looks at six places, six times as far apart as those
// of the pass before: three see 216.
#include "shafts.slang"

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 away = pos.xy * shafts.texel - shafts.center;
    // A sun outside of the view, often just above it if that is wide: the
    // light on the way there is taken to be what it is at the view's edge
    float2 edge = clamp(shafts.center, shafts.view.xy + 0.5 * shafts.texel, shafts.view.zw - 0.5 * shafts.texel);
    float2 part = (edge - shafts.center) / select(abs(away) < 0.00001, float2(1, 1), away);
    float least = saturate(max(part.x, part.y));

    float3 sum = 0;
    for (int i = 0; i < 6; i++)
        sum += source.SampleLevel(shafts.center + away * max(exp(-shafts.span * i), least), 0).rgb;
    return float4(sum / 6, 0);
}
