fn metal_horse_contact(game: &Game<'_>, camera: glam::DVec3, alpha: f64, out: &mut Vec<horizon_client::mesher::Vertex>) {
    let Some(id) = game.riding else { return };
    // Horizon skips its ground projection when the pack supplies directional
    // shadows. Restore a short contact term only for the local horse.
    if !game.settings.entity_shadows || !game.pack.polytone_colors.entity_shadows()
        || game.settings.mods.disabled.contains("metal_shaders")
        || !game.overworld_skybox()
        || !game.renderer.as_ref().is_some_and(|r| r.metal_shader_active() && r.native_entity_shadow())
    {
        return;
    }
    let Some(horse) = game.mobs.iter().find(|m| m.id == id) else { return };
    if !matches!(&*horse.kind.id, "minecraft:horse" | "minecraft:skeleton_horse" | "minecraft:zombie_horse") {
        return;
    }
    let Some(sprite) = game.gui.atlas.sprites.get("misc/shadow").copied() else { return };
    for (pos, radius, strength) in horizon_client::shadows::mob_casters([horse], alpha) {
        game.mark_translucent_entity(out.len(), "minecraft:entity_shadow");
        horizon_client::shadows::shadow(
            &game.world, game.res.facts(),
            &|state| game.res.collision().cached_shapes().cached_shape(state)
                .ok().flatten().and_then(|shape| shape.bounds()),
            sprite, camera, pos, radius, strength * 0.7,
            game.dimension_type().ambient_light, game.sky_darken(), out,
        );
    }
}
