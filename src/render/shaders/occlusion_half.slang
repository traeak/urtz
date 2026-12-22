// Ambient occlusion: every other pixel of every other row of the depths, as
// looking around in fewer of them is much faster
#include "occlusion.slang"

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    return float4(depthAt(center(pos.xy)), 0, 0, 1);
}
