fn metal_streamed(mut batch: (Uploads, Vec<Arc<horizon_client::chunk::Chunk>>), game: &crate::game::Game<'_>) -> (Uploads, Vec<Arc<horizon_client::chunk::Chunk>>) {
    crate::game::metal_water_light::smooth(&mut batch.0, game);
    batch
}
