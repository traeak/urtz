// Ambient occlusion: every other pixel of every other row of the depths, as
// looking around in fewer of them is much faster; and the smaller copies of
// that, each again with every other one.  The weapon is as far away as can be in
// them, so that it doesn't need to be told from the rest each time
#include "occlusion.slang"

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = (floor(pos.xy) * u.each + 0.5) * u.depthTexel;
    if (any(1 < uv)) return 1; // nothing is there: they are a little larger
    float z = depthAt(uv);
    return float4(1 < u.each && z <= 0.3 ? 1 : z, 0, 0, 1);
}
