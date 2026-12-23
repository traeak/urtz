#include <metal_stdlib>
#include <metal_math>
#include <metal_texture>
using namespace metal;
struct pixelOutput_0
{
    float4 output_0 [[color(0)]];
};

[[fragment]] pixelOutput_0 fsMain()
{
    pixelOutput_0 _S1 = { float4(int4(int(1)) ) };
    return _S1;
}

