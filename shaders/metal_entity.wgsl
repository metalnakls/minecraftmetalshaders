// The mcopt lighting model for actors, block entities, dropped items and particles.
fn metal_dimension_entity_light(input: EntityInput, thin: bool) -> vec3<f32> {
    let normal = input.normal;
    let hemi = select(frame.mods[3].xyz, frame.mods[2].xyz, normal.y >= 0.0);
    var dimension_light = mix(frame.mods[4].xyz, hemi, abs(normal.y)) * select(1.0, 1.15, thin);
    if frame.dimension < 0 {
        let world = frame.camera_position + input.position;
        let height = exp(-max(world.y - 31.0, 0.0) / 30.0);
        let up = select(clamp(0.55 - 0.45 * normal.y, 0.0, 1.0), 0.5, thin);
        let flicker = 0.88 + 0.12 * sin(frame.time * 1.3 + world.x * 0.07)
            * sin(frame.time * 0.7 + world.z * 0.05);
        dimension_light += frame.mods[5].xyz * (up * height * flicker);
    } else {
        let cosine = dot(normal, metal_light_direction());
        let diffuse = select(select(0.0, (cosine + 0.08) / 1.08, cosine > 0.0),
            0.3 + 0.5 * abs(cosine), thin);
        if diffuse > 0.0 {
            dimension_light += metal_direct_light() * diffuse * metal_shadow(input.position, normal, 1.0);
        }
        let flash = vec3(frame.mods[3].w, frame.mods[4].w, frame.mods[5].w);
        let flash_light = frame.mods[7].y * 1.4 * clamp(dot(normal, flash) * 0.6 + 0.4, 0.0, 1.0);
        dimension_light += vec3(0.55, 0.75, 1.0) * flash_light;
    }
    // At zero skylight the common model supplies the same torch and minimum light as shadeLitDims.
    let base = metal_surface_light(input.position, normal, vec2(input.light.x, 0.0),
        input.colored_light, 0u, thin, true);
    let face = 1.0 - 0.06 * abs(normal.x) * (1.0 - abs(normal.y));
    return base + dimension_light * face;
}

fn entity(input: EntityInput) -> Surface {
    let texel = input.albedo * input.tint;
    var albedo = mix(texel.rgb, input.overlay.rgb, input.overlay.a);
    if frame.eye_in >= 2u || (frame.dimension != 0 &&
        (frame.eye_in != 0u || frame.blindness > 0.0 || frame.darkness > 0.0)) {
        return Surface(vec4(albedo * input.lightmap * input.shade, texel.a));
    }
    let particle = input.kind == 4u;
    if particle && input.full_light {
        return Surface(vec4(albedo * (vec3(1.0, 0.77, 0.51) * 2.6 + vec3(0.6)), texel.a));
    }
    if frame.dimension != 0 {
        if frame.dimension < 0 && particle {
            let luma = dot(albedo, vec3(0.2126, 0.7152, 0.0722));
            if luma < 0.16 {
                let hue = albedo * (0.16 / max(luma, 0.002));
                let cap = max(1.0, max(hue.r, max(hue.g, hue.b)));
                albedo = mix(vec3(0.16), hue / cap, clamp(luma * 80.0, 0.0, 1.0));
            }
        }
        return Surface(vec4(albedo * metal_dimension_entity_light(input, particle), texel.a));
    }
    // Glow frames and full-bright passes are intentionally unshaded.
    // Their lightmap is display-referred and may carry the vanilla night tint.
    if input.full_light && (input.kind == 2u || input.kind == 3u) {
        return Surface(vec4(albedo * input.shade, texel.a));
    }
    if input.full_light {
        return Surface(vec4(albedo * input.lightmap * input.shade, texel.a));
    }
    let light = metal_surface_light(input.position, input.normal, input.light, input.colored_light, 0u, particle, true);
    // Match terrain rain response without bleaching torchlit interiors.
    let wet = frame.rain * smoothstep(14.0 / 15.0, 1.0, input.light.y)
        * (1.0 - smoothstep(0.5, 1.0, input.light.x));
    let rgb = albedo * light;
    return Surface(vec4(mix(rgb, vec3(dot(rgb, vec3(0.2126, 0.7152, 0.0722))), 0.16 * wet), texel.a));
}
