// Copyright 2026 mcopt-shade contributors
// SPDX-License-Identifier: Apache-2.0
//
// Linear pre-exposure surface fog, from shade_m2.metal and ShadeLook.java.
// The profile sets the haze slider to 12%, mist to 0.44, morning mist to 2.66,
// distance haze to 0.02, and the cave-air glow to 0.0148.

const METAL_MIST_KEYS = array<vec2<f32>, 9>(
    vec2(-15.0, 1.5), vec2(-9.0, 2.0), vec2(-4.0, 2.5),
    vec2(0.0, 5.0), vec2(5.0, 4.0), vec2(12.0, 2.5),
    vec2(25.0, 1.2), vec2(45.0, 0.6), vec2(65.0, 0.5)
);

fn metal_mist_at_elevation(elevation: f32) -> f32 {
    let e = clamp(elevation, METAL_MIST_KEYS[0].x, METAL_MIST_KEYS[8].x);
    var i = 0u;
    for (var j = 1u; j < 8u; j++) {
        if e > METAL_MIST_KEYS[j].x {
            i = j;
        }
    }
    let lower = METAL_MIST_KEYS[i];
    let upper = METAL_MIST_KEYS[i + 1u];
    let p0 = METAL_MIST_KEYS[max(i, 1u) - 1u].y;
    let p1 = lower.y;
    let p2 = upper.y;
    let p3 = METAL_MIST_KEYS[min(i + 2u, 8u)].y;
    let t = (e - lower.x) / (upper.x - lower.x);
    let t2 = t * t;
    let value = 0.5 * (2.0 * p1 + (p2 - p0) * t
        + (2.0 * p0 - 5.0 * p1 + 4.0 * p2 - p3) * t2
        + (3.0 * p1 - p0 - 3.0 * p2 + p3) * t2 * t);
    return clamp(value, min(p1, p2), max(p1, p2));
}

// Optical depth in blocks at density one. Density is constant below the
// base and decays exponentially above it. Integrate each portion separately.
fn metal_layer_depth(y_camera: f32, y_surface: f32, distance: f32, base: f32, height: f32) -> f32 {
    let lo = min(y_camera, y_surface);
    let hi = max(y_camera, y_surface);
    let range = hi - lo;
    if range < 1e-3 * max(distance, 1.0) {
        return distance * exp(-max((y_camera + y_surface) * 0.5 - base, 0.0) / height);
    }
    let below = clamp(base - lo, 0.0, range);
    let a = max(lo, base);
    var above = 0.0;
    if hi > a {
        above = height * (exp(-(a - base) / height) - exp(-(hi - base) / height));
    }
    return (below + above) * distance / range;
}

fn metal_haze_henyey_greenstein(cosine: f32, g: f32) -> f32 {
    let k = max(1.0 + g * g - 2.0 * g * cosine, 1e-4);
    return 0.0795775 * (1.0 - g * g) / (k * sqrt(k));
}

fn metal_haze_inscatter(radiance: vec3<f32>, position: vec3<f32>, direction: vec3<f32>,
    distance: f32, elevation: f32, air_light: f32) -> vec3<f32> {
    let rain = frame.rain;
    let low_sun = smoothstep(-12.0, -2.0, elevation) * (1.0 - smoothstep(15.0, 35.0, elevation));
    // Horizon's day clock has noon at 0.25 and midnight at 0.75.
    let rising = frame.day_time < 0.25 || frame.day_time > 0.75;
    let dawn = select(1.0 - 0.1 * low_sun, 1.0 + 0.6 * 2.66 * low_sun, rising);
    let mist_sigma = metal_mist_at_elevation(elevation) * (0.001 * 0.35 * 0.44)
        * dawn * (1.0 + 4.0 * rain);
    let haze_sigma = vec3(0.22e-3, 0.48e-3, 1.0e-3) * (0.40 * 0.12) * (1.0 + rain);
    let yc = frame.camera_position.y;
    let yt = yc + position.y;
    let tau_r = haze_sigma * metal_layer_depth(yc, yt, distance, 63.0 + 16.0, 48.0);
    let tau_m = mist_sigma * metal_layer_depth(yc, yt, distance, 63.0 + 4.0, 10.0 * (1.0 + 2.0 * rain));
    let tau = tau_r + tau_m;
    let transmittance = exp(-tau);
    let nu = clamp(dot(direction, metal_light_direction()), -1.0, 1.0);
    let phase_r = 0.0596831 * (1.0 + nu * nu);
    // ShadeMsl's default 0.5, as used by the Fabric profile.
    let phase_m = 0.8 * metal_haze_henyey_greenstein(nu, 0.5)
        + 0.2 * metal_haze_henyey_greenstein(nu, -0.2);
    let irradiance = metal_direct_light() * (3.14159265 * air_light);
    let sky = metal_ambient(vec3(0.0, 1.0, 0.0)) * (0.9 * air_light);
    let near_sunset = (elevation + 1.0) / 2.5;
    let glow = 1.0 + 0.6 * (1.0 - rain) * exp(-near_sunset * near_sunset);
    let albedo_m = mix(0.9, 0.6, rain);
    let scatter_r = (irradiance * phase_r + sky) * 2.0;
    let scatter_m = (irradiance * (phase_m * glow) + sky) * albedo_m / (1.0 - 0.5 * albedo_m);
    let weight = (1.0 - transmittance) / max(tau, vec3(1e-6));
    let minimum_light = 0.0025 + 0.02 * frame.brightness + 0.25 * frame.night_vision;
    let cave = (1.0 - air_light) * 0.0148 * minimum_light;
    let scatter = weight * (tau_r * scatter_r + tau_m * scatter_m)
        + (1.0 - transmittance) * cave;
    return radiance * transmittance + scatter;
}

fn metal_height_haze(radiance: vec3<f32>, position: vec3<f32>) -> vec3<f32> {
    if frame.dimension != 0 || frame.eye_in != 0u || frame.blindness > 0.0 {
        return radiance;
    }
    let distance = length(position);
    let direction = position / max(distance, 1e-4);
    let elevation = degrees(asin(clamp(frame.mods[0].w, -1.0, 1.0)));
    let air_light = smoothstep(2.0 / 15.0, 10.0 / 15.0, frame.eye_light_smooth.y);

    // ShadeFogAir2 first blends toward the sky behind the surface. Approximate
    // the sky LUT here from the frame's horizon and zenith colors.
    let rain = frame.rain;
    let ap_density = 0.0008 * 0.02 * (1.0 + 8.0 * rain);
    let ap_strength = min(0.5 + 0.4 * rain, 1.0);
    let ap = (1.0 - exp(-distance * ap_density)) * ap_strength * air_light;
    let ap_mix = ap * 0.6 * smoothstep(0.002, 0.004, ap);
    let sky_behind = mix(frame.fog_color, frame.sky_color, smoothstep(0.0, 0.65, direction.y));
    let local = metal_haze_inscatter(mix(radiance, sky_behind, ap_mix),
        position, direction, distance, elevation, air_light);

    // The original border follows an L4 norm of xz, with full fog eight
    // blocks before the vanilla far distance and a broader onset in rain.
    let radius = max(frame.render_distance - 8.0, 16.0);
    let squared = position.xz * position.xz;
    let l4 = sqrt(sqrt(dot(squared, squared)));
    let edge = smoothstep((0.78 - 0.18 * rain) * radius, radius, l4);
    return mix(local, sky_behind, edge);
}
