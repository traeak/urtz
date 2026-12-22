// What SMAA.hlsl (https://github.com/iryoku/smaa, unchanged; LICENSE.txt)
// needs of the shading language, for smaa_edges, smaa_weights and
// smaa_blend.slang.  They are drawn over the whole target with present.slang's
// vertex shader; what its own would work out is worked out for each pixel.
struct SmaaUniforms {
    float4 metrics; // 1 / width, 1 / height, width, height
};
[[vk::binding(0, 3)]] ConstantBuffer<SmaaUniforms> smaa : register(b0, space3);

#define SMAA_RT_METRICS smaa.metrics
#define SMAA_PRESET_ULTRA
#define SMAA_CUSTOM_SL
// combined samplers, each point or linear as bound (gpu.zig); no mip levels
#define SMAATexture2D(tex) Sampler2D tex
#define SMAATexturePass2D(tex) tex
#define SMAASampleLevelZero(tex, coord) tex.SampleLevel(coord, 0)
#define SMAASampleLevelZeroPoint(tex, coord) tex.SampleLevel(coord, 0)
#define SMAASampleLevelZeroOffset(tex, coord, offset) tex.SampleLevel(coord, 0, offset)
#define SMAASample(tex, coord) tex.SampleLevel(coord, 0)
#define SMAASamplePoint(tex, coord) tex.SampleLevel(coord, 0)
#define SMAASampleOffset(tex, coord, offset) tex.SampleLevel(coord, 0, offset)
#define SMAA_FLATTEN [flatten]
#define SMAA_BRANCH [branch]
#include "SMAA.hlsl"

float2 texcoordOf(float4 pos) {
    return pos.xy * SMAA_RT_METRICS.xy; // the pixel's middle, from the top left
}
