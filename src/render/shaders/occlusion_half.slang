// Ambient occlusion: every other pixel of every other row of the depths, as
// looking around in fewer of them is much faster; and the smaller copies of
// that, each again with every other one
#include "occlusion.slang"

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    return float4(depthAt((floor(pos.xy) * u.each + 0.5) * u.depthTexel), 0, 0, 1);
}
