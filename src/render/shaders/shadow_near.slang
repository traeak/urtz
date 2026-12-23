// Player shadows: the depth of a player as the light sees them, with q3.slang's
// vertex shader
struct VSOut { // q3.slang's
    float4 pos : SV_Position;
    float4 color : TEXCOORD0;
    float2 st0 : TEXCOORD1;
    float2 st1 : TEXCOORD2;
    float clip : TEXCOORD3;
    float3 local : TEXCOORD4;
};

[shader("fragment")]
float4 fsMain(VSOut i) : SV_Target { return float4(i.pos.z, 0, 0, 1); }
