// CloudParams, checkerboard scheduling and daily weather adapted from mcopt-shade,
// Copyright 2026 mcopt-shade contributors. Licensed under Apache-2.0.

use crate::{CloudFrame, Composite, PreparedClouds, SceneSky};
use glam::{Mat4, Vec3, Vec4};
use std::{
    ffi::{CStr, CString, c_char, c_void},
    ptr::NonNull,
    time::Instant,
};
use wgpu::hal::api::Metal;

const MODE_BITS: f32 = (1 | 4 | 8 | 16 | 32 | 64) as f32; // stable, batch, pair, edge, drift, zoom
const WEATHER_PERIOD: f64 = 16384.0;
const NOISE_PERIOD: f64 = 7680.0;
const SHADOW_EXTENT: f32 = 1024.0;

#[repr(C)]
struct Params {
    inverse: [f32; 16],
    previous: [f32; 16],
    size: [f32; 4],
    frame: [f32; 4],
    layer: [f32; 4],
    shape: [f32; 4],
    origin: [f32; 4],
    wind: [f32; 4],
    light: [f32; 4],
    light_dir: [f32; 4],
    ambient_top: [f32; 4],
    ambient_bottom: [f32; 4],
    march: [f32; 4],
    cirrus: [f32; 4],
    shadow: [f32; 4],
    look: [f32; 4],
    dome: [f32; 4],
    misc: [f32; 4],
    wind_dir: [f32; 4],
    shadow_dir: [f32; 4],
    art: [f32; 4],
    shear: [f32; 4],
    art2: [f32; 4],
    alto: [f32; 4],
    art3: [f32; 4],
    alto_shape: [f32; 4],
    horizon: [f32; 4],
    look2: [f32; 4],
    storm: [f32; 4],
    sheet_shade: [f32; 4],
    cirrus2: [f32; 4],
    astr: [f32; 4],
    astr2: [f32; 4],
}

const _: () = assert!(size_of::<Params>() == 624 && size_of::<Composite>() == 144);

unsafe extern "C" {
    fn hz_clouds_new(
        device: *mut c_void,
        source: *const c_char,
        error: *mut c_char,
        capacity: usize,
    ) -> *mut c_void;
    fn hz_clouds_free(state: *mut c_void);
    fn hz_clouds_prepare(
        state: *mut c_void,
        command: *mut c_void,
        sky_lut: *mut c_void,
        shade_frame: *const f32,
        params: *const Params,
        params_size: usize,
        shadow: *mut c_void,
        dome_previous: *mut c_void,
        dome_next: *mut c_void,
    ) -> i32;
    fn hz_clouds_encode(
        state: *mut c_void,
        command: *mut c_void,
        scene: *mut c_void,
        depth: *mut c_void,
        sky_lut: *mut c_void,
        previous_history: *mut c_void,
        next_history: *mut c_void,
        shade_frame: *const f32,
        composite: *const Composite,
        width: u32,
        height: u32,
        flags: u32,
        history_index: u32,
    ) -> i32;
}

#[derive(Clone, Copy)]
struct Previous {
    no_jitter: Mat4,
    time: Instant,
    camera: [f64; 3],
    screen: [u32; 2],
    ticks: f64,
    exposure_space: bool,
}

#[derive(Clone, Copy)]
struct Weather {
    coverage: f32,
    kind: f32,
    cirrus: f32,
    alto: f32,
    storm: f32,
    speed: f32,
    wind: [f32; 2],
}

fn smoothstep(low: f32, high: f32, v: f32) -> f32 {
    let t = ((v - low) / (high - low)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

fn mix(a: f32, b: f32, t: f32) -> f32 {
    a + (b - a) * t
}

fn normalize_wind(wind: [f32; 2], fallback: [f32; 2]) -> [f32; 2] {
    let len = wind[0].hypot(wind[1]);
    if len > 1.0e-3 {
        wind.map(|x| x / len)
    } else {
        fallback
    }
}

fn daily_front(i: u64) -> [f32; 7] {
    fn hash(mut v: u64) -> u64 {
        v = (v ^ (v >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
        v = (v ^ (v >> 27)).wrapping_mul(0x94d049bb133111eb);
        v ^ (v >> 31)
    }
    let mut state = i
        .wrapping_mul(0x9e3779b97f4a7c15)
        .wrapping_add(0x2545f4914f6cdd1d);
    std::array::from_fn(|_| {
        state = hash(state);
        (state >> 40) as f32 * (1.0 / 16777216.0)
    })
}

/// The night's odds share the same clear-day roll as clouds.
pub fn aurora_night(day: i64, clear_share: f32, cold: f32) -> f32 {
    let day = day as u64;
    let mut hash = day.wrapping_mul(0x9e3779b97f4a7c15).wrapping_add(0x632be59bd9b4e019);
    hash ^= hash >> 31;
    hash = hash.wrapping_mul(0xbf58476d1ce4e5b9);
    hash ^= hash >> 29;
    let roll = (hash >> 40) as f32 * (1.0 / 16777216.0);
    if clear_share <= 0.0 {
        return cold.max(if roll < 0.35 { 0.5 } else { 0.0 });
    }
    let today = daily_front(day);
    let clear_odds = (0.35_f32 * 0.7 / clear_share).clamp(0.35, 0.75);
    if today[6] < clear_share {
        return cold.max(if roll < clear_odds { 0.5 } else { 0.0 });
    }
    let humidity = mix(today[0], daily_front(day.wrapping_add(1))[0], smoothstep(0.55, 1.0, 0.75));
    let dry = 2.0 * (1.0 - humidity);
    let mild_odds = ((0.35 - clear_share * clear_odds) / (1.0 - clear_share)).max(0.0) * dry;
    let mild: f32 = if roll < mild_odds { 0.5 } else { 0.0 };
    mild.max(if roll < 0.5 * dry { cold } else { 0.0 })
}

impl Weather {
    fn target(
        ticks: f64,
        rain: f32,
        thunder: f32,
        coverage_offset: f32,
        clear_days: f32,
        biome_humidity: f32,
        rain_memory: f32,
    ) -> Self {
        let index = ticks / 24000.0;
        let k = index.floor();
        let hour = (index - k) as f32;
        let w = smoothstep(0.55, 1.0, hour);
        let a = daily_front(k as i64 as u64);
        let b = daily_front((k as i64 as u64).wrapping_add(1));
        let [humidity, warmth, wind, cirrus] = std::array::from_fn(|i| mix(a[i], b[i], w));
        let (az, ax) = (a[4] * std::f32::consts::TAU).sin_cos();
        let (bz, bx) = (b[4] * std::f32::consts::TAU).sin_cos();
        let warm_dry = smoothstep(0.65, 0.75, warmth) * (1.0 - smoothstep(0.3, 0.4, humidity));
        let base = 0.22 + 0.5 * humidity - 0.12 * warm_dry;
        let convection =
            1.0 + (0.10 + 0.15 * warmth) * ((hour - 0.08) * std::f32::consts::TAU).sin();
        let coverage = ((base * convection + 0.5 * (biome_humidity - 0.6)).clamp(0.02, 0.9)
            + coverage_offset)
            .clamp(0.0, 1.0);
        let clear_sky = |roll: f32| {
            if roll < clear_days {
                (1.0, coverage.min(mix(0.02, 0.12, roll / clear_days)))
            } else {
                (0.0, coverage)
            }
        };
        // A clear day carries through its night and turns over around the next sunrise.
        let (clear, coverage) = if hour < 3.0 / 24.0 || hour > 23.0 / 24.0 {
            let from_morning = if hour > 0.5 { hour - 1.0 } else { hour };
            let (before, after) = if hour > 0.5 {
                (a[6], b[6])
            } else {
                (daily_front((k as i64 as u64).wrapping_sub(1))[6], a[6])
            };
            let (clear_before, cover_before) = clear_sky(before);
            let (clear_after, cover_after) = clear_sky(after);
            let turn = smoothstep(-1.0 / 24.0, 3.0 / 24.0, from_morning);
            (
                mix(clear_before, clear_after, turn),
                mix(cover_before, cover_after, turn),
            )
        } else {
            clear_sky(a[6])
        };
        let gather = smoothstep(0.0, 1.0, rain_memory);
        let kind = (0.15 + 0.75 * humidity * warmth + 0.35 * wind - 0.1).clamp(0.0, 1.0);
        let kind = mix(kind, kind.min(0.3), clear);
        let kind = mix(kind, 0.9, thunder);
        Self {
            coverage: mix(mix(coverage, coverage.max(0.95), gather), 1.6, rain),
            kind: mix(kind, kind.max(0.55), rain.max(gather)),
            cirrus: 0.28
                * smoothstep(0.55, 0.95, cirrus)
                * smoothstep(0.32, 0.60, humidity)
                * (1.0 - 0.6 * clear)
                * (1.0 - 0.7 * rain),
            alto: smoothstep(0.15, 0.85, mix(a[5], b[5], w))
                * (1.0 - 0.4 * humidity)
                * (1.0 - clear)
                * (1.0 - rain),
            storm: (rain * 0.75).max(thunder),
            speed: (2.5 + 7.5 * wind * wind) * (1.0 + 0.8 * rain + 0.6 * thunder),
            wind: normalize_wind([mix(ax, bx, w), mix(az, bz, w)], [1.0, 0.0]),
        }
    }

    fn towards(self, target: Self, dt: f32) -> Self {
        let f = 1.0 - (-dt / 4.0).exp();
        let coverage = mix(self.coverage, target.coverage, f);
        Self {
            coverage: if target.coverage == 0.0 && coverage < 0.0001 {
                0.0
            } else {
                coverage
            },
            kind: mix(self.kind, target.kind, f),
            cirrus: mix(self.cirrus, target.cirrus, f),
            alto: mix(self.alto, target.alto, f),
            storm: mix(self.storm, target.storm, f),
            speed: mix(self.speed, target.speed, f),
            wind: normalize_wind(
                std::array::from_fn(|i| mix(self.wind[i], target.wind[i], f)),
                self.wind,
            ),
        }
    }
}

struct ShadowProjection {
    center: [f64; 2],
    light: [f32; 3],
    height: f32,
}

fn lighting_target(
    device: &wgpu::Device,
    label: &'static str,
    width: u32,
    height: u32,
    format: wgpu::TextureFormat,
) -> wgpu::TextureView {
    device
        .create_texture(&wgpu::TextureDescriptor {
            label: Some(label),
            size: wgpu::Extent3d {
                width,
                height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::RENDER_ATTACHMENT,
            texture_binding_view_dimension: None,
            view_formats: &[],
        })
        .create_view(&Default::default())
}

fn raw_view(view: &wgpu::TextureView) -> Option<*mut c_void> {
    // Release each guard before taking another or borrowing the command encoder.
    let guard = unsafe { view.as_hal::<Metal>() }?;
    Some(guard.raw_handle() as *const _ as *mut c_void)
}

pub struct Clouds {
    raw: NonNull<c_void>,
    previous: Option<Previous>,
    index: u32,
    weather: Weather,
    biome_humidity: f32,
    rain_memory: f32,
    drift: [[f64; 2]; 3],
    shadow_projection: Option<ShadowProjection>,
    shadow: wgpu::TextureView,
    domes: [wgpu::TextureView; 2],
    dome_updates: u32,
    dome_index: usize,
    history: Option<[wgpu::TextureView; 2]>,
    history_index: usize,
    initialized: bool,
}

// The renderer serializes encoding through &mut self. The bridge's completion
// callback only releases the resources captured by the command buffer.
unsafe impl Send for Clouds {}
unsafe impl Sync for Clouds {}

impl Drop for Clouds {
    fn drop(&mut self) {
        unsafe { hz_clouds_free(self.raw.as_ptr()) }
    }
}

impl Clouds {
    pub fn new(device: &wgpu::Device) -> Result<Self, String> {
        let source = CString::new(crate::sources::clouds())
            .map_err(|e| e.to_string())?;
        let mut error = [0 as c_char; 4096];
        let raw = {
            let hal = unsafe { device.as_hal::<Metal>() }.ok_or("Not a Metal device")?;
            let device = std::ptr::from_ref(&**hal.raw_device()) as *mut c_void;
            NonNull::new(unsafe {
                hz_clouds_new(device, source.as_ptr(), error.as_mut_ptr(), error.len())
            })
        }
        .ok_or_else(|| {
            unsafe { CStr::from_ptr(error.as_ptr()) }
                .to_string_lossy()
                .into_owned()
        })?;
        Ok(Self {
            raw,
            previous: None,
            index: 0,
            weather: Weather::target(0.0, 0.0, 0.0, 0.0, 0.0, 0.6, 0.0),
            biome_humidity: 0.6,
            rain_memory: 0.0,
            drift: [[0.0; 2]; 3],
            shadow_projection: None,
            shadow: lighting_target(
                device,
                "Metal cloud shadow",
                256,
                256,
                wgpu::TextureFormat::R16Float,
            ),
            domes: ["Metal cloud dome A", "Metal cloud dome B"].map(|label| {
                lighting_target(device, label, 128, 64, wgpu::TextureFormat::Rgba16Float)
            }),
            dome_updates: 0,
            dome_index: 0,
            history: None,
            history_index: 0,
            initialized: false,
        })
    }

    pub fn coverage(&self) -> Option<f32> {
        self.previous.map(|_| self.weather.coverage)
    }

    pub fn invalidate(&mut self) {
        self.previous = None;
    }

    /// Produce the lighting textures before terrain. The same cloud parameters
    /// drive the screen march later in the frame.
    pub fn prepare(
        &mut self,
        device: &wgpu::Device,
        prefix: &mut wgpu::CommandEncoder,
        sky_lut: &wgpu::TextureView,
        frame: &CloudFrame<'_>,
    ) -> Result<(PreparedClouds, wgpu::CommandBuffer), String> {
        let [width, height] = frame.screen;
        let settings = frame.settings;
        let tier = settings.tier.min(3);
        let checker = [3, 3, 2, 2][tier];
        let history_scale = [0.40, 0.45, 0.50, 0.67][tier];
        let vp = Mat4::from_cols_array_2d(&frame.view_proj);
        if width == 0 || height == 0 || !vp.is_finite() || vp.determinant().abs() < 1.0e-10 {
            return Err("Invalid view for Metal clouds".into());
        }
        let jitter = Vec3::new(-frame.jitter[0], -frame.jitter[1], 0.0);
        // mcopt expresses screen UV with clip Y increasing down. Flip the clip-space
        // row consistently for the march, history reprojection and depth reconstruction.
        let flip = Mat4::from_diagonal(Vec4::new(1.0, -1.0, 1.0, 1.0));
        let no_jitter = flip * Mat4::from_translation(jitter) * vp;
        let current = Previous {
            no_jitter,
            time: Instant::now(),
            camera: frame.camera,
            screen: frame.screen,
            ticks: frame.day_ticks,
            exposure_space: frame.linear,
        };
        let previous = self.previous.unwrap_or(current);
        let delta = Vec3::from_array(std::array::from_fn(|i| {
            (current.camera[i] - previous.camera[i]) as f32
        }));
        let dt = current.time.duration_since(previous.time).as_secs_f32();
        let snap = self.previous.is_none()
            || delta.length_squared() > 64.0 * 64.0
            || dt > 1.0
            || (current.ticks - previous.ticks).abs() > 80.0;
        let reset = snap
            || current.screen != previous.screen
            || current.exposure_space != previous.exposure_space;
        let base = if frame.cloud_height.is_finite() && frame.cloud_height > 0.0 {
            frame.cloud_height + 8.0
        } else {
            200.0
        };
        let rain = frame.rain.clamp(0.0, 1.0);
        let thunder = frame.thunder.clamp(0.0, 1.0);
        let biome_humidity = if snap {
            frame.biome_humidity
        } else {
            mix(
                self.biome_humidity,
                frame.biome_humidity,
                1.0 - (-dt / 45.0).exp(),
            )
        };
        let rain_memory = if snap {
            rain
        } else {
            rain.max(self.rain_memory - dt / 150.0)
        };
        let mut target = Weather::target(
            frame.day_ticks,
            rain,
            thunder,
            settings.coverage,
            settings.clear_days,
            biome_humidity,
            rain_memory,
        );
        target.speed *= settings.wind;
        if !settings.cirrus {
            target.cirrus = 0.0;
        }
        let weather = if snap {
            target
        } else {
            self.weather.towards(target, dt)
        };
        let step = weather
            .wind
            .map(|v| v * weather.speed * if snap { 0.0 } else { dt });
        let mut drift = self.drift;
        for ((lane, speed), period) in drift.iter_mut().zip([1.0, 0.82, 1.7]).zip([
            WEATHER_PERIOD,
            NOISE_PERIOD,
            WEATHER_PERIOD,
        ]) {
            for i in 0..2 {
                lane[i] = (lane[i] + f64::from(step[i]) * speed) % (64.0 * period);
            }
        }
        let camera_y = frame.camera[1] as f32;
        let wrap = |v: f64, period: f64| v.rem_euclid(period) as f32;
        let xz = |i: usize| [frame.camera[0] + drift[i][0], frame.camera[2] + drift[i][1]];
        let [wx, wz] = xz(0);
        let [nx, nz] = xz(1);
        let [cx, cz] = xz(2);
        let (sa, ca) = 0.52_f64.sin_cos();
        // ShadeFrame's packed float4s at 480 and 528 are the sun and active light.
        // SceneSky owns the full initialized array for the duration of the borrow.
        let (sun, shadow) = unsafe {
            let ptr = frame.sky.as_ptr();
            let vector = |at| [*ptr.add(at), *ptr.add(at + 1), *ptr.add(at + 2)];
            (vector(120), vector(132))
        };
        let sun_lit = sun[1] > -0.1;
        let light_dir = if sun_lit { sun } else { sun.map(|v| -v) };
        let update_shadow = reset || self.shadow_projection.is_none() || self.index % 4 == 3;
        let projection = if update_shadow {
            let height = base + 0.35 * settings.thickness;
            let light = [shadow[0], shadow[1].max(0.05), shadow[2]];
            let texel = f64::from(SHADOW_EXTENT) / 256.0;
            let center = [0, 2].map(|axis| {
                let at_layer =
                    frame.camera[axis] + f64::from(light[axis] / light[1] * (height - camera_y));
                (at_layer / texel).floor() * texel
            });
            self.shadow_projection.insert(ShadowProjection {
                center,
                light,
                height,
            })
        } else {
            self.shadow_projection.as_ref().unwrap()
        };
        let shift = [
            (projection.center[0] - frame.camera[0]) as f32,
            (projection.center[1] - frame.camera[2]) as f32,
        ];
        let slope = [
            projection.light[0] / projection.light[1],
            projection.light[2] / projection.light[1],
        ];
        let strength =
            settings.shadow_strength * smoothstep(0.04, 0.18, shadow[1]) * settings.opacity;
        let dome_updates = if reset { 0 } else { self.dome_updates };
        let update_dome = settings.reflected && (reset || self.index % [8, 8, 4, 4][tier] == 1);
        let dome_index = self.dome_index ^ usize::from(update_dome);
        let [hw, hh] = frame.screen.map(|v| {
            ((v as f32 * history_scale).round() as u32)
                .max(16)
                .next_multiple_of(checker) as f32
        });
        let history_reset = self.history.as_ref().is_none_or(|[first, _]| {
            first.texture().width() != hw as u32 || first.texture().height() != hh as u32
        });
        if history_reset {
            self.history = Some(
                ["Metal cloud history A", "Metal cloud history B"].map(|label| {
                    lighting_target(
                        device,
                        label,
                        hw as u32,
                        hh as u32,
                        wgpu::TextureFormat::Rgba16Float,
                    )
                }),
            );
        }
        let history = self.history.as_ref().unwrap();
        let history_index = self.history_index ^ 1;
        let reset = reset || history_reset;
        let [mw, mh] = [hw / checker as f32, hh / checker as f32];
        let order: &[u32] = if checker == 3 {
            &[0, 7, 5, 2, 6, 4, 8, 3, 1]
        } else {
            &[0, 3, 1, 2]
        };
        let slot = order[self.index as usize % order.len()];
        let low_sun = if sun_lit {
            1.0 - smoothstep(0.03, 0.30, sun[1])
        } else {
            0.0
        };
        let closed = smoothstep(1.0, 1.35, weather.coverage);
        let wet = rain.max(thunder).max(0.68 * smoothstep(0.13, 0.9, rain_memory));
        let wet = wet * smoothstep(0.02, 0.14, wet);
        let aerial =
            (6000.0 + 3000.0 * rain) * (1.0 - 0.65 * rain * (1.0 - closed)) * (1.0 + 1.5 * low_sun);
        let fov_y = 2.0 * (1.0 / vp.row(1).truncate().length().max(1.0e-3)).atan();
        let params = Params {
            inverse: no_jitter.inverse().to_cols_array(),
            previous: (previous.no_jitter * Mat4::from_translation(delta)).to_cols_array(),
            size: [hw, hh, mw, mh],
            frame: [
                (slot % checker) as f32,
                (slot / checker) as f32,
                u32::from(reset) as f32,
                if checker == 2 { 12.0 } else { 10.0 },
            ],
            layer: [base, base + settings.thickness, camera_y, 1.0 / 80000.0],
            shape: [
                weather.coverage,
                weather.kind,
                0.15 * settings.density * (1.0 + 0.6 * weather.storm),
                0.78,
            ],
            origin: [
                wrap(wx, WEATHER_PERIOD),
                wrap(wz, WEATHER_PERIOD),
                wrap(nx, NOISE_PERIOD),
                wrap(nz, NOISE_PERIOD),
            ],
            wind: [step[0], step[1], weather.cirrus, weather.storm],
            light: [0.0, 0.0, 0.0, u32::from(sun_lit) as f32],
            light_dir: [light_dir[0], light_dir[1], light_dir[2], 0.0],
            ambient_top: [0.0, 0.0, 0.0, 0.96 - 0.3 * weather.storm],
            ambient_bottom: [0.0, 0.0, 0.0, 0.9],
            march: [
                [20.0, 20.0, 40.0, 56.0][tier],
                [3.0, 3.0, 4.0, 5.0][tier],
                12000.0,
                aerial,
            ],
            cirrus: [
                base + 900.0,
                0.45,
                wrap(cx * ca + cz * sa, WEATHER_PERIOD),
                wrap(-cx * sa + cz * ca, WEATHER_PERIOD),
            ],
            shadow: [SHADOW_EXTENT, projection.height, shift[0], shift[1]],
            look: [
                0.4 + 0.4 * weather.storm,
                0.12 * (1.0 - closed),
                0.8,
                settings.opacity,
            ],
            dome: [
                (dome_updates & 0xffff) as f32,
                0.25,
                // Average the first marches before settling into the normal history blend.
                0.15_f32.max(1.0 / (dome_updates as f32 + 1.0)),
                [8.0, 10.0, 12.0, 16.0][tier],
            ],
            misc: [(self.index & 0xffff) as f32, 4.0, 57.0, 0.6],
            wind_dir: [
                ca as f32,
                sa as f32,
                checker as f32,
                fov_y * checker as f32 / hh,
            ],
            shadow_dir: [
                projection.light[0],
                projection.light[1],
                projection.light[2],
                MODE_BITS,
            ],
            art: [
                0.68 - 0.15 * low_sun,
                0.48,
                0.12 * (1.0 + 1.5 * thunder),
                0.0,
            ],
            shear: [
                weather.wind[0] * (25.0 + 3.0 * weather.speed),
                weather.wind[1] * (25.0 + 3.0 * weather.speed),
                2.5,
                0.5,
            ],
            art2: [1.0, 1.0, 1.0, 0.0],
            alto: [
                weather.alto * settings.altocumulus.clamp(0.0, 2.0),
                base + settings.thickness + 600.0,
                40.0,
                0.035 * settings.density,
            ],
            art3: [0.0, 1.0, 1.0, 48.0],
            alto_shape: [4.0, 0.6, 0.8, 0.8],
            horizon: [0.0, 1.0, 0.0, 1.0],
            look2: [1.0, 0.0, 0.0, 1.0],
            // CloudConfig defaults. Both optional high layers start disabled.
            sheet_shade: [0.0, 3.0, 160.0, 0.0],
            cirrus2: [1.0, 0.4, 1.0, 1.0],
            astr: [0.0, base + 450.0, 1.8, 1.0],
            astr2: [2.0, 0.5, 0.0, 0.27],
            storm: [
                settings.storm_deck * wet,
                settings.storm_horizon * wet * closed,
                thunder,
                settings.storm_cells * smoothstep(0.0, 1.0, thunder),
            ],
        };
        let composite = Composite {
            inverse: (flip * vp).inverse().to_cols_array(),
            no_jitter: no_jitter.to_cols_array(),
            viewport: [
                1.0 / width as f32,
                1.0 / height as f32,
                frame.exposure,
                u32::from(frame.linear) as f32,
            ],
        };
        let surface = [
            [
                1.0 / SHADOW_EXTENT,
                -slope[0] / SHADOW_EXTENT,
                0.0,
                (slope[0] * (projection.height - camera_y) - shift[0]) / SHADOW_EXTENT + 0.5,
            ],
            [
                0.0,
                -slope[1] / SHADOW_EXTENT,
                1.0 / SHADOW_EXTENT,
                (slope[1] * (projection.height - camera_y) - shift[1]) / SHADOW_EXTENT + 0.5,
            ],
            [
                base - camera_y,
                base + settings.thickness - camera_y,
                strength,
                u32::from(settings.reflected) as f32,
            ],
        ];
        let lut = raw_view(sky_lut).ok_or("Not a Metal sky LUT view")?;
        let shadow_map = raw_view(&self.shadow).ok_or("Not a Metal cloud shadow view")?;
        let previous_dome =
            raw_view(&self.domes[self.dome_index]).ok_or("Not a Metal cloud dome view")?;
        let next_dome = raw_view(&self.domes[dome_index]).ok_or("Not a Metal cloud dome view")?;
        if !self.initialized || history_reset {
            // Let wgpu initialize its textures before the first direct Metal write,
            // so their first material read cannot clear the newly produced maps.
            let maps = [&self.shadow, &self.domes[0], &self.domes[1]];
            for view in maps
                .into_iter()
                .filter(|_| !self.initialized)
                .chain(history.iter().filter(|_| history_reset))
            {
                drop(prefix.begin_render_pass(&wgpu::RenderPassDescriptor {
                    label: Some("Initialize Metal cloud lighting"),
                    color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                        view,
                        resolve_target: None,
                        depth_slice: None,
                        ops: wgpu::Operations {
                            load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                            store: wgpu::StoreOp::Store,
                        },
                    })],
                    ..Default::default()
                }));
            }
        }
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("Original Metal cloud lighting"),
        });
        let ok = unsafe {
            encoder.as_hal_mut::<Metal, _, _>(|encoder| {
                let Some(cb) = encoder.and_then(|e| e.raw_command_buffer()) else {
                    return false;
                };
                let target = |update, map| if update { map } else { std::ptr::null_mut() };
                hz_clouds_prepare(
                    self.raw.as_ptr(),
                    cb as *const _ as *mut c_void,
                    lut,
                    frame.sky.as_ptr(),
                    &params,
                    size_of::<Params>(),
                    target(update_shadow, shadow_map),
                    target(update_dome, previous_dome),
                    target(update_dome, next_dome),
                ) != 0
            })
        };
        if !ok {
            self.invalidate();
            return Err("Native Metal cloud lighting encoding failed".into());
        }
        self.initialized = true;
        self.previous = Some(current);
        self.weather = weather;
        self.biome_humidity = biome_humidity;
        self.rain_memory = rain_memory;
        self.drift = drift;
        self.index = self.index.wrapping_add(1);
        self.dome_index = dome_index;
        self.dome_updates = dome_updates.wrapping_add(u32::from(update_dome));
        Ok((
            PreparedClouds {
                composite,
                screen: frame.screen,
                reset,
                previous_history: history[self.history_index].clone(),
                history_index,
                shadow: self.shadow.clone(),
                dome: self.domes[dome_index].clone(),
                history: history[history_index].clone(),
                view_proj_no_jitter: no_jitter.to_cols_array_2d(),
                surface,
            },
            encoder.finish(),
        ))
    }

    /// Composite the screen history between opaque and translucent terrain.
    pub fn record(
        &mut self,
        device: &wgpu::Device,
        scene: &wgpu::TextureView,
        depth: &wgpu::TextureView,
        sky_lut: &wgpu::TextureView,
        sky: &SceneSky,
        prepared: &PreparedClouds,
    ) -> Result<wgpu::CommandBuffer, String> {
        let [width, height] = prepared.screen;
        let scene = raw_view(scene).ok_or("Not a Metal scene view")?;
        let depth = raw_view(depth).ok_or("Not a Metal depth view")?;
        let lut = raw_view(sky_lut).ok_or("Not a Metal sky LUT view")?;
        let previous_history =
            raw_view(&prepared.previous_history).ok_or("Not a Metal cloud history view")?;
        let next_history = raw_view(&prepared.history).ok_or("Not a Metal cloud history view")?;
        let mut encoder = device.create_command_encoder(&wgpu::CommandEncoderDescriptor {
            label: Some("Original Metal volumetric clouds"),
        });
        let ok = unsafe {
            encoder.as_hal_mut::<Metal, _, _>(|encoder| {
                let Some(cb) = encoder.and_then(|e| e.raw_command_buffer()) else {
                    return false;
                };
                hz_clouds_encode(
                    self.raw.as_ptr(),
                    cb as *const _ as *mut c_void,
                    scene,
                    depth,
                    lut,
                    previous_history,
                    next_history,
                    sky.as_ptr(),
                    &prepared.composite,
                    width,
                    height,
                    u32::from(prepared.reset),
                    prepared.history_index as u32,
                ) != 0
            })
        };
        if !ok {
            self.invalidate();
            return Err("Native Metal cloud pass encoding failed".into());
        }
        self.history_index = prepared.history_index;
        Ok(encoder.finish())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_rain_closes_the_deck_and_clear_days_stay_open() {
        let ticks = 24000.0 * 8.0 + 6000.0;
        let dry = Weather::target(ticks, 0.0, 0.0, 0.0, 1.0, 0.6, 0.0);
        let wet = Weather::target(ticks, 1.0, 1.0, 0.0, 1.0, 0.6, 1.0);
        let after = Weather::target(ticks, 0.0, 0.0, 0.0, 1.0, 0.6, 1.0);
        assert!(dry.coverage <= 0.12 && dry.alto == 0.0);
        assert!(wet.coverage > 1.35 && wet.kind > 0.8);
        assert!(after.coverage < 1.0 && after.coverage > 0.9);
    }
}
