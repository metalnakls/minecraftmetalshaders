// Precipitation shading adapted from mcopt-shade weather.metal (Apache-2.0).
struct MetalWeatherFrame {
    ambient: vec4<f32>,
    direct: vec4<f32>,
    direction: vec4<f32>,
    wind: vec4<f32>, // horizontal slant in xy; solar sky-LUT axis in zw
    weather: vec4<f32>, // x rain intensity, y flash, z linear target, w has directional sky LUT
}
@group(2) @binding(0) var<uniform> metal_weather: MetalWeatherFrame;
@group(2) @binding(1) var metal_weather_sky: texture_2d<f32>;
@group(2) @binding(2) var metal_weather_sampler: sampler;

struct MetalWeatherOut {
    @builtin(position) clip: vec4<f32>,
    @location(0) uv: vec2<f32>,
    @location(1) color: vec4<f32>,
    @location(2) @interpolate(flat) rect: vec4<f32>,
    @location(3) light_color: vec4<f32>,
    @location(4) position: vec3<f32>,
    @location(5) @interpolate(flat) snow: u32,
    @location(6) fog_distance: vec2<f32>,
}

@vertex fn metal_weather_vs(
    @location(0) position: vec3<f32>, @location(1) uv: vec2<f32>,
    @location(2) rect: vec4<f32>, @location(3) animation: vec4<f32>,
    @location(4) bases: vec4<u32>, @location(5) color: vec4<f32>,
    @location(6) light: vec4<u32>, @location(7) snow: u32,
) -> MetalWeatherOut {
    // At eye height the tilted columns still pass through their vanilla positions.
    let slant = metal_weather.wind.xy * position.y;
    let p = position - vec3(slant.x, 0.0, slant.y);
    let phase = weather_phase(animation, bases, snow, weather_time.values);
    let v = entity_vertex(p, uv + phase, 0u, color, light, vec4(0.0));
    let tint = vec4(v.light_fog_y.xyz, v.light_alpha);
    let fog = vec2(v.back_fog_x.w, v.light_fog_y.w);
    return MetalWeatherOut(v.clip, v.uv_glint.xy, v.color, rect, tint, p, snow, fog);
}

fn metal_weather_luma(rgb: vec3<f32>) -> f32 {
    return dot(rgb, vec3(0.2126, 0.7152, 0.0722));
}

fn metal_weather_hg(cosine: f32, anisotropy: f32) -> f32 {
    let square = anisotropy * anisotropy;
    let denominator = 1.0 + square - 2.0 * anisotropy * cosine;
    return (1.0 - square) / (12.5663706 * denominator * sqrt(denominator));
}

fn metal_weather_sky_light(direction: vec3<f32>, mean: vec3<f32>) -> vec3<f32> {
    if metal_weather.weather.w == 0.0 {
        return mean * 1.12;
    }
    let h = direction.xz;
    let length2 = dot(h, h);
    let cosine = select(1.0, dot(h, metal_weather.wind.zw) * inverseSqrt(max(length2, 1e-8)), length2 > 1e-8);
    let uv = vec2(sqrt(clamp(0.5 - 0.5 * cosine, 0.0, 1.0)), sqrt(clamp(direction.y, 0.02, 1.0)));
    let size = vec2<f32>(textureDimensions(metal_weather_sky));
    return textureSampleLevel(metal_weather_sky, metal_weather_sampler, (uv * (size - vec2(1.0)) + vec2(0.5)) / size, 0.0).rgb;
}

@fragment fn metal_weather_fs(in: MetalWeatherOut) -> @location(0) vec4<f32> {
    let texel = weather_texel(in.uv, in.rect, textureDimensions(atlas));
    var color = textureLoad(atlas, texel, 0) * in.color;
    if color.a < 0.1 { discard; }
    color *= in.light_color;
    if color.a < 0.004 { discard; }
    let fog = max(linear_fog(in.fog_distance.x, globals.fog.x, globals.fog.y),
                  linear_fog(in.fog_distance.y, globals.fog.z, globals.fog.w));
    let luma = metal_weather_luma(mix(color.rgb, globals.fog_color.rgb, fog * globals.fog_color.a));

    let v = in.position * inverseSqrt(max(dot(in.position, in.position), 1e-8));
    let distance = 1.0 / max(in.clip.w, 1e-7);
    let mean = metal_weather.ambient.rgb;
    let sky = metal_weather_sky_light(v, mean);
    let mu = clamp(dot(v, metal_weather.direction.xyz), -1.0, 1.0);
    let direct = metal_weather.direct.rgb;

    let snow_light = max(sky, mean) * 1.02 + direct * (0.03 + 0.45 * metal_weather_hg(mu, 0.6));
    let sky_limit = 1.5 * metal_weather_luma(mean) + 0.02;
    let rain_sky = sky * min(1.0, sky_limit / max(metal_weather_luma(sky), 1e-5));
    let rain_light = mix(mean, rain_sky, 0.35) * 0.85
        + direct * (0.02 + 0.18 * metal_weather_hg(mu, 0.45));
    let snow = in.snow != 0u;
    var light = select(rain_light, snow_light, snow)
        + vec3(0.78, 0.86, 1.0) * (metal_weather.weather.y * 0.6);
    // The Metal scene's warm block-light hue. White snow should not count as torch light.
    let torch = max(luma - 0.75, 0.0) * select(2.0, 0.0, snow);
    light += vec3(1.0, 0.77, 0.51) * (torch * 0.6);
    let radiance = light * (0.9 + 0.2 * luma) * vec3(0.97, 0.99, 1.0);

    let rain_alpha = (0.24 + 0.24 * metal_weather.weather.x)
        * smoothstep(0.7, 2.5, distance) * mix(1.0, 0.45, smoothstep(12.0, 32.0, distance));
    let snow_alpha = 0.55 * smoothstep(1.2, 4.5, distance);
    // The Metal post applies exposure and the tone curve to the whole scene.
    let stored = select(pow(max(radiance, vec3(0.0)), vec3(1.0 / 2.2)), radiance, metal_weather.weather.z != 0.0);
    return vec4(stored, color.a * select(rain_alpha, snow_alpha, snow));
}
