fn metal_immediate(mut uploads: Uploads, game: &crate::game::Game<'_>) -> Uploads {
    crate::game::metal_water_light::smooth(&mut uploads, game);
    uploads
}
