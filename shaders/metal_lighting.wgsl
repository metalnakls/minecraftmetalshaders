// Source formulas: mcopt-shade shade_m2.metal (Apache-2.0), adapted to
// Horizon's linear material inputs and its distorted shadow map.
fn metal_light_direction() -> vec3<f32> { return frame.mods[0].xyz; }
fn metal_direct_light() -> vec3<f32> { return frame.mods[1].xyz; }

fn metal_ambient(normal: vec3<f32>) -> vec3<f32> {
    let toward = dot(normal.xz, frame.mods[6].xy) * 0.5 + 0.5;
    let side = mix(frame.mods[5].xyz, frame.mods[4].xyz, toward);
    return mix(side, select(frame.mods[3].xyz, frame.mods[2].xyz, normal.y >= 0.0), abs(normal.y));
}

fn metal_shadow(position: vec3<f32>, normal: vec3<f32>, sky: f32) -> f32 {
    if frame.has_shadow == 0u {
        return smoothstep(0.55, 1.0, sky);
    }
    let grazing = 1.0 - abs(dot(normal, metal_light_direction()));
    let world_texel = 2.0 * frame.shadow_distance / frame.shadow_resolution;
    let p = shadow_position(position + normal * world_texel * (0.12 + 0.7 * grazing));
    let edge = max(abs(p.x - 0.5), abs(p.y - 0.5)) * 2.0;
    if edge >= 0.996 || p.z <= 0.0 || p.z >= 1.0 {
        return smoothstep(0.55, 1.0, sky);
    }
    let size = vec2<i32>(textureDimensions(shadow_map));
    let texel = 1.0 / vec2<f32>(size);
    let depth_scale = length(vec3(frame.shadow_view_proj[0].z,
        frame.shadow_view_proj[1].z, frame.shadow_view_proj[2].z));
    let bias = (0.00007 + 0.00012 * grazing) * min(1.0, (740.0 + 2.0 * frame.shadow_distance) * depth_scale);
    let receiver = p.z - bias;
    if frame.mods[7].w <= 0.0 {
        let shadow = textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy, receiver);
        return mix(shadow, smoothstep(0.55, 1.0, sky), smoothstep(0.89, 0.996, edge));
    }
    var blocker = 0.0;
    var count = 0.0;
    for (var i = 0u; i < 8u; i++) {
        let angle = f32(i) * 2.39996323;
        let offset = vec2(cos(angle), sin(angle)) * sqrt((f32(i) + 0.5) / 8.0);
        let coord = clamp(vec2<i32>((p.xy + offset * 3.0 * texel) * vec2<f32>(size)), vec2(0), size - 1);
        let d = textureLoad(shadow_map, coord, 0);
        if d < receiver {
            blocker += d;
            count += 1.0;
        }
    }
    if count == 0.0 {
        return textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy, receiver);
    }
    // Blocker distance in world units times the original sun's angular radius.
    let distance = (receiver - blocker / count) / max(depth_scale, 1e-6);
    let radius = clamp(distance * 0.01745329 * frame.mods[7].w / world_texel, 0.65, 6.0);
    let phase = 6.2831853 * fract(52.9829189 * fract(dot(
        floor((p.xy + texel * 0.5) / texel), vec2(0.06711056, 0.00583715))));
    var light = 0.0;
    for (var i = 0u; i < 12u; i++) {
        let angle = phase + f32(i) * 2.39996323;
        let offset = vec2(cos(angle), sin(angle)) * sqrt((f32(i) + 0.5) / 12.0);
        light += textureSampleCompareLevel(shadow_map, shadow_sampler, p.xy + offset * radius * texel, receiver);
    }
    return mix(light / 12.0, smoothstep(0.55, 1.0, sky), smoothstep(0.89, 0.996, edge));
}

fn metal_surface_light(position: vec3<f32>, normal: vec3<f32>, light: vec2<f32>,
    colored_light: vec3<f32>, tags: u32, thin: bool, entity: bool) -> vec3<f32> {
    let sky = light.y;
    let block = light.x;
    let leaves = (tags & 2u) != 0u;
    let foliage = leaves || (tags & 4u) != 0u;
    let n_dot_l = dot(normal, metal_light_direction());
    var diffuse = select(0.0, (n_dot_l + 0.08) / 1.08, n_dot_l > 0.0);
    let fantasy = select(0.0, frame.mods[4].w, frame.dimension == 0);
    if fantasy > 0.0 {
        diffuse = mix(diffuse, smoothstep(-0.25, 0.75, n_dot_l), 0.85 * fantasy);
    }
    if thin {
        diffuse = 0.3 + 0.5 * abs(n_dot_l);
    } else if leaves {
        let forward = pow(clamp(dot(position * inverseSqrt(max(dot(position, position), 1e-12)), metal_light_direction()), 0.0, 1.0), 4.0);
        diffuse = 0.35 + 0.55 * max(n_dot_l, 0.0) + 0.22 * max(-n_dot_l, 0.0) + 0.38 * forward;
    } else if foliage {
        diffuse = 0.25 + 0.75 * max(n_dot_l, 0.0) + 0.5 * max(-n_dot_l, 0.0);
    }
    var shadow = 1.0;
    if sky > 0.2 && diffuse > 0.0 {
        let receiver = position + metal_light_direction() * select(0.0, 0.1, entity);
        shadow = metal_shadow(receiver, normal, sky);
    }
    let gate = select(sky * sky * sky * sky, smoothstep(0.3, 0.8, sky), frame.has_shadow != 0u);
    let sunlight = metal_direct_light();
    var direct = sunlight * (diffuse * shadow * gate);
    let g = sky / (4.0 - 3.0 * sky);
    var ambient = metal_ambient(normal);
    if leaves {
        let canopy = (frame.mods[2].xyz + frame.mods[4].xyz + frame.mods[5].xyz) / 3.0;
        ambient = mix(ambient, canopy, 0.45);
    }
    if fantasy > 0.0 {
        ambient *= mix(vec3(1.0), vec3(0.94, 0.96, 1.10), 0.55 * fantasy) * (1.0 + 0.0275 * fantasy);
    }
    ambient *= g * select(1.0, select(1.35, 1.15, leaves), foliage);
    var bounce = sunlight * (0.06 * (1.0 - 0.7 * frame.rain) * (1.0 - shadow * max(n_dot_l, 0.0)) * g * g * gate)
        * vec3(0.62, 0.56, 0.44);
    let torch_level = (2.2 * pow(block, 7.0) + 0.55 * pow(max(block, 0.001), 2.4)) / 2.75;
    let extended_torch = mix(torch_level, pow(max(block, 0.001), 2.6), 0.5 * fantasy);
    let day = clamp(frame.mods[0].w * 4.0 + 0.2, 0.0, 1.0);
    let torch = mix(vec3(1.0, 0.40, 0.10), vec3(1.0, 0.77, 0.51), smoothstep(0.0, 1.0, block))
        * extended_torch * (1.0 - 0.25 * smoothstep(0.5, 1.0, sky) * day);
    if frame.eye_in == 1u && !(frame.dimension == 0 && frame.mods[7].z < 0.0) {
        direct *= vec3(0.22, 0.5, 0.62);
        ambient *= vec3(0.35, 0.62, 0.8);
        bounce *= vec3(0.3, 0.55, 0.7);
    }
    let face = 1.0 - 0.06 * abs(normal.x) * (1.0 - abs(normal.y));
    let lit = (direct + ambient + bounce + torch + colored_light
        + vec3(0.0025 + 0.02 * frame.brightness + 0.25 * frame.night_vision)) * face;
    let rim_strength = select(0.0, frame.mods[5].w, frame.dimension == 0);
    let distance = length(position);
    if rim_strength <= 0.0 || distance < 0.01 || distance >= 48.0 {
        return lit;
    }
    let facing = clamp(dot(normal, -position / distance), 0.0, 1.0);
    let fresnel = pow(1.0 - facing, 8.0);
    let edge = smoothstep(0.55, 1.0, fresnel) * (1.0 - smoothstep(16.0, 48.0, distance));
    let cold = mix(vec3(0.30, 0.95, 1.0), vec3(0.75, 0.40, 1.0), clamp(fresnel * 1.6 - 0.3, 0.0, 1.0));
    let sky_gate = clamp(sky * 1.2, 0.0, 1.0);
    let luma = clamp(dot(lit, vec3(0.2126, 0.7152, 0.0722)) * 6.0, 0.0, 1.0);
    return lit + mix(vec3(1.0), cold, 0.35) * (edge * sky_gate * luma * (0.25 + 0.75 * sky_gate) * rim_strength * 0.30);
}
