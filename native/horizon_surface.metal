// Horizon geometry/resource adapter. Surface lighting and water call the original MSL.
struct HzSurfaceIn {
    float4 clip [[position]];
    float2 uv [[user(loc0)]];
    uint layer [[user(loc1), flat]];
    float4 tint [[user(loc2)]];
    float2 light [[user(loc3)]];
    float3 lightmap [[user(loc4)]];
    float3 position [[user(loc5)]];
    float spherical [[user(loc6)]];
    float cylindrical [[user(loc7)]];
    uint look [[user(loc8), flat]];
    uint lookTint [[user(loc9), flat]];
    uint fade [[user(loc10), flat]];
    float3 base [[user(loc12)]];
    float displaced [[user(loc13)]];
    float3 normal [[user(loc14), flat]];
};

struct HzCloudSurface {
    float4 u, v, layer, lighting, water, waterTint, waterArt, foamFog;
    float4x4 viewProjNoJitter;
};

// Texture/buffer slots are the per-fragment allocations of group 0 then group 3.
// Flat-draw group 1 is vertex-only, so both terrain layouts have the same fragment ABI.
#define HZ_SURFACE_ARGS \
    constant HorizonFrame &frame [[buffer(1)]], \
    texture2d_array<float> a0 [[texture(0)]], texture2d_array<float> a1 [[texture(2)]], \
    texture2d_array<float> a2 [[texture(3)]], texture2d_array<float> a3 [[texture(4)]], \
    texture2d_array<float> a4 [[texture(5)]], texture2d_array<float> a5 [[texture(6)]], \
    texture2d_array<float> a6 [[texture(7)]], texture2d_array<float> a7 [[texture(8)]], \
    sampler atlasSampler [[sampler(0)]], depth2d<float> shadow [[texture(11)]], \
    sampler compare [[sampler(3)]], depth2d<float> depth [[texture(12)]], \
    texture2d<half> scene [[texture(16)]], texture2d<half> lut [[texture(19)]], \
    texture2d<float> depthPyramid [[texture(20)]], texture2d<half> waves [[texture(21)]], \
    texture2d<half> detail [[texture(22)]], depth2d<float> nearMap [[texture(23)]], \
    constant HorizonFrame &nearFrame [[buffer(3)]], \
    texture2d<half> cloudShadow [[texture(24)]], texture2d<half> cloudDome [[texture(25)]], \
    constant HzCloudSurface &cloud [[buffer(4)]], texture2d<half> cloudScreen [[texture(26)]], \
    texture2d<half> panorama [[texture(27)]], texture2d<half> waterHistory [[texture(28)]], \
    texture2d<half, access::write> waterHistoryOut [[texture(29)]], texture2d<half> previousWorld [[texture(30)]], \
    constant WaterReflectionParams &waterEffects [[buffer(5)]]
#define HZ_SURFACE_PASS frame, a0, a1, a2, a3, a4, a5, a6, a7, atlasSampler, shadow, compare, depth, scene, lut, depthPyramid, waves, detail, nearMap, nearFrame, cloudShadow, cloudDome, cloud, cloudScreen, panorama, waterHistory, waterHistoryOut, previousWorld, waterEffects

static ShadeFrame hzFrame(constant HorizonFrame &h) {
    ShadeFrame f = {};
    float4x4 flip(1.0); flip[1][1] = -1.0;
    f.view = h.view; f.proj = flip * h.projection;
    f.viewProj = f.proj * h.view;
    float4x4 rebase(1.0);
    rebase[3].xyz = float3(h.camera_motion);
    f.prevViewProj = flip * h.previous_view_projection * rebase;
    f.jitter = float4(h.jitter.x, -h.jitter.y, h.previous_jitter.x, -h.previous_jitter.y);
    f.invViewProj = h.view_inverse * h.projection_inverse * flip;
    f.cameraBlock = float4(floor(float3(h.camera_position)), 1.0);
    f.cameraFract = float4(fract(float3(h.camera_position)), h.camera_position.y - 63.0);
    f.sunDirWorld = float4(float3(h.sun_direction), h.mods[0].w);
    // In the Overworld the ambient ground's fourth lane holds the visible moon phase.
    f.moonDirWorld = float4(float3(h.moon_direction), h.dimension == 0 ? h.mods[3].w : 1.0);
    f.lightDirWorld = float4(h.mods[0].xyz, float(h.mods[0].w > -0.06));
    f.sunColor = h.mods[1]; f.ambientSky = h.mods[2]; f.ambientGround = h.mods[3];
    f.ambientToward = h.mods[4]; f.ambientAway = h.mods[5];
    f.ambientBlock = float4(1.0, 0.77, 0.51, 0.0025 + 0.02 * h.brightness + 0.25 * h.night_vision);
    f.fogColor = float4(pow(max(float3(h.fog_color), 0.0), float3(1.0 / 2.2)), float(h.eye_in != 0u || h.dimension != 0 || h.blindness > 0.0));
    f.fogRange = float4(h.mods[1].w, h.mods[2].w, h.mods[6].zw);
    f.fogSky = float4(0.0, 0.0, 0.0008 * 0.02 * (1.0 + 8.0 * h.rain), min(0.5 + 0.4 * h.rain, 1.0));
    f.skyColor = float4(pow(max(float3(h.sky_color), 0.0), float3(1.0 / 2.2)), 1.0 - h.rain);
    f.screen = float4(h.resolution, 1.0 / h.resolution);
    f.time = float4(h.day_time, h.time, 1.0, 0.0);
    f.weather = float4(h.rain, h.thunder, h.night_vision, 0.0);
    f.atmosphere = float4(20.0, 0.2, 0.75 + 3.25 * h.rain, 3.4);
    f.flags = int4(h.dimension == -1 ? 1 : h.dimension == 1 ? 2 : 0, h.eye_in, h.has_shadow, 0);
    f.flags2 = int4(h.frame_index, h.eye_in == 1u, 0, int(h.eye_light.y * 15.0));
    f.sunPath = float4(0.5, 0.8660254, 0.0, h.mods[7].x);
    return f;
}

static ShadeLook hzLook(constant HorizonFrame &h) {
    ShadeLook l = {};
    float4x4 flip(1.0); flip[1][1] = -1.0;
    l.viewProjNoJitter = l.prevViewProjNoJitter = flip * h.projection * h.view;
    l.tier.y = SHADE_FEATURE_LIGHT_V2 | SHADE_FEATURE_HAZE;
    l.ambientArt = float4(1.0, 1.0, 1.0, 0.06 * (1.0 - 0.7 * h.rain));
    l.bounce = float4(0.62, 0.56, 0.44, 0.0);
    // ShadeLook.emissiveLook defaults for lava and the outdoor plant response.
    l.lookEm.x = float(1 | (100 << 2) | (100 << 12) | (4 << 20));
    l.user0.w = 1.0;
    l.grade0.w = 1.0; l.user0.z = 1.0;
    l.fogR = float4(float3(0.000088, 0.000192, 0.0004) * (0.12 * (1.0 + h.rain)), 48.0);
    l.fogM = float4(h.mods[7].y, 10.0 * (1.0 + 2.0 * h.rain), 67.0, 0.9 - 0.3 * h.rain);
    float2 renderFog = h.mods[6].zw;
    float border = renderFog.x < renderFog.y && renderFog.y < 1e5 ? max(renderFog.y - 8.0, 16.0) : 0.0;
    // The ordinary Fog toggle sends billion-block sentinels. Metal still
    // conceals the streaming boundary, including active distant terrain.
    if (h.dimension == 0 && h.eye_in == 0u && renderFog.y >= 1e5 && h.render_distance > 16.0)
        border = h.render_distance - 8.0;
    l.fogMisc = float4(79.0, 0.72, border, h.mods[7].z);
    l.eye = float4(0.0148, 0.5, 1.0, h.eye_light.y);
    l.clock2 = float4(h.time, smoothstep(2.0 / 15.0, 10.0 / 15.0, h.eye_light_smooth.y), 1.0, 1.0);
    l.waterShadow.w = 1.0; l.user1 = float4(1.0); l.user2.x = 1.0; l.bloom.w = 1.0;
    if (h.dimension == 0) {
        l.user2.w = h.mods[4].w;
        l.user2.z = h.mods[5].w;
    }
    return l;
}

static float hzShadowTent(depth2d<float> map, sampler compare, float2 uv, float z, float2 step) {
    return (map.sample_compare(compare, uv - step, z)
        + map.sample_compare(compare, uv + float2(step.x, -step.y), z)
        + map.sample_compare(compare, uv + float2(-step.x, step.y), z)
        + map.sample_compare(compare, uv + step, z)) * 0.25;
}

static float hzShadow(float3 p, float3 n, float2 pixel, float fallback, constant HorizonFrame &f,
                      depth2d<float> map, sampler compare, bool nearCascade, bool foliage) {
    if (!f.has_shadow) return fallback;
    float grazing = 1.0 - abs(dot(n, f.mods[0].xyz));
    float texelWorld = 2.0 * f.shadow_distance / f.shadow_resolution;
    float4 c = f.shadow_view_proj * float4(p + n * texelWorld * (0.12 + 0.7 * grazing), 1.0);
    // Caster bounds are square in light space. Distortion magnifies the
    // centre and compresses the corners, so fade before that warp.
    float edge = max(abs(c.x), abs(c.y));
    c.xy /= length(c.xy) * f.shadow_distortion + 1.0 - f.shadow_distortion;
    float2 uv = c.xy * float2(0.5, -0.5) + 0.5;
    if (edge >= 0.996 || c.z <= 0.0 || c.z >= 1.0) return fallback;
    float depthScale = length(float3(f.shadow_view_proj[0].z,
        f.shadow_view_proj[1].z, f.shadow_view_proj[2].z));
    // Bias in blocks. A fixed depth offset detaches feet and thin roofs
    // as the shadow volume grows. Both maps share the same depth span.
    float bias = min(texelWorld, 0.125) * (0.25 + 0.5 * grazing);
    float z = c.z - bias * depthScale;
    float2 texel = 1.0 / float2(map.get_width(), map.get_height());
    float fade = smoothstep(0.85, 0.996, edge);
    float distance = length(p);
    if (!nearCascade || f.mods[7].w <= 0.0 || distance >= SHADE_PCSS_FAR) {
        float tent = hzShadowTent(map, compare, uv, z, texel * (nearCascade ? 0.75 : 0.5));
        return mix(tent, fallback, fade);
    }

    // Original near-cascade PCSS, adapted to Horizon's forward-Z depth maps.
    float tanSun = tan(0.017453293 * clamp(f.mods[7].w, 0.25, 4.0) * 1.6)
        * (foliage ? 1.5 : 1.0);
    float search = clamp(tanSun * 16.0 / texelWorld, 1.5, 6.0);
    float phase = shadeNoise(pixel, 0) * 6.2831853;
    float cs = cos(phase), sn = sin(phase);
    float2x2 rotation(cs, sn, -sn, cs);
    constexpr sampler point(filter::nearest, address::clamp_to_edge);
    float2 offset = rotation * float2(0.7, 0.25) * search * texel;
    float4 d0 = map.gather(point, uv + offset), d1 = map.gather(point, uv - offset);
    float4 b0 = select(float4(0.0), float4(1.0), d0 < z);
    float4 b1 = select(float4(0.0), float4(1.0), d1 < z);
    float count = dot(b0 + b1, float4(1.0));
    float light = 0.0;
    if (count > 0.0) {
        float depthSpan = 1.0 / max(depthScale, 1e-6);
        float blocker = (dot(d0, b0) + dot(d1, b1)) / count;
        // A tenth of a block of minimum penumbra softens the cut-out silhouettes of grass and flowers.
        float minWidth = min(0.1 / texelWorld, search);
        float width = clamp((z - blocker) * depthSpan * tanSun / texelWorld, max(0.6, minWidth), search);
        for (int i = 0; i < SHADE_PCSS_TAPS; ++i) {
            light += map.sample_compare(compare, uv + rotation * SHADE_VOGEL8[i] * width * texel, z);
        }
        light = saturate((light / SHADE_PCSS_TAPS - 0.5) * clamp(2.0 / width, 1.0, 3.0) + 0.5);
    } else {
        light = map.sample_compare(compare, uv, z);
    }
    if (distance > SHADE_PCSS_FAR - 6.0) {
        float tent = hzShadowTent(map, compare, uv, z, texel * 0.75);
        light = mix(light, tent, smoothstep(SHADE_PCSS_FAR - 6.0, SHADE_PCSS_FAR, distance));
    }
    return mix(light, fallback, fade);
}

// The host clamps individual sprites. Across a tiled face that would extend
// the last texel into every anisotropic tap beyond the wrap. Match the far
// terrain mip footprint and filter across both sides of the repeating tile.
static float4 hzSprite(texture2d_array<float> atlas, sampler host, float2 uv,
                       uint index, float2 dx, float2 dy, bool tiled, float2 size) {
    if (!tiled) return atlas.sample(host, uv, index, gradient2d(dx, dy));
    constexpr sampler tile(address::repeat, filter::linear, mip_filter::linear);
    float2 x = dx * size, y = dy * size;
    // At one texel per pixel the finest alternating pattern can invert
    // between adjacent frames. Reach the first filtered mip here. Taper
    // back to the ordinary LOD by four texels and preserve magnification.
    // Use the major axis of the projected pixel. The longer screen
    // derivative alone underestimates an oblique slope by up to sqrt(2).
    float xx = dot(x, x), yy = dot(y, y), xy = dot(x, y);
    float footprint2 = 0.5 * (xx + yy + length(float2(xx - yy, 2.0 * xy)));
    float lod = 0.5 * log2(max(1.0, footprint2));
    lod += smoothstep(0.25, 1.0, footprint2) * (1.0 - smoothstep(0.0, 2.0, lod));
    return atlas.sample(tile, uv, index, level(lod));
}

template<bool translucent, bool opaque>
static float4 hzSurface(HzSurfaceIn in, HZ_SURFACE_ARGS) {
    uint layer = in.layer & 0x7fffu;
    uint index = layer % HZ_SPRITE_SPLIT;
    bool mergedWater = (in.look & 65536u) != 0u;
    float2 continuousUV = mergedWater ? in.uv * 1024.0 : in.uv;
    float2 dx = dfdx(continuousUV), dy = dfdy(continuousUV);
    // The writable reflection history can defer hardware depth rejection.
    // Opaque depth is a same-size reversed-Z copy taken just before this draw.
    if (translucent && (in.look & 8u) != 0u &&
        all(uint2(depth.get_width(), depth.get_height()) == uint2(frame.resolution)) &&
        in.clip.z < depth.read(uint2(in.clip.xy))) discard_fragment();
    // Packed far faces express UVs in whole blocks. Keep derivatives
    // continuous for mip selection while repeating the sprite.
    bool farFace = (in.look & 128u) != 0u;
    float2 uv = farFace || mergedWater ? fract(continuousUV) : continuousUV;
    // Match terrain.wgsl's sample_nearest when a sprite texel spans several
    // screen pixels. Leave a one-pixel transition across each texel boundary.
    // Original gradients below still select the mip and anisotropy footprint.
    float2 spriteSize = float2(a0.get_width(), a0.get_height());
    float2 footprint = clamp(sqrt(dx * dx + dy * dy) * spriteSize, 1e-5f, 1.0f);
    float2 coord = uv * spriteSize;
    float2 boundary = floor(coord + 0.5f);
    uv = (boundary + clamp((coord - boundary) / footprint, -0.5f, 0.5f)) / spriteSize;
    float4 texel;
    switch (layer / HZ_SPRITE_SPLIT) {
        case 0: texel = hzSprite(a0, atlasSampler, uv, index, dx, dy, farFace, spriteSize); break;
        case 1: texel = hzSprite(a1, atlasSampler, uv, index, dx, dy, farFace, spriteSize); break;
        case 2: texel = hzSprite(a2, atlasSampler, uv, index, dx, dy, farFace, spriteSize); break;
        case 3: texel = hzSprite(a3, atlasSampler, uv, index, dx, dy, farFace, spriteSize); break;
        case 4: texel = hzSprite(a4, atlasSampler, uv, index, dx, dy, farFace, spriteSize); break;
        case 5: texel = hzSprite(a5, atlasSampler, uv, index, dx, dy, farFace, spriteSize); break;
        case 6: texel = hzSprite(a6, atlasSampler, uv, index, dx, dy, farFace, spriteSize); break;
        default: texel = hzSprite(a7, atlasSampler, uv, index, dx, dy, farFace, spriteSize); break;
    }
    float alpha = texel.a;
    bool fluid = (in.look & 8u) != 0u;
    bool falling = (in.look & 32768u) != 0u;
    float emission = float((in.look >> 8u) & 15u) / 15.0;
    if ((!opaque && !translucent && alpha < 0.5 && (in.layer & 0x8000u) == 0u) || (translucent && alpha < 0.01)) discard_fragment();
    float3 p = in.position;
    float3 dp = dfdx(p), dq = dfdy(p);
    float3 n = cross(dp, dq);
    n *= rsqrt(max(dot(n, n), 1e-30));
    // Small, distant triangles lose precision when differentiating two
    // large positions. Their encoded axis is exact (Down/Up, N/S, W/E).
    if (farFace && (in.look & 112u) != 0u) {
        uint axis = (in.look & 7u) >> 1u;
        n = axis == 0 ? float3(0,1,0) : (axis == 1 ? float3(0,0,1) : float3(1,0,0));
    }
    if (dot(n, p) > 0.0) n = -n;
    uint tags = hzTags(layer);
    ShadeFrame sf = hzFrame(frame);
    ShadeLook sl = hzLook(frame);
    const bool clearWater = frame.dimension == 0 && frame.eye_in == 1u && frame.mods[7].z < 0.0;
    const bool dimensionLit = hzDimensionFrame(frame, sf, sl);
    if (clearWater) {
        // Keep the submerged interface for refraction, but do not filter
        // direct and ambient light a second time at the eye.
        sf.flags2.y = 0;
        sl.fogMisc.w = 0.0;
    }
    if (frame.dimension == 0) {
        sl.fogR.xyz *= cloud.lighting.w;
        sl.cloudShadowVP = float4x4(
            float4(cloud.u.x, cloud.v.x, 0.0, 0.0),
            float4(cloud.u.y, cloud.v.y, 0.0, 0.0),
            float4(cloud.u.z, cloud.v.z, 0.0, 0.0),
            float4(cloud.u.w, cloud.v.w, 0.0, 1.0)
        );
        sl.clouds0 = float4(cloud.layer.xyz, float(cloud.layer.z > 0.0 || cloud.layer.w > 0.0));
        sl.clouds1.x = cloud.layer.w;
        if (cloud.layer.w > 0.5) sl.viewProjNoJitter = cloud.viewProjNoJitter;
    }
    // The vertex colour contains vanilla's directional shade. Java turns it
    // off for terrain lit by Metal. Take the separate tint and AO when present.
    half3 tint = half3(in.tint.rgb);
    if (((in.look >> 4u) & 7u) != 0u && frame.dimension == 0) {
        uint packed = in.lookTint;
        tint = half3(packed & 255u, (packed >> 8u) & 255u, (packed >> 16u) & 255u)
            * half(in.tint.a / 255.0);
    }
    half3 biome = tint;
    half chroma = max(max(tint.r, tint.g), tint.b) - min(min(tint.r, tint.g), tint.b);
    if (chroma > half(0.06))
        biome = mix(half3(shadeLumaH(tint)), tint, half(0.78));
    float3 albedo = float3(shadeToLinear(half3(texel.rgb) * biome));
    float fallback = frame.dimension == 1 ? 1.0 : smoothstep(13.0 / 15.0, 1.0, in.light.y);
    // Below open sky the full caster list can contain a roof missing
    // from the near pass. Respect that blocker just as block entities do.
    float4 nearClip = nearFrame.shadow_view_proj * float4(p, 1.0);
    float nearEdge = max(abs(nearClip.x), abs(nearClip.y));
    bool foliage = (tags & 6u) != 0u;
    bool thin = max(max(abs(n.x), abs(n.y)), abs(n.z)) < 0.9;
    // Opaque surfaces below the direct-light gate or facing away have
    // no shadow-dependent light. Water still uses visibility for reflections.
    bool receivesSun = in.light.y > 10.0 / 15.0 &&
        (thin || foliage || dot(n, sf.lightDirWorld.xyz) > 0.0);
    float visibility = 0.0;
    if (frame.dimension != 0 || receivesSun || (fluid && in.light.y > 0.3)) {
        // Interpolated sky can fluctuate just below 1.0 on a sunlit
        // slope. Ease in the roof check over the last light level.
        float shelter = frame.dimension == 0 && !foliage
            ? 1.0 - smoothstep(14.0 / 15.0, 1.0, in.light.y) : 0.0;
        if (shelter > 0.0 || !nearFrame.has_shadow || nearEdge > 0.84 || nearClip.z <= 0.001 || nearClip.z >= 0.999)
            fallback = hzShadow(p, n, in.clip.xy, fallback, frame, shadow, compare, false, foliage);
        visibility = hzShadow(p, n, in.clip.xy, fallback, nearFrame, nearMap, compare, true, foliage);
        visibility = mix(visibility, min(visibility, fallback), shelter);
    }
    if (frame.dimension == 0 && in.light.y > 0.3 && visibility > 0.0)
        visibility *= shadeCloudShadow(p, sl, cloudShadow);
    float3 radiance;
    if ((tags & 8u) != 0u && frame.eye_in < 2u) {
        float3 glow = shadeLavaGlow(texel.rgb, shadeWaterXZ(p.xz, sf),
            1.0 - smoothstep(48.0, 96.0, length(p)), frame.dimension < 0, sl);
        radiance = shadeLavaSurface(texel.rgb, p + float3(frame.camera_position), frame.mods[7].x, glow);
    } else if (dimensionLit) {
        radiance = shadeLitDims(half3(albedo), half3(n), half(in.light.x),
            half(visibility), thin, foliage, p, sf, sl);
        radiance += albedo * (3.0 * emission * smoothstep(0.10, 0.8, max(max(albedo.r, albedo.g), albedo.b)));
    } else if (frame.dimension != 0 || frame.eye_in >= 2u) {
        radiance = albedo * pow(max(in.lightmap, 0.0), float3(2.2));
    } else if (translucent && fluid && all(uint2(scene.get_width(), scene.get_height()) == uint2(frame.resolution))) {
        ShadeWaterParams wp = {};
        wp.state = float4(1.0, 0.0, frame.wetness, 1.0);
        wp.tune = cloud.water;
        wp.swell2 = float4(-1.0, 0.0, SHADE_WATER_CALM, SHADE_WATER_RIPPLE);
        if (wp.tune.z <= 0.0) wp.tune.y = 0.0;
        sl.vl = cloud.waterTint;
        sl.grade0.w = cloud.waterArt.x;
        sl.user1.zw = cloud.waterArt.yz;
        sl.user2.x = cloud.waterArt.w;
        sl.bloom.w = cloud.foamFog.x;
        sl.waterShadow.w = cloud.foamFog.y;
        ShadeWaterIn w = {};
        w.p = p; w.nFace = n; w.footprint = max(length(dp), length(dq));
        w.flowDir = (tags & 1u) && n.y > 0.5 ? shadeWaterFlowDir(dp, dq, dx, dy) : float2(0.0);
        // ShadeWater.drift defaults. Bound UV derivative error on long-running currents.
        if (any(w.flowDir != 0.0)) {
            float tau = fract(shadeWaterTime(sf) / 8.0) * 8.0;
            float next = smoothstep(6.0, 8.0, tau);
            wp.drift = float4(tau * 1.40625, 11.25, normalize(float2(1.0 - next, next)));
        }
        w.pixel = in.clip.xy; w.depth = in.clip.z; w.tint = tint;
        w.sky = half(in.light.y); w.shadow = half(visibility);
        float cave = 1.0 - pow(saturate(in.light.y * 2.0), 2.0);
        w.cave = half4(smoothstep(0.3, 0.8, in.light.x) * sl.waterShadow.w, cave, cave * 0.5, sl.bloom.w);
        w.lit = hzLit2(half3(1.0), half3(0.0, 1.0, 0.0), half(in.light.y), half(in.light.x), half(visibility), false, false, sf, sl);
        w.dxz = float4(dp.xz, dq.xz); w.exposure = 1.0; w.prevExposure = 1.0;
        w.look = &sl;
        // Outside Snell's window an SSR miss reflects the dimly lit bed.
        // Biome fog is saturated blue even with the Clear preset selected.
        // Keep the direct sun out of this diffuse fallback at grazing angles.
        float3 waterAmbient = sf.ambientSky.rgb * float(w.sky);
        w.fog = clearWater ? min(w.lit, waterAmbient + 0.025) * cloud.waterTint.rgb * 0.18
                           : float3(frame.fog_color);
        if (n.y > 0.5 || (n.y < -0.5 && frame.eye_in == 1u)) {
            w.detail = shadeWaterDetailIn(w, sf, wp, detail);
        }
        w.falling = falling && abs(n.y) < 0.5;
        if (clearWater) sf.flags2.y = 1;
        radiance = shadeWaterSurface(w, sf, wp, lut, shadeWaterLinear, scene, depth, scene, waves, depthPyramid, cloudDome, cloudScreen,
            waterEffects, panorama, waterHistory, waterHistoryOut, previousWorld);
        if (w.falling && sl.bloom.w > 0.0) radiance = mix(radiance, w.lit * 0.55,
            shadeWaterFallFoam(p, n, w.footprint, sl.bloom.w, sf));
        alpha = 1.0;
    } else {
        radiance = hzLit2(half3(albedo), half3(n), half(in.light.y), half(in.light.x), half(visibility), thin, foliage, sf, sl, (tags & 2u) != 0u, -p, tint);
        radiance += albedo * (3.0 * emission * smoothstep(0.10, 0.8, max(max(albedo.r, albedo.g), albedo.b)));
    }
    float chunkFade = float(in.fade) / 65535.0 * saturate((in.spherical - 16.0) / 16.0);
    // Local air receives daylight only where the surface can see the sky.
    // A torchlit room and a garden can occupy the same frame.
    if (frame.dimension == 0 && frame.eye_in == 0u) {
        float openAir = smoothstep(0.0, 1.0, in.light.y);
        float exposed = smoothstep(14.0 / 15.0, 1.0, in.light.y);
        sl.clock2.y = min(sl.clock2.y, openAir);
        sl.clock2.w = openAir;
        sl.fogR.xyz *= openAir * (1.0 + exposed * frame.rain) / (1.0 + frame.rain);
        sl.fogM.x *= openAir * (1.0 + 4.0 * exposed * frame.rain) / (1.0 + 4.0 * frame.rain);
        sf.fogSky.zw = mix(float2(0.000016, 0.5), sf.fogSky.zw, exposed);
    }
    float fog = max(chunkFade, shadeVanillaFog(p, sf.fogRange.xy, sf.fogRange.zw));
    if (!dimensionLit && sf.fogColor.a < 0.5) {
        // Overworld surfaces and water share the atmosphere's edge transition.
        radiance = shadeFogAir2(radiance, p, fog, chunkFade, lut, shadeWaterLinear, sf, sl);
    } else if (clearWater && frame.blindness <= 0.0 && frame.darkness <= 0.0) {
        float opticalDepth = length(p) / max(cloud.waterArt.x, 0.25);
        float haze = max(chunkFade, smoothstep(0.0, 96.0, opticalDepth));
        float3 waterLight = cloud.waterTint.rgb * sf.ambientSky.rgb * frame.eye_light.y;
        radiance = mix(radiance, waterLight, haze);
    } else if (!dimensionLit) {
        radiance = mix(radiance, float3(frame.fog_color), fog);
    }
    radiance = clamp(radiance, 0.0, 60000.0);
    if (!HZ_LINEAR) radiance = pow(radiance, float3(1.0 / 2.2));
    return float4(radiance, translucent ? alpha : 1.0);
}

struct HzFarIn {
    float4 clip [[position]];
    float2 uv [[user(loc0)]];
    uint layerLight [[user(loc1), flat]];
    float3 position [[user(loc5)]];
    uint look [[user(loc8), flat]];
    uint tint [[user(loc9), flat]];
};
fragment float4 hz_surface_far(HzFarIn v [[stage_in]], HZ_SURFACE_ARGS) {
    HzSurfaceIn in = {};
    in.clip = v.clip;
    in.uv = v.uv;
    in.layer = v.layerLight & 65535u;
    in.look = v.look;
    in.tint = float4(float3(v.tint & 255u, (v.tint >> 8u) & 255u, (v.tint >> 16u) & 255u) / 255.0, 1.0);
    in.light = min(float2(v.layerLight >> 24u, (v.layerLight >> 16u) & 255u) / 240.0, 1.0);
    in.position = v.position;
    in.lookTint = v.tint;
    return hzSurface<false, true>(in, HZ_SURFACE_PASS);
}
struct HzOpaqueIn {
    float4 clip [[position]];
    float2 uv [[user(loc0)]];
    uint tags [[user(loc1), flat]];
    float4 tint [[user(loc2)]];
    float2 light [[user(loc3)]];
    float3 position [[user(loc5)]];
    uint lookTint [[user(loc9), flat]];
};
fragment float4 hz_surface_overworld(HzOpaqueIn v [[stage_in]], HZ_SURFACE_ARGS) {
    HzSurfaceIn in = {};
    in.clip = v.clip;
    in.uv = v.uv;
    in.layer = v.tags & 65535u;
    in.look = v.tags >> 16u;
    in.tint = v.tint;
    in.light = v.light;
    in.position = v.position;
    in.lookTint = v.lookTint;
    return hzSurface<false, true>(in, HZ_SURFACE_PASS);
}
fragment float4 hz_surface_opaque(HzSurfaceIn in [[stage_in]], HZ_SURFACE_ARGS) {
    return hzSurface<false, true>(in, HZ_SURFACE_PASS);
}
fragment float4 hz_surface_solid(HzSurfaceIn in [[stage_in]], HZ_SURFACE_ARGS) {
    return hzSurface<false, false>(in, HZ_SURFACE_PASS);
}
fragment float4 hz_surface_translucent(HzSurfaceIn in [[stage_in]], HZ_SURFACE_ARGS) {
    return hzSurface<true, false>(in, HZ_SURFACE_PASS);
}

vertex float4 hz_surface_quad(uint i [[vertex_id]]) {
    return float4(float2(float((i << 1u) & 2u), float(i & 2u)) * 2.0 - 1.0, 0.0, 1.0);
}
fragment half4 hz_water_waves(float4 pos [[position]], constant HorizonFrame &h [[buffer(0)]]) {
    ShadeFrame f = hzFrame(h);
    return shade_water_bake_fs(pos, f);
}
fragment half4 hz_water_detail(float4 pos [[position]], constant HorizonFrame &h [[buffer(0)]]) {
    ShadeFrame f = hzFrame(h);
    return shade_water_bake_detail_fs(pos, f);
}
fragment half4 hz_water_mip(float4 pos [[position]], texture2d<half> source [[texture(0)]]) {
    uint2 p = uint2(pos.xy) * 2u;
    uint2 end = uint2(source.get_width(), source.get_height()) - 1u;
    return (source.read(min(p, end)) + source.read(min(p + uint2(1, 0), end)) +
            source.read(min(p + uint2(0, 1), end)) + source.read(min(p + 1u, end))) * 0.25h;
}
