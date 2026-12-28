// Fixed-function replacement for the Quake 3 renderer: one transform, then
// GL_MODULATE on unit 0, the unit-1 texture environment and the GL alpha test.
//
// Single source for every SDL GPU backend: `zig build shaders` compiles it to
// SPIR-V (Vulkan), MSL (Metal) and DXIL (D3D12).  Bindings follow
// SDL_CreateGPUShader's rules:
//   vertex uniforms    set 1 | [[buffer(0)]]                 | b0, space1
//   fragment samplers  set 2 | [[texture(n)]]+[[sampler(n)]] | tn+sn, space2
//   fragment uniforms  set 3 | [[buffer(0)]]                 | b0, space3
// Non-system semantics are TEXCOORDn: SDL's D3D12 input layout names every
// vertex attribute TEXCOORD<location>.
//
// Matrices arrive in OpenGL conventions (column-major, clip z in -w..w);
// SDL GPU wants clip z in 0..w on every backend, so remap z here.  SDL
// handles the y differences between backends itself.

struct VSIn {
    [[vk::location(0)]] float3 pos : TEXCOORD0;
    [[vk::location(1)]] float4 color : TEXCOORD1;   // UBYTE4_NORM
    [[vk::location(2)]] float2 st0 : TEXCOORD2;
    [[vk::location(3)]] float2 st1 : TEXCOORD3;
};

struct VSOut {
    float4 pos : SV_Position;
    float4 color : TEXCOORD0;
    float2 st0 : TEXCOORD1;
    float2 st1 : TEXCOORD2;
    float clip : TEXCOORD3;     // signed distance to the clip plane
    float3 local : TEXCOORD4;   // the vertex as it came, for lights
};

struct VSUniforms {
    column_major float4x4 proj;
    column_major float4x4 modelview;
    float4 clipPlane;           // eye space; GL keeps dot(plane, eye) >= 0
    float4 flags;               // x: clip plane enabled, y: lit here, with
    // a model's light, 0 to 255: what comes from everywhere, what comes from
    // 'lightDir' (in the space of the vertexes), and the colour without it
    float4 ambient;
    float4 directed;
    float4 lightDir;
    float4 dark;
};
[[vk::binding(0, 1)]] ConstantBuffer<VSUniforms> vs : register(b0, space1);

// The colour of a vertex by its normal, whole steps of 1 / 255 as from
// shade_calc.zig's diffuseColor.  vertex.zig puts the normal's x and y into
// the second texture's coordinates, and its z into the colour's red and green
float3 modelLight(VSIn i) {
    float2 bytes = round(i.color.rg * 255.0);
    float3 normal = float3(i.st1, (bytes.x + bytes.y * 256.0 - 32768.0) / 16383.0);
    float incoming = dot(normal, vs.lightDir.xyz);
    if (incoming <= 0.0)
        return vs.dark.rgb / 255.0;
    return floor(clamp(vs.ambient.rgb + incoming * vs.directed.rgb, 0.0, 255.0)) / 255.0;
}

[shader("vertex")]
VSOut vsMain(VSIn i) {
    float4 eye = mul(vs.modelview, float4(i.pos, 1.0));
    float4 p = mul(vs.proj, eye);
    p.z = (p.z + p.w) * 0.5;

    VSOut o;
    o.pos = p;
    bool lit = vs.flags.y > 0.5;
    o.color = lit ? float4(modelLight(i), i.color.a) : i.color;
    o.st0 = i.st0;
    o.st1 = lit ? float2(0.0) : i.st1;
    o.local = i.pos;
    o.clip = vs.flags.x > 0.5 ? dot(vs.clipPlane, eye) : 1.0;
    return o;
}

[[vk::binding(0, 2)]] Sampler2D tex0 : register(t0, space2) : register(s0, space2);
[[vk::binding(1, 2)]] Sampler2D tex1 : register(t1, space2) : register(s1, space2);

struct FSUniforms {
    int4 mode;  // x: texenv (0 none 1 modulate 2 add 3 replace 4 decal)
                // y: alpha test (0 none 1 GT0 2 LT80 3 GE80)
                // z: 1 = alpha to coverage instead of the test at 0.5
                // w: a dynamic light's light (1; 2: on both sides)
    float4 light;       // where it is, 1 / how far it reaches
    float4 lightColor;  // and 1 / how many times it is drawn over itself
    float4 soft;        // fsSoft: from how far in front of the map it fades,
                        // the projection's two numbers for z, what fades
                        // (1 the alpha, 2 all, 3 all towards white); fsGamma,
                        // fsPlainGamma: 1 / r_gamma, and how it is blended
                        // (surface_gamma.zig's Blended)
    float2 texel;       // 1 / the scene's size
    float detail;       // r_textureDetail: how much grain the first texture
                        // gets up close, or below 0 the second
    uint detailSize;    // and that one's width << 16 | height
};
[[vk::binding(0, 3)]] ConstantBuffer<FSUniforms> fs : register(b0, space3);

float corner(uint n) {
    n = (n ^ (n >> 15)) * 0x2c1b3c6du;
    n = (n ^ (n >> 12)) * 0x297a2d39u;
    return float((n >> 8) & 0xffffu) * (2.0 / 65535.0) - 1.0;
}

// Random from -1 to 1 at whole numbers and smooth between them; and as if lit
// from a side, by how it rises there.  0 on average, both
float grain(float3 p) {
    float3 cell = floor(p);
    float3 f = p - cell;
    float3 u = f * f * f * (f * (f * 6.0 - 15.0) + 10.0);
    float3 du = 30.0 * f * f * (f * (f - 2.0) + 1.0);
    // (the next whole number's product is one factor more)
    const uint3 factor = uint3(0x8da6b343u, 0xd8163841u, 0xcb1ab31fu);
    uint3 q = uint3(int3(cell)) * factor, r = q + factor;
    uint near = q.x ^ q.y, right = r.x ^ q.y, up = q.x ^ r.y, both = r.x ^ r.y;
    float a = corner(near ^ q.z), b = corner(right ^ q.z);
    float c = corner(up ^ q.z), d = corner(both ^ q.z);
    float e = corner(near ^ r.z), g = corner(right ^ r.z);
    float h = corner(up ^ r.z), k = corner(both ^ r.z);
    float4 low = float4(a, b - a, c - a, a - b - c + d);
    float4 high = float4(e, g - e, h - e, e - g - h + k) - low;
    float4 z = low + high * u.z;
    float value = z.x + z.y * u.x + z.z * u.y + z.w * u.x * u.y;
    float3 rise = float3(z.y + z.w * u.y, z.z + z.w * u.x,
        high.x + high.y * u.x + high.z * u.y + high.w * u.x * u.y) * du;
    return 0.5 * value + 0.3 * dot(rise, float3(0.45, 0.3, 0.84));
}

// How much brighter or darker the surface is here, for what is too small to be
// in its texture: each size of grain counts where a texel is larger than it,
// and as long as it is larger than a pixel
float grainOf(float3 place, float2 st) {
    float3 dx = ddx(place), dy = ddy(place);
    float pixel = sqrt(max(dot(dx, dx), dot(dy, dy)));
    // (GetDimensions of a Sampler2D doesn't compile to DXIL)
    float2 size = float2(fs.detailSize >> 16, fs.detailSize & 0xffffu);
    float2 tx = ddx(st) * size, ty = ddy(st) * size;
    float texels = sqrt(max(dot(tx, tx), dot(ty, ty)));   // in a pixel
    float texel = pixel / max(texels, 0.000001);
    float sum = 0.0;
    float wide = 1.6;
    for (int n = 0; n < 4; n++) {
        float seen = saturate(wide / max(pixel, 0.000001) * 0.5 - 1.0);
        float lacking = saturate(2.0 * texel / wide - 0.5);
        if (seen * lacking > 0.0)
            sum += seen * lacking * grain(place / wide + float(n) * 17.3);
        wide *= 0.45;
    }
    return sum;
}

// `cuts` is 1 for what can have parts cut out: a mirror's plane, the alpha test
float4 shade<let cuts : int>(VSOut i) {
    if (cuts != 0) {
        if (i.clip < 0.0)
            discard;
    }

    float4 c = tex0.Sample(i.st0) * i.color;
    if (fs.detail > 0.0)
        c.rgb *= max(1.0 + fs.detail * grainOf(i.local, i.st0), 0.0);
    if (fs.mode.w != 0) {
        // the colour holds the normal
        float3 to = fs.light.xyz - i.local;
        float3 normal = i.color.xyz * 2.0 - 1.0;
        float d2 = dot(to, to);
        float length2 = dot(normal, normal);
        float height = dot(normal, to) / sqrt(max(length2, 0.25));
        // some of it along the surface, and not dark at once behind it: the
        // flash of a gun is often a little inside the wall it's held against
        float facing = 0.6 + 0.4 * saturate(abs(height) / sqrt(max(d2, 0.000001)));
        if (fs.mode.w == 1)
            facing *= saturate(1.0 + height / 32.0);
        if (length2 < 0.25)
            facing = 0.8;   // the ground of some maps comes without normals
        float near = saturate(1.0 - d2 * fs.light.w * fs.light.w);
        float3 light = fs.lightColor.rgb * (near * near * facing);
        if (fs.lightColor.w < 1.0)
            light = pow(1.0 + light, fs.lightColor.w) - 1.0;
        return float4(light, 0.0);
    }

    int env = fs.mode.x;
    if (env != 0) {
        float4 t = tex1.Sample(i.st1);
        if (fs.detail < 0.0)
            t.rgb *= max(1.0 - fs.detail * grainOf(i.local, i.st1), 0.0);
        if (env == 1)
            c *= t;
        else if (env == 2)
            c = float4(c.rgb + t.rgb, c.a * t.a);
        else if (env == 3)
            c = t;
        else
            c.rgb = lerp(c.rgb, t.rgb, t.a);
    }

    if (cuts == 0) return c;
    int at = fs.mode.y;
    if (fs.mode.z != 0 && (at == 2 || at == 3)) {
        // the samples of the pixel that are covered: the edge at 0.5 becomes
        // a pixel wide instead of a step (for fences, grates and leaves)
        float a = (c.a - 0.5) / max(fwidth(c.a), 0.0001) + 0.5;
        c.a = saturate(at == 3 ? a : 1.0 - a);
        if (c.a <= 0.0)
            discard;
        return c;
    }
    if ((at == 1 && c.a <= 0.0) || (at == 2 && c.a >= 0.5) || (at == 3 && c.a < 0.5))
        discard;

    return c;
}

[shader("fragment")]
float4 fsMain(VSOut i) : SV_Target { return shade<1>(i); }

// Where nothing is cut out: a shader that could discard a pixel has the GPU
// settle the depth after it instead of before, which costs with many samples a
// pixel
[shader("fragment")]
float4 fsSolid(VSOut i) : SV_Target { return shade<0>(i); }

// What most is drawn with: one texture, or two multiplied (the second is white
// for one), and nothing else.  Much less for a slow graphics card than the
// above, which only finds out pixel by pixel that it has nothing to do
[shader("fragment")]
float4 fsPlain(VSOut i) : SV_Target { return tex0.Sample(i.st0) * i.color * tex1.Sample(i.st1); }

// r_fastGamma: what is drawn has r_gamma in it, instead of the finished picture.
// A power of a product is the product of the powers: so this is exact for what
// is opaque or multiplied
[shader("fragment")]
float4 fsPlainGamma(VSOut i) : SV_Target {
    float4 c = tex0.Sample(i.st0) * i.color * tex1.Sample(i.st1);
    return float4(pow(c.rgb, fs.soft.x), c.a);
}

// The same for the rest.  With what is there already, d, to the power of e as
// well, the result should be that of the blending without, to the power of e
[shader("fragment")]
float4 fsGamma(VSOut i) : SV_Target {
    float4 c = saturate(shade<1>(i));
    float e = fs.soft.x;
    switch (int(fs.soft.y)) {
    case 1:     // 2 d c
        c.rgb = pow(2.0 * c.rgb, e) * 0.5;
        break;
    case 2:     // d (1 + c)
        c.rgb = pow(1.0 + c.rgb, e) - 1.0;
        break;
    case 3:     // d (1 - c)
        c.rgb = 1.0 - pow(1.0 - c.rgb, e);
        break;
    case 4: {   // d (1 - a) + c a: right for black on anything and for white on
                // black, and near it for what is between
        float light = (c.r + c.g + c.b) / 3.0;
        c.rgb = pow(c.rgb, e);
        c.a = lerp(1.0 - pow(1.0 - c.a, e), pow(c.a, e), light);
        break;
    }
    case 5:     // d + c a: right where d is this, so a little dark on black
                // and a little bright on what is brighter
        c.rgb = pow(c.rgb * c.a + 0.15, e) - pow(0.15, e);
        c.a = 1.0;
        break;
    case 6:     // d + c
        c.rgb = pow(c.rgb + 0.15, e) - pow(0.15, e);
        break;
    default:
        c.rgb = pow(c.rgb, e);
    }
    return c;
}

// r_softSmoke: the depth of the map, 0 to 1 as in the depth buffer
[[vk::binding(2, 2)]] Sampler2D depths : register(t2, space2) : register(s2, space2);

float distanceOf(float z) { return fs.soft.z / (2.0 * z - 1.0 + fs.soft.y); }

// Smoke and the like, which fades where it comes close to the map
[shader("fragment")]
float4 fsSoft(VSOut i) : SV_Target {
    float4 c = shade<1>(i);
    float z = depths.SampleLevel(i.pos.xy * fs.texel, 0).r;
    // (the depths have one sample a pixel: at an edge of the map what is drawn
    // can be a little behind what they say, or far behind and in the open)
    float near = saturate(abs(distanceOf(z) - distanceOf(i.pos.z)) / fs.soft.x);
    if (1.0 <= z) near = 1.0;   // the sky, or not the map: a player
    near = near * near * (3.0 - 2.0 * near);
    if (fs.soft.w == 1.0)
        c.a *= near;
    else if (fs.soft.w == 2.0)
        c *= near;
    else
        c = lerp(float4(1.0), c, near);
    return c;
}
