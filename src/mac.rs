use crate::{
    AtmosphereOverlay, ExposureFrame, PostEncoding, SceneSky, ToneLook,
    exposure::{ExposureParams, ExposureState},
};
use std::{
    ffi::{CStr, CString, c_char, c_void},
    ptr::NonNull,
    time::Instant,
};
use wgpu::hal::api::Metal;

unsafe extern "C" {
    fn hz_bloom_new(
        device: *mut c_void,
        source: *const c_char,
        error: *mut c_char,
        cap: usize,
    ) -> *mut c_void;
    fn hz_bloom_free(state: *mut c_void);
    fn hz_bloom_prepare(
        state: *mut c_void,
        target: *mut c_void,
        error: *mut c_char,
        cap: usize,
    ) -> i32;
    fn hz_bloom_encode(
        state: *mut c_void,
        command: *mut c_void,
        source: *mut c_void,
        target: *mut c_void,
        strength: f32,
        linear_input: u32,
        output_encoding: u32,
        tone: *const ToneLook,
        apply_curve: u32,
        exposure: *const ExposureParams,
    ) -> i32;
    fn hz_sky_background_encode(
        state: *mut c_void,
        command: *mut c_void,
        target: *mut c_void,
        frame: *const f32,
        tone: *const ToneLook,
        dimension: *const f32,
        linear_output: u32,
    ) -> i32;
    fn hz_atmosphere_overlay_encode(
        state: *mut c_void,
        command: *mut c_void,
        target: *mut c_void,
        depth: *mut c_void,
        frame: *const f32,
        dimension: *const f32,
        overlay: *const AtmosphereOverlay,
        linear: u32,
    ) -> i32;
    fn hz_sky_lut_encode(
        state: *mut c_void,
        command: *mut c_void,
        target: *mut c_void,
        frame: *const f32,
        tone: *const ToneLook,
    ) -> i32;
}

/// Encoded work retains its own native resources until GPU completion. Mutable preparation
/// and immutable recording are called serially by the renderer, never from completion handlers.
pub struct Bloom {
    state: NonNull<c_void>,
    strength: f32,
    tone: bool,
    scratch: Option<wgpu::Texture>,
    exposure: ExposureState,
}
// Metal objects are thread-safe. The safe API requires exclusive access when resizing;
// Objective-C completion handlers only retain/release captured resources.
unsafe impl Send for Bloom {}
unsafe impl Sync for Bloom {}
impl Drop for Bloom {
    fn drop(&mut self) {
        unsafe { hz_bloom_free(self.state.as_ptr()) }
    }
}
fn error_string(error: &[c_char]) -> String {
    // Native calls always write a terminated string in this initialized buffer.
    unsafe { CStr::from_ptr(error.as_ptr()) }
        .to_string_lossy()
        .into_owned()
}
impl Bloom {
    pub fn from_settings(device: &wgpu::Device, on: bool, bloom_percent: u32) -> Option<Self> {
        let mut bloom = Self::from_env(device).or_else(|| {
            on.then(
                || match Self::new(device, 0.08 * bloom_percent.min(200) as f32 / 100.0) {
                    Ok(bloom) => Some(bloom),
                    Err(error) => {
                        eprintln!("Horizon: original Metal shaders unavailable: {error}");
                        None
                    }
                },
            )
            .flatten()
        });
        if on && let Some(bloom) = &mut bloom {
            bloom.set_tonemap(true);
        }
        bloom
    }
    pub fn from_env(device: &wgpu::Device) -> Option<Self> {
        let strength = std::env::var("HORIZON_NATIVE_METAL_BLOOM")
            .ok()?
            .parse::<f32>()
            .ok()?;
        if !strength.is_finite() || strength <= 0.0 {
            return None;
        }
        match Self::new(device, strength.clamp(0.0, 1.0)) {
            Ok(mut bloom) => {
                bloom.tone = std::env::var("HORIZON_NATIVE_METAL_TONEMAP").as_deref() == Ok("1");
                log::info!("Native Metal bloom enabled (original mcopt MSL, strength {strength})");
                Some(bloom)
            }
            Err(e) => {
                log::warn!("Native Metal bloom unavailable: {e}");
                None
            }
        }
    }
    pub fn new(device: &wgpu::Device, strength: f32) -> Result<Self, String> {
        if !strength.is_finite() || !(0.0..=1.0).contains(&strength) {
            return Err("Invalid bloom strength".into());
        }
        let mut error = [0 as c_char; 4096];
        let source = CString::new(crate::sources::post())
            .map_err(|e| e.to_string())?;
        // Guards borrow the HAL object; native state retains the MTLDevice, never the wgpu handle.
        let hal = unsafe { device.as_hal::<Metal>() }.ok_or("Not a Metal device")?;
        let ptr = std::ptr::from_ref(&**hal.raw_device()) as *mut c_void;
        let state = NonNull::new(unsafe {
            hz_bloom_new(ptr, source.as_ptr(), error.as_mut_ptr(), error.len())
        })
        .ok_or_else(|| error_string(&error))?;
        Ok(Self {
            state,
            strength,
            tone: false,
            scratch: None,
            exposure: ExposureState::default(),
        })
    }
    pub fn tonemaps(&self) -> bool {
        self.tone
    }
    /// Draw the native atmosphere into the world attachment before geometry.
    /// Submit the ordinary prefix first so wgpu tracks the attachment as initialized.
    pub fn record_sky_background(
        &mut self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        target: &wgpu::TextureView,
        sky: &SceneSky,
        look: ToneLook,
        linear: bool,
    ) -> Result<wgpu::CommandBuffer, String> {
        let dst = {
            let guard = unsafe { target.as_hal::<Metal>() }.ok_or("Not a Metal colour view")?;
            guard.raw_handle() as *const _ as *mut c_void
        };
        let mut raw = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("Original Metal atmosphere"),
        });
        let ok = unsafe {
            raw.as_hal_mut::<Metal, _, _>(|hal| {
                let Some(cb) = hal.and_then(|e| e.raw_command_buffer()) else {
                    return false;
                };
                hz_sky_background_encode(
                    self.state.as_ptr(),
                    cb as *const _ as *mut c_void,
                    dst,
                    sky.as_ptr(),
                    &look,
                    sky.dimension_ptr(),
                    u32::from(linear),
                ) != 0
            })
        };
        if !ok {
            return Err("Native atmosphere encoding failed".into());
        }
        let _pass = before.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("Initialize Metal sky attachment"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: target,
                resolve_target: None,
                depth_slice: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                    store: wgpu::StoreOp::Store,
                },
            })],
            ..Default::default()
        });
        Ok(raw.finish())
    }

    /// Composite dimension fog or an Overworld rainbow over the completed scene.
    pub fn record_atmosphere_overlay(
        &self,
        device: &wgpu::Device,
        target: &wgpu::TextureView,
        depth: &wgpu::TextureView,
        sky: &SceneSky,
        overlay: Option<AtmosphereOverlay>,
        linear: bool,
    ) -> Result<wgpu::CommandBuffer, String> {
        let raw_view = |view: &wgpu::TextureView| {
            let guard = unsafe { view.as_hal::<Metal>() }.ok_or("Not a Metal view")?;
            Ok::<_, &str>(guard.raw_handle() as *const _ as *mut c_void)
        };
        let target = raw_view(target)?;
        let depth = raw_view(depth)?;
        let mut raw = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("Metal atmosphere overlay"),
        });
        let ok = unsafe {
            raw.as_hal_mut::<Metal, _, _>(|hal| {
                let Some(cb) = hal.and_then(|e| e.raw_command_buffer()) else {
                    return false;
                };
                hz_atmosphere_overlay_encode(
                    self.state.as_ptr(),
                    cb as *const _ as *mut c_void,
                    target,
                    depth,
                    sky.as_ptr(),
                    sky.dimension_ptr(),
                    overlay.as_ref().map_or(std::ptr::null(), std::ptr::from_ref),
                    u32::from(linear),
                ) != 0
            })
        };
        if !ok {
            return Err("Native atmosphere overlay encoding failed".into());
        }
        Ok(raw.finish())
    }

    /// Record the original MSL atmosphere LUT. Submit `before` ahead of the returned raw buffer.
    pub fn render_sky_lut(
        &self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        sky: &SceneSky,
        look: ToneLook,
    ) -> Result<(wgpu::Texture, wgpu::CommandBuffer), String> {
        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("Original Metal atmosphere LUT"),
            size: wgpu::Extent3d {
                width: 128,
                height: 80,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba16Float,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT
                | wgpu::TextureUsages::COPY_SRC
                | wgpu::TextureUsages::COPY_DST
                | wgpu::TextureUsages::TEXTURE_BINDING,
            texture_binding_view_dimension: None,
            view_formats: &[],
        });
        // Wgpu 30's Metal queue requires an ordinary prefix buffer ahead of the raw-only
        // encoder; the clear also leaves a defined LUT if the native pass is skipped.
        let view = texture.create_view(&Default::default());
        let _pass = before.begin_render_pass(&wgpu::RenderPassDescriptor {
            label: Some("Native atmosphere LUT prefix"),
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &view,
                resolve_target: None,
                depth_slice: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                    store: wgpu::StoreOp::Store,
                },
            })],
            ..Default::default()
        });
        let dst = {
            let guard =
                unsafe { texture.as_hal::<Metal>() }.ok_or("Not a Metal sky LUT texture")?;
            guard.raw_handle() as *const _ as *mut c_void
        };
        let mut raw = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("Native atmosphere LUT"),
        });
        let ok = unsafe {
            raw.as_hal_mut::<Metal, _, _>(|hal| {
                let Some(cb) = hal.and_then(|e| e.raw_command_buffer()) else {
                    return false;
                };
                hz_sky_lut_encode(
                    self.state.as_ptr(),
                    cb as *const _ as *mut c_void,
                    dst,
                    sky.as_ptr(),
                    &look,
                ) != 0
            })
        };
        if !ok {
            return Err("Native atmosphere LUT encoding failed".into());
        }
        Ok((texture, raw.finish()))
    }
    /// Explicit use for the GPU fixture; production enables this only by environment.
    pub fn set_tonemap(&mut self, enabled: bool) {
        self.tone = enabled;
    }
    pub fn prepare(
        &mut self,
        device: &wgpu::Device,
        target: &wgpu::Texture,
        _: bool,
    ) -> Result<(), String> {
        if !target.usage().contains(wgpu::TextureUsages::COPY_SRC) {
            return Err("Frame lacks COPY_SRC".into());
        }
        let format = target.format().remove_srgb_suffix();
        if !matches!(
            format,
            wgpu::TextureFormat::Rgba8Unorm
                | wgpu::TextureFormat::Bgra8Unorm
                | wgpu::TextureFormat::Rgba16Float
                | wgpu::TextureFormat::Rgba16Unorm
        ) {
            return Err(format!("Unsupported frame format {format:?}"));
        }
        let mut error = [0 as c_char; 4096];
        let hal = unsafe { target.as_hal::<Metal>() }.ok_or("Not a Metal texture")?;
        let raw = hal.raw_handle() as *const _ as *mut c_void;
        if unsafe { hz_bloom_prepare(self.state.as_ptr(), raw, error.as_mut_ptr(), error.len()) }
            == 0
        {
            return Err(error_string(&error));
        }
        if self
            .scratch
            .as_ref()
            .is_none_or(|s| s.size() != target.size() || s.format() != format)
        {
            self.snap_exposure();
            self.scratch = Some(device.create_texture(&wgpu::TextureDescriptor {
                label: Some("Native Metal bloom scene copy"),
                size: target.size(),
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format,
                usage: wgpu::TextureUsages::COPY_DST | wgpu::TextureUsages::TEXTURE_BINDING,
                texture_binding_view_dimension: None,
                view_formats: &[],
            }));
        }
        Ok(())
    }
    /// Append the source copy to `before`, but record native work into a NEW raw-only encoder.
    /// Caller must finish `before`, then submit [before, returned, overlays] in that order.
    pub fn record(
        &self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        target: &wgpu::Texture,
        linear: bool,
    ) -> Result<wgpu::CommandBuffer, String> {
        self.record_with_look(device, before, target, linear, None)
    }
    pub fn record_with_look(
        &self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        target: &wgpu::Texture,
        linear: bool,
        look: Option<ToneLook>,
    ) -> Result<wgpu::CommandBuffer, String> {
        self.record_scene_post(device, before, target, linear, look, self.tone)
    }

    /// The display curve can be left to the renderer while retaining the scene grade.
    pub fn record_scene_post(
        &self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        target: &wgpu::Texture,
        linear: bool,
        look: Option<ToneLook>,
        apply_curve: bool,
    ) -> Result<wgpu::CommandBuffer, String> {
        self.record_post(
            device,
            before,
            target,
            linear,
            if linear {
                PostEncoding::Linear
            } else {
                PostEncoding::Srgb
            },
            look,
            apply_curve,
            None,
            None,
        )
    }

    /// Apply the previous GPU exposure and meter the copied scene for the next frame.
    /// Encode the display curve for the compositor, or leave the result linear for another pass.
    #[allow(clippy::too_many_arguments)]
    pub fn record_scene_post_with_exposure(
        &mut self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        target: &wgpu::Texture,
        linear_input: bool,
        output: PostEncoding,
        look: ToneLook,
        apply_curve: bool,
        frame: ExposureFrame,
    ) -> Result<wgpu::CommandBuffer, String> {
        self.record_scene_from(device, before, target, linear_input, output, look, apply_curve, frame, None)
    }

    /// Read a distinct resolved world directly when no overlay needs the intermediate.
    #[allow(clippy::too_many_arguments)]
    pub fn record_scene_from(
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
        let mut exposure = self.exposure;
        let params = exposure.update(frame, Instant::now());
        let commands = self.record_post(
            device,
            before,
            target,
            linear_input,
            output,
            Some(look),
            apply_curve,
            Some(&params),
            resolved,
        )?;
        self.exposure = exposure;
        Ok(commands)
    }

    pub fn snap_exposure(&mut self) {
        self.exposure.snap();
    }

    #[allow(clippy::too_many_arguments)]
    fn record_post(
        &self,
        device: &wgpu::Device,
        before: &mut wgpu::CommandEncoder,
        target: &wgpu::Texture,
        linear_input: bool,
        output: PostEncoding,
        look: Option<ToneLook>,
        apply_curve: bool,
        exposure: Option<&ExposureParams>,
        resolved: Option<&wgpu::Texture>,
    ) -> Result<wgpu::CommandBuffer, String> {
        let source = if let Some(source) = resolved {
            if source == target || source.format() != target.format()
                || source.format().has_srgb_suffix() || source.sample_count() != 1
                || !source.usage().contains(wgpu::TextureUsages::TEXTURE_BINDING) {
                return Err("Incompatible resolved Metal scene".into());
            }
            source
        } else {
            let source = self.scratch.as_ref().ok_or("Bloom was not prepared")?;
            before.copy_texture_to_texture(target.as_image_copy(), source.as_image_copy(), target.size());
            source
        };
        // wgpu's snatch lock is non-reentrant: do not hold two as_hal texture
        // guards at once (or either guard inside as_hal_mut below). Both wgpu
        // textures remain owned by the caller/self through command submission;
        // the bridge retains their Metal objects through GPU completion.
        let src = {
            let guard = unsafe { source.as_hal::<Metal>() }.ok_or("Not a Metal source")?;
            guard.raw_handle() as *const _ as *mut c_void
        };
        let dst = {
            let guard = unsafe { target.as_hal::<Metal>() }.ok_or("Not a Metal destination")?;
            guard.raw_handle() as *const _ as *mut c_void
        };
        let mut raw = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("Native Metal bloom"),
        });
        let ok = unsafe {
            raw.as_hal_mut::<Metal, _, _>(|hal| {
                let Some(cb) = hal.and_then(|e| e.raw_command_buffer()) else {
                    return false;
                };
                hz_bloom_encode(
                    self.state.as_ptr(),
                    cb as *const _ as *mut c_void,
                    src,
                    dst,
                    self.strength,
                    u32::from(linear_input),
                    output as u32,
                    look.as_ref().map_or(std::ptr::null(), |look| look),
                    u32::from(apply_curve),
                    exposure.map_or(std::ptr::null(), |params| params),
                ) != 0
            })
        };
        if !ok {
            return Err("Native Metal encoding failed".into());
        }
        Ok(raw.finish())
    }
}
