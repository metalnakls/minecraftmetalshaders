// Previous world and the directional reflection panorama. The panorama update comes from
// mcopt-shade water.metal dd32304 (Copyright 2026 mcopt-shade contributors, Apache-2.0).
static inline float2 hzPreviousRaster(constant HorizonFrame &f, float4 clip) {
    return (clip.xy / clip.w + f.previous_jitter) * float2(0.5, -0.5) + 0.5;
}

fragment half4 hz_water_capture(float4 pos [[position]], texture2d<float> scene [[texture(0)]],
                                depth2d<float> depth [[texture(1)]], constant HorizonFrame &f [[buffer(0)]]) {
    uint2 pixel = uint2(pos.xy);
    float z = depth.read(pixel);
    float w = z > 0.0 ? min(f.projection[3][2] / max(z + f.projection[2][2], 1e-7), 59900.0) : 65000.0;
    float3 c = max(scene.read(pixel).rgb, 0.0);
    if (!HZ_LINEAR) c = pow(c, float3(2.2));
    return half4(half3(min(c, 60000.0)), half(w));
}

fragment half4 hz_water_panorama(float4 pos [[position]], texture2d<half> was [[texture(0)]],
                                 texture2d<half> scene [[texture(1)]], constant HorizonFrame &f [[buffer(0)]],
                                 constant WaterReflectionParams &params [[buffer(1)]]) {
    constexpr sampler wrapU(filter::linear, s_address::repeat, t_address::clamp_to_edge);
    constexpr sampler lin(filter::linear, address::clamp_to_edge);
    constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
    float3 dir = shadePanoDir(pos.xy / float2(was.get_width(), was.get_height()));
    float4 o = 0.0;
    if (params.move.w < 0.5) {
        o = float4(was.read(uint2(pos.xy)));
        float move2 = dot(params.move.xyz, params.move.xyz);
        if (o.a > 0.5 && o.a < 50000.0 && move2 > 1e-8) {
            if (sqrt(move2) > 0.15 * o.a) {
                o = 0.0;
            } else {
                float3 q = dir * o.a + params.move.xyz;
                float4 w = float4(was.sample(wrapU, shadePanoUv(normalize(q)), level(0.0)));
                o = w.a > 0.5 && w.a < 50000.0 && abs(w.a - o.a) < 0.25 * max(o.a, w.a) + 2.0
                    ? float4(w.rgb, max(w.a - dot(params.move.xyz, dir), 0.6)) : float4(0.0);
            }
        }
    }
    float4 c = f.previous_view_projection * float4(dir, 0.0);
    if (params.tuning.y > 0.5 && c.w > 1e-4) {
        float2 uv = hzPreviousRaster(f, c);
        if (min(min(uv.x, 1.0 - uv.x), min(uv.y, 1.0 - uv.y)) > 0.004) {
            float pd = float(scene.sample(nearest, uv).a);
            float dist = pd > 60000.0 ? 60000.0 : clamp(pd / c.w, 0.6, 49900.0);
            float2 dx = float2(1.25 / float(scene.get_width()), 0.0);
            float3 rgb = float3(scene.sample(lin, uv - dx).rgb) + float3(scene.sample(lin, uv + dx).rgb);
            float3 now = min(rgb * (0.5 * SHADE_PANO_SCALE), 60000.0);
            float k = o.a > 0.5 && (o.a > 50000.0) == (dist > 50000.0) ? params.tuning.x : 1.0;
            o = float4(mix(o.rgb, now, k), dist);
        }
    }
    return half4(o);
}
