fn metal_name_light(
    game: &mut Game<'_>,
    camera: glam::DVec3,
    alpha: f64,
    out: &mut Vec<horizon_client::mesher::Vertex>,
    see_through: &mut Vec<horizon_client::mesher::Vertex>,
    original: impl FnOnce(&mut Game<'_>, glam::DVec3, f64, &mut Vec<horizon_client::mesher::Vertex>, &mut Vec<horizon_client::mesher::Vertex>) -> (),
) -> () {
    // The entity buffer already contains actors. Only touch new tag vertices.
    let start = out.len();
    let faded = see_through.len();
    original(game, camera, alpha, out, see_through);
    if game.settings.mods.disabled.contains("metal_shaders")
        || !game.renderer.as_ref().is_some_and(|r| r.metal_shader_active())
    {
        return;
    }
    for v in out[start..].iter_mut().chain(&mut see_through[faded..]) {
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
}
