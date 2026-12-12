// Horizon bindings and cloud lighting setup. Scattering and cloud passes come from mcopt.
// The four sky rings, surface fill and above-sea transmittance follow ShadeSky.compute
// and CloudParams.pack (mcopt-shade contributors, Apache-2.0).
kernel void hz_cloud_light(constant ShadeFrame &f [[buffer(16)]],
                           device CloudParams &c [[buffer(0)]]) {
    float sunY = f.sunDirWorld.y;
    bool sunLit = c.light.w > 0.5;
    if (sunLit) {
        float mid = mix(c.layer.x, c.layer.y, 0.4);
        float r = SHADE_R_GROUND + SHADE_ALTITUDE + max(mid - 63.0, 0.0) * 0.004;
        float mu = max(sunY, 0.01);
        float rColumn = shadeColumn(r, mu, SHADE_H_R);
        float mColumn = shadeColumn(r, mu, SHADE_H_M);
        float3 t = exp(-(SHADE_BETA_R + SHADE_BETA_O) * rColumn -
                       SHADE_BETA_M_EXT * f.atmosphere.z * mColumn);
        c.light.xyz = t * f.atmosphere.x * smoothstep(-0.1, 0.0, sunY) *
                      (1.0 - 0.55 * f.weather.x) * (1.0 - 0.5 * f.weather.y);
    } else {
        c.light.xyz = f.sunColor.rgb * 6.2831853;
    }
    constexpr float bounds[] = {0.0, 0.35, 0.8, 1.2, 1.5707963};
    constexpr int samples[] = {8, 8, 6, 1};
    float3 up = 0.0;
    for (int band = 0; band < 4; ++band) {
        float mid = (bounds[band] + bounds[band + 1]) * 0.5;
        float cy = sin(mid);
        float ch = cos(mid);
        int n = samples[band];
        float weight = 6.2831853 * (sin(bounds[band + 1]) - sin(bounds[band])) * cy / float(n);
        for (int i = 0; i < n; ++i) {
            float a = (float(i) + 0.5) * 6.2831853 / float(n);
            float3 t;
            up += shadeSkyRadiance(float3(ch * cos(a), cy, ch * sin(a)), f, t, true) * weight;
        }
    }
    float3 sky = up * (4.0 / (3.4 * 3.14159265));
    float3 ground = float3(0.090, 0.084, 0.072) *
                    (f.sunColor.xyz * max(f.lightDirWorld.y, 0.0) +
                     up / (3.4 * 3.14159265)) * 1.2 + sky * 0.3;
    float day = f.lightDirWorld.w > 0.5 ? smoothstep(0.20, 0.70, sunY) : 0.0;
    float sunset = smoothstep(-0.07, 0.0, sunY) * (1.0 - smoothstep(0.32, 0.50, sunY)) *
                   (1.0 - f.weather.x);
    float neutral = mix(0.3, 0.8, day) + 0.35 * sunset * (1.0 - day);
    float fill = sunLit ? mix(0.65, 1.0, smoothstep(0.04, 0.35, sunY)) : 1.0;
    c.ambTop.xyz = mix(sky, float3(shadeLuma(sky)), neutral) * fill;
    c.ambBottom.xyz = mix(ground, float3(shadeLuma(ground)), neutral);
}

struct HzCloudComposite {
    float4x4 invViewProj;
    float4x4 viewProjNoJitter;
    float4 viewport; // live width/height reciprocals, exposure, linear-output flag
};

// mcopt cloud_over's stable distance test, with sky compositing in the same pass.
static inline float4 hzCloudSample(CloudVsOut in, constant HzCloudComposite &p,
                                  depth2d<float> depth, texture2d<half> hist,
                                  texture2d<ushort> hdata) {
    float d = depth.read(uint2(in.position.xy));
    float2 ndc = in.position.xy * p.viewport.xy * 2.0 - 1.0;
    float4 w = p.invViewProj * float4(ndc, d > 0.0 ? d : 0.5, 1.0);
    float3 v = w.xyz / w.w - shadeEye(p.invViewProj);
    float dist = length(v);
    float4 cp = p.viewProjNoJitter * float4(v, 0.0);
    if (cp.w <= 1e-6) discard_fragment();
    float2 uv = cp.xy / cp.w * 0.5 + 0.5;
    float k = 1.0;
    if (d > 0.0) {
        constexpr sampler gatherS(filter::nearest, address::clamp_to_edge);
        uint4 q = uint4(hdata.gather(gatherS, uv)) & 0xfffu;
        float2 fh = fract(uv * float2(hdata.get_width(), hdata.get_height()) - 0.5);
        float4 wq = float4((1.0 - fh.x) * fh.y, fh.x * fh.y,
                            fh.x * (1.0 - fh.y), (1.0 - fh.x) * (1.0 - fh.y));
        wq = select(float4(0.0), wq, q != CLOUD_DIST_NONE);
        float wsum = dot(wq, float4(1.0));
        if (wsum <= 1e-4) discard_fragment();
        float cd = dot(wq, exp2(float4(q) * (1.0 / 256.0))) / wsum;
        k = smoothstep(cd * 0.8, cd * 1.05, dist);
        if (k <= 0.001) discard_fragment();
    }
    float4 cl = float4(hist.sample(cloudClamp, uv));
    return float4(min(max(cl.rgb, 0.0) * k * p.viewport.z, 60000.0),
                  (1.0 - saturate(cl.a)) * k);
}

fragment float4 hz_cloud_linear(CloudVsOut in [[stage_in]],
                                constant HzCloudComposite &p [[buffer(0)]],
                                depth2d<float> depth [[texture(0)]],
                                texture2d<half> hist [[texture(1)]],
                                texture2d<ushort> hdata [[texture(2)]]) {
    return hzCloudSample(in, p, depth, hist, hdata);
}

fragment float4 hz_cloud_gamma(CloudVsOut in [[stage_in]],
                               constant HzCloudComposite &p [[buffer(0)]],
                               depth2d<float> depth [[texture(0)]],
                               texture2d<half> hist [[texture(1)]],
                               texture2d<ushort> hdata [[texture(2)]],
                               texture2d<float> scene [[texture(3)]]) {
    float4 cl = hzCloudSample(in, p, depth, hist, hdata);
    float3 stored = max(scene.read(uint2(in.position.xy)).rgb, 0.0);
    float3 rgb = pow(stored, float3(2.2)) * (1.0 - cl.a) + cl.rgb;
    return float4(pow(rgb, float3(1.0 / 2.2)), 1.0);
}
