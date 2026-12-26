fn metal_name_light(game: &crate::game::Game<'_>, tag: bool, out: &mut Vec<horizon_client::mesher::Vertex>) {
    // Only actual name layouts, including their see-through pass. Leave the
    // shared font cache, debug labels, alpha and black background untouched.
    if !tag || game.settings.mods.disabled.contains("metal_shaders")
        || !game.renderer.as_ref().is_some_and(|r| r.metal_shader_active())
    {
        return;
    }
    let Some(v) = out.last_mut() else { return };
    let mut rgba = v.color.to_le_bytes();
    // White glyphs enter the scene before eye adaptation and bloom.
    // Limit the peak in sRGB while retaining the team's hue.
    let peak = u16::from(rgba[0].max(rgba[1]).max(rgba[2]));
    if peak > 128 {
        for c in &mut rgba[..3] {
            *c = ((u16::from(*c) * 128 + peak / 2) / peak) as u8;
        }
        v.color = u32::from_le_bytes(rgba);
    }
}
