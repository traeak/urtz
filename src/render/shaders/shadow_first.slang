// Player shadows: the depth of the first of the map behind the player, as the
// light sees it.  A shadow falls on that and on nothing further on.
struct VSOut { // q3.slang's
    float4 pos : SV_Position;
    float4 color : TEXCOORD0;
    float2 st0 : TEXCOORD1;
    float2 st1 : TEXCOORD2;
    float clip : TEXCOORD3;
    float3 local : TEXCOORD4;
};
[[vk::binding(0, 2)]] Sampler2D nearest : register(t0, space2) : register(s0, space2); // the player's depth

[shader("fragment")]
float4 fsMain(VSOut i) : SV_Target {
    const float size = 2048; // of the pictures
    if (i.pos.z <= nearest.SampleLevel(i.pos.xy / size, 0).r) discard;
    return float4(i.pos.z, 0, 0, 1);
}
