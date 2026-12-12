// The same four columns own a corner on either side of a section boundary.
// Average fixed-point sky and block channels independently. Ignore banks and
// disconnected diagonal water. Never sample through a solid wall.
fn corner(x: i32, z: i32, origin: [i32; 2], sample: &impl Fn(i32, i32) -> Option<u16>) -> Option<u16> {
    let a = sample(x - 1, z - 1);
    let b = sample(x, z - 1);
    let c = sample(x - 1, z);
    let d = sample(x, z);
    if (b.is_none() && c.is_none()) || (a.is_none() && d.is_none()) {
        return sample(origin[0], origin[1]);
    }
    let (mut sky, mut block, mut count) = (0u16, 0u16, 0u16);
    for light in [a, b, c, d].into_iter().flatten() {
        sky += light & 255;
        block += light >> 8;
        count += 1;
    }
    Some(((sky + count / 2) / count) | (((block + count / 2) / count) << 8))
}

fn water_light(here: u8, above: u8) -> u16 {
    u16::from((here & 240).max(above & 240))
        | (u16::from((here & 15).max(above & 15)) << 12)
}

#[cfg(not(test))]
pub(super) type Uploads = Vec<((i32, i32, i32), horizon_client::mesher::SectionMesh)>;
#[cfg(not(test))]
pub(super) fn smooth(uploads: &mut Uploads, game: &super::Game<'_>) {
    if uploads.is_empty() || game.settings.mods.disabled.contains("metal_shaders")
        || !game.renderer.as_ref().is_some_and(|r| r.metal_shader_active()) {
        return;
    }
    let layers = &game.pack.render.sprite_layers;
    let Some(&still) = layers.get("minecraft:block/water_still") else { return };
    let flow = layers.get("minecraft:block/water_flow").copied().unwrap_or(still);
    for &mut ((cx, sy, cz), ref mut mesh) in uploads {
        if mesh.packed_far || mesh.translucent_looks.is_empty() {
            continue;
        }
        let Some(center) = game.world.chunks.get(&(cx, cz)) else { continue };
        let base = center.min_y() + sy * 16;
        // A section has very few water levels. Cache one horizontal layer
        // including the border. Reuse it for both windings and all neighbours.
        let mut cache = [u16::MAX; 18 * 18];
        let mut level = i32::MIN;
        for (quad, look) in mesh.translucent.chunks_exact_mut(4).zip(&mesh.translucent_looks) {
            let layer = u32::from(quad[0].layer);
            if (layer != still && layer != flow) || (look.0[0] >> 27) & 7 != 1
                || (quad[0].color >> 24) & 8 != 0 { continue; }
            let y = base + quad[0].pos[1].floor() as i32;
            if level != y {
                level = y;
                cache.fill(u16::MAX);
            }
            // The top can start at any corner after a diagonal or winding change.
            let x = quad.iter().map(|v| v.pos[0] as i32).min().unwrap();
            let z = quad.iter().map(|v| v.pos[2] as i32).min().unwrap();
            if !(0..16).contains(&x) || !(0..16).contains(&z) { continue; }
            let at = |x: i32, z: i32| {
                let chunk = if (0..16).contains(&x) && (0..16).contains(&z) {
                    center
                } else {
                    game.world.chunks.get(&(cx + x.div_euclid(16), cz + z.div_euclid(16)))?
                };
                let id = chunk.block(x, y, z);
                if game.pack.context.hidden_states.get(id.0 as usize).copied().unwrap_or(false) {
                    return None;
                }
                let state = game.pack.assets.registry.state(id)?;
                if !matches!(state.name.as_str(), "minecraft:water" | "minecraft:bubble_column")
                    && !state.properties.get("waterlogged").is_some_and(|v| v == "true") {
                    return None;
                }
                Some(water_light(chunk.light(x, y, z), chunk.light(x, y + 1, z)))
            };
            for dz in -1..=1 {
                for dx in -1..=1 {
                    let i = ((z + dz + 1) * 18 + x + dx + 1) as usize;
                    if cache[i] == u16::MAX {
                        cache[i] = at(x + dx, z + dz).unwrap_or(u16::MAX - 1);
                    }
                }
            }
            let sample = |x: i32, z: i32| {
                let v = cache[((z + 1) * 18 + x + 1) as usize];
                (v < u16::MAX - 1).then_some(v)
            };
            if sample(x, z).is_none() { continue; }
            for vertex in quad {
                let vx = vertex.pos[0] as i32;
                let vz = vertex.pos[2] as i32;
                if (x..=x+1).contains(&vx) && (z..=z+1).contains(&vz)
                    && let Some(v) = corner(vx, vz, [x, z], &sample) {
                    vertex.light = v;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn channels_do_not_carry_or_lose_the_brighter_sample() {
        assert_eq!(water_light(0xb2, 0x7d), 0xd0b0);
        let sample = |x, _| Some(if x == 0 { 0xf000 } else { 0x00f0 });
        assert_eq!(corner(1, 0, [0, 0], &sample), Some(0x7878));
    }
    #[test]
    fn adjacent_chunks_share_a_continuous_light_ramp() {
        let field = |x: i32, z: i32| {
            let sky = 12 - (x - 16).abs() - z.abs();
            Some(water_light((sky << 4) as u8, 0))
        };
        let left = corner(16, 0, [15, 0], &field);
        let right = corner(0, 0, [0, 0], &|x,z| field(x + 16, z));
        assert_eq!(left, Some(176));
        assert_eq!(left, right);
        assert_ne!(field(15, 0), field(16, 0));
        for z in -2..=2 {
            for x in 14..=18 {
                let v = corner(x, z, [x, z], &field);
                for dx in [-1,0] {
                    for dz in [-1,0] {
                        assert_eq!(v, corner(x,z,[x+dx,z+dz],&field));
                    }
                }
            }
        }
    }
    #[test]
    fn banks_and_isolated_diagonals_do_not_leak_light() {
        let diagonal = |x,z| if x == z { Some(if x == 0 { 240 } else { 0 }) } else { None };
        assert_eq!(corner(0,0,[0,0],&diagonal), Some(240));
        assert_eq!(corner(0,0,[-1,-1],&diagonal), Some(0));
        assert_eq!(corner(0,0,[0,0],&|x,_| (x==0).then_some(240)), Some(240));
    }
}
