// Player shadows: what of the light one player leaves on the map, 0 to 1
struct ShadowUniforms {
    float4 view;     // left, top, right, bottom of the view, 0 to 1
    float4 lens;     // 1 / the projection's x and y scale; its x and y offset
    float4 across;   // from the eye's space to the light's, in the game's units:
    float4 down;     // two directions across the light, 0 in the middle of the
    float4 away;     // player's tile, and away from the light
    float2 range;    // the projection's two numbers for z
    float2 texel;    // 1 / the target's size
    float2 tile;     // where the player's tile is in the pictures, 0 to 1
    float extent;    // half of what the tile shows
    float depth;     // how far it reaches
    float fade;      // from how far on the shadow gets weaker
    float strength;
    float2 unused;
};
[[vk::binding(0, 3)]] ConstantBuffer<ShadowUniforms> u : register(b0, space3);
[[vk::binding(0, 2)]] Sampler2D depths : register(t0, space2) : register(s0, space2);  // the map's, 1 where something else is in front
[[vk::binding(1, 2)]] Sampler2D nearest : register(t1, space2) : register(s1, space2); // the player's, as the light sees them
[[vk::binding(2, 2)]] Sampler2D first : register(t2, space2) : register(s2, space2);   // the map's behind the player

static const float tiles = 4;       // in a row of the pictures
static const float pixels = 512;    // of a tile

// Where the point at `uv` is for the light
float3 place(float2 uv, float z) {
    float dist = u.range.y / (2 * z - 1 + u.range.x);
    float2 ndc = (uv - u.view.xy) / (u.view.zw - u.view.xy) * 2 - 1;
    ndc.y = -ndc.y;
    float4 eye = float4((ndc + u.lens.zw) * u.lens.xy * dist, -dist, 1);
    return float3(dot(u.across, eye), dot(u.down, eye), dot(u.away, eye));
}

// A direction along the surface, from the neighbour one `step` to the side
// that is on the same one: z goes in a straight line over a flat surface
float3 along(float2 uv, float z, float3 p, float2 step) {
    float before = depths.SampleLevel(uv - step, 0).r;
    float after = depths.SampleLevel(uv + step, 0).r;
    float off_before = abs(2 * before - depths.SampleLevel(uv - 2 * step, 0).r - z);
    float off_after = abs(2 * after - depths.SampleLevel(uv + 2 * step, 0).r - z);
    if (off_before < off_after) return p - place(uv - step, before);
    return place(uv + step, after) - p;
}

[shader("fragment")]
float4 fsMain(float4 pos : SV_Position) : SV_Target {
    float2 uv = pos.xy * u.texel;
    float z = depths.SampleLevel(uv, 0).r;
    if (1 <= z) return 1;
    float3 p = place(uv, z);
    float unit = 2 * u.extent / pixels; // of a pixel of the tile
    float inside = u.extent - 4 * unit;
    if (inside <= max(abs(p.x), abs(p.y)) || p.z <= 0 || u.depth <= p.z) return 1;

    // four by four pixels of the tile, in squares of four: of each the left and
    // the right below, then the right and the left above
    float2 at = float2(p.x, -p.y) / unit + pixels / 2 - 0.5;
    float2 low = floor(at), part = at - low;
    float2 middle = low / (pixels * tiles) + u.tile; // where the first four meet
    float4 player[4];
    float least = 1;
    for (int i = 0; i < 4; i++) {
        player[i] = nearest.GatherRed(middle + float2(i & 1, i >> 1) * 2 / (pixels * tiles));
        least = min(least, min(min(player[i].x, player[i].y), min(player[i].z, player[i].w)));
    }
    if (1 <= least) return 1; // the light passes by the player

    // which way the surface looks: towards the eye, as it is seen
    float3 n = cross(along(uv, z, p, float2(u.texel.x, 0)), along(uv, z, p, float2(0, u.texel.y)));
    n /= max(length(n), 1e-20);
    if (dot(n, float3(u.across.w, u.down.w, u.away.w) - p) < 0) n = -n;
    float lit = smoothstep(0.08, 0.35, -n.z);

    if (lit <= 0) return 1;

    // the surface goes on like this around the point
    float2 rise = clamp(n.xy / -n.z, -8, 8);
    float slack = 0.5 + unit * (abs(rise.x) + abs(rise.y));
    float sum = 0;
    for (int i = 0; i < 4; i++) {
        float4 x = float4(-1, 0, 0, -1) + 2 * (i & 1), y = float4(0, 0, -1, -1) + 2 * (i >> 1);
        float4 d = p.z + rise.x * (x - part.x) * unit - rise.y * (y - part.y) * unit;
        float4 map = first.GatherRed(middle + float2(i & 1, i >> 1) * 2 / (pixels * tiles));
        float4 w = select(x < 0, float4(1 - part.x), select(1 < x, float4(part.x), float4(1))) *
            select(y < 0, float4(1 - part.y), select(1 < y, float4(part.y), float4(1)));
        bool4 dark = player[i] < 1 && player[i] * u.depth < d && d < map * u.depth + slack;
        sum += dot(select(dark, w, float4(0)), 1);
    }
    float dark = sum / 9 * lit * u.strength * (1 - smoothstep(u.fade, u.depth, p.z));
    float c = 1 - dark;
    return float4(c, c, c, 1);
}
