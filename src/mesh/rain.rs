fn metal_rain(game: &mut crate::game::Game<'_>) {
    use horizon_client::particles::{ParticleType, PendingParticle, Sprite};
    if game.particles.pending.is_empty()
        || game.settings.mods.disabled.contains("metal_shaders")
        || !game.renderer.as_ref().is_some_and(|r| r.metal_shader_active())
    {
        return;
    }
    // Vanilla rain and swimming share pre-coloured splash sprites. Only
    // change rain at spawn. Keep physics, lighting, sounds and shader rings.
    let engine = &mut game.particles;
    let mut neutral = None;
    for pending in &mut engine.pending {
        let PendingParticle::Ordinary(drop) = pending else { continue };
        if drop.ty != ParticleType::Rain { continue; }
        let Sprite::Index(id) = drop.sprite else { continue };
        let Some(name) = engine.names.get(id as usize) else { continue };
        if !matches!(name.as_str(), "particle/splash_0" | "particle/splash_1"
            | "particle/splash_2" | "particle/splash_3") { continue; }
        let index = *neutral.get_or_insert_with(|| engine.names.iter()
            .position(|n| n == "particle/generic_0"));
        let Some(index) = index else { break };
        if engine.rects.get(index).is_some_and(Option::is_some) {
            drop.sprite = Sprite::Index(index as u32);
        }
    }
}
