//! A native Horizon client mod. GPU objects belong to each renderer instance.
use horizon_native_metal_bloom as api;
pub use api::{AtmosphereOverlay, CloudFrame, CloudSettings, Composite, DimensionScene,
    ExposureDimension, ExposureFrame, FogOverlay, NetherBiome, PostEncoding, PreparedClouds,
    Rainbow, SceneLighting, SceneSky, ToneLook, WATER_REFLECTION_BYTES, WaterReflectionFrame,
    WaterReflectionSettings, scene_sky};
mod clouds;
mod depth_pyramid;
mod exposure;
mod mac;
mod settings;
pub mod rays;
mod sources;
mod surface;
mod water;
mod water_history;
pub use clouds::{Clouds, aurora_night};
pub use depth_pyramid::WaterDepthPyramid;
pub use mac::Bloom;
pub use surface::{surface_module, surface_source};
pub use water::WaterBakes;
pub use water_history::WaterHistory;

#[cfg(mcr_native)]
mod entry;

pub static PROVIDER: api::ProviderV1 = api::ProviderV1 {
    pack: &[
        (horizon_shader_api::MANIFEST, include_str!("../shaders/horizon-shaders.toml")),
        ("metal_haze.wgsl", include_str!("../shaders/metal_haze.wgsl")),
        ("metal_entity.wgsl", include_str!("../shaders/metal_entity.wgsl")),
        ("metal_lighting.wgsl", include_str!("../shaders/metal_lighting.wgsl")),
        ("metal_material.wgsl", include_str!("../shaders/metal_material.wgsl")),
    ],
    weather: include_str!("../shaders/metal_weather.wgsl"),
    rays: || Box::new(rays::Pass::default()),
    options: settings::options,
    profile: settings::from_properties,
    bloom: |device, strength| Ok(Box::new(Bloom::new(device, strength)?)),
    clouds: |device| Ok(Box::new(Clouds::new(device)?)),
    aurora_night,
    surface: surface_module,
    depth: |device, depth| Box::new(WaterDepthPyramid::new(device, depth)),
    water: |device, shader, frame| Box::new(WaterBakes::new(device, shader, frame)),
    history: |device, shader, frame| Box::new(WaterHistory::new(device, shader, frame)),
};

impl api::Bloom for Bloom {
    fn prepare(
        &mut self,
        device: &wgpu::Device,
        target: &wgpu::Texture,
        linear: bool,
    ) -> Result<(), String> {
        Bloom::prepare(self, device, target, linear)
    }
    fn record_sky_background(
        &mut self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        target: &wgpu::TextureView,
        sky: &SceneSky,
        look: ToneLook,
        linear: bool,
    ) -> Result<wgpu::CommandBuffer, String> {
        Bloom::record_sky_background(self, device, before, target, sky, look, linear)
    }
    fn record_atmosphere_overlay(
        &self,
        device: &wgpu::Device,
        target: &wgpu::TextureView,
        depth: &wgpu::TextureView,
        sky: &SceneSky,
        overlay: Option<AtmosphereOverlay>,
        linear: bool,
    ) -> Result<wgpu::CommandBuffer, String> {
        Bloom::record_atmosphere_overlay(self, device, target, depth, sky, overlay, linear)
    }
    fn render_sky_lut(
        &self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        sky: &SceneSky,
        look: ToneLook,
    ) -> Result<(wgpu::Texture, wgpu::CommandBuffer), String> {
        Bloom::render_sky_lut(self, device, before, sky, look)
    }
    fn record_scene_from(
        &mut self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        target: &wgpu::Texture,
        linear_input: bool,
        output: PostEncoding,
        look: ToneLook,
        apply_curve: bool,
        frame: ExposureFrame,
        resolved: Option<&wgpu::Texture>,
    ) -> Result<wgpu::CommandBuffer, String> {
        Bloom::record_scene_from(self, device, before, target, linear_input, output, look, apply_curve, frame, resolved)
    }
    fn snap_exposure(&mut self) {
        Bloom::snap_exposure(self)
    }
}

impl api::Clouds for Clouds {
    fn coverage(&self) -> Option<f32> {
        Clouds::coverage(self)
    }
    fn invalidate(&mut self) {
        Clouds::invalidate(self)
    }
    fn prepare(
        &mut self,
        device: &wgpu::Device,
        prefix: &mut wgpu::CommandEncoder,
        sky_lut: &wgpu::TextureView,
        frame: &CloudFrame<'_>,
    ) -> Result<(PreparedClouds, wgpu::CommandBuffer), String> {
        Clouds::prepare(self, device, prefix, sky_lut, frame)
    }
    fn record(
        &mut self,
        device: &wgpu::Device,
        scene: &wgpu::TextureView,
        depth: &wgpu::TextureView,
        sky_lut: &wgpu::TextureView,
        sky: &SceneSky,
        prepared: &PreparedClouds,
    ) -> Result<wgpu::CommandBuffer, String> {
        Clouds::record(self, device, scene, depth, sky_lut, sky, prepared)
    }
}

impl api::WaterDepthPyramid for WaterDepthPyramid {
    fn view(&self) -> &wgpu::TextureView {
        WaterDepthPyramid::view(self)
    }
    fn resize(&mut self, device: &wgpu::Device, depth: &wgpu::Texture) {
        WaterDepthPyramid::resize(self, device, depth)
    }
    fn record(&self, encoder: &mut wgpu::CommandEncoder) {
        WaterDepthPyramid::record(self, encoder)
    }
}

impl api::WaterBakes for WaterBakes {
    fn record(&self, encoder: &mut wgpu::CommandEncoder) {
        WaterBakes::record(self, encoder)
    }
    fn waves(&self) -> &wgpu::TextureView { &self.waves }
    fn detail(&self) -> &wgpu::TextureView { &self.detail }
}

impl api::WaterHistory for WaterHistory {
    fn views(&self) -> [&wgpu::TextureView; 4] {
        WaterHistory::views(self)
    }
    fn invalidate(&mut self) {
        WaterHistory::invalidate(self)
    }
    fn prepare(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        input: WaterReflectionFrame,
        settings: WaterReflectionSettings,
    ) {
        WaterHistory::prepare(self, device, queue, input, settings)
    }
    fn before_water(&self, device: &wgpu::Device, encoder: &mut wgpu::CommandEncoder) {
        WaterHistory::before_water(self, device, encoder)
    }
    fn capture(
        &mut self,
        device: &wgpu::Device,
        encoder: &mut wgpu::CommandEncoder,
        scene: &wgpu::TextureView,
        depth: &wgpu::TextureView,
    ) {
        WaterHistory::capture(self, device, encoder, scene, depth)
    }
    fn uniform(&self) -> &wgpu::Buffer { &self.uniform }
}
