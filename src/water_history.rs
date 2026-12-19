//! Water reflection reprojection and the view-direction cache from mcopt-shade dd32304.

use crate::{WaterReflectionFrame, WaterReflectionSettings, WATER_REFLECTION_BYTES};

struct HistoryTargets {
    views: [wgpu::TextureView; 2],
    index: usize,
}

impl HistoryTargets {
    fn new(device: &wgpu::Device, size: [u32; 2], label: &str, usage: wgpu::TextureUsages) -> Self {
        Self {
            views: std::array::from_fn(|_| target(device, size, label, usage)),
            index: 0,
        }
    }

    fn resize(
        &mut self,
        device: &wgpu::Device,
        size: [u32; 2],
        label: &str,
        usage: wgpu::TextureUsages,
    ) -> bool {
        let texture = self.views[0].texture();
        if [texture.width(), texture.height()] == size {
            return false;
        }
        *self = Self::new(device, size, label, usage);
        true
    }
}

pub struct WaterHistory {
    pub uniform: wgpu::Buffer,
    capture_pipeline: wgpu::RenderPipeline,
    panorama_pipeline: wgpu::RenderPipeline,
    frame: wgpu::Buffer,
    dummy_sample: wgpu::TextureView,
    dummy_write: wgpu::TextureView,
    scene: Option<wgpu::TextureView>,
    reflections: Option<HistoryTargets>,
    panorama: Option<HistoryTargets>,
    previous: Option<([f64; 3], i32)>,
    captured: bool,
    previous_history_on: bool,
    active: bool,
    panorama_update: bool,
    panorama_frames: u32,
    panorama_counter: u32,
    panorama_anchor: [f64; 3],
    since_water: u32,
}

fn target(
    device: &wgpu::Device,
    size: [u32; 2],
    label: &str,
    usage: wgpu::TextureUsages,
) -> wgpu::TextureView {
    device
        .create_texture(&wgpu::TextureDescriptor {
            label: Some(label),
            size: wgpu::Extent3d {
                width: size[0],
                height: size[1],
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba16Float,
            usage,
            texture_binding_view_dimension: None,
            view_formats: &[],
        })
        .create_view(&Default::default())
}

const TARGET_USAGE: wgpu::TextureUsages = wgpu::TextureUsages::RENDER_ATTACHMENT
    .union(wgpu::TextureUsages::TEXTURE_BINDING)
    .union(wgpu::TextureUsages::COPY_SRC);
const HISTORY_USAGE: wgpu::TextureUsages = TARGET_USAGE.union(wgpu::TextureUsages::STORAGE_BINDING);
const PANORAMA_SIZE: [u32; 2] = [2048, 512];
const FRAME_BYTES: u64 = size_of::<horizon_shader_api::Frame>() as u64;


impl WaterHistory {
    pub fn new(device: &wgpu::Device, shader: &wgpu::ShaderModule, frame: &wgpu::Buffer) -> Self {
        let uniform = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("Metal water reflection history parameters"),
            size: WATER_REFLECTION_BYTES,
            usage: wgpu::BufferUsages::UNIFORM
                | wgpu::BufferUsages::COPY_DST
                | wgpu::BufferUsages::COPY_SRC,
            mapped_at_creation: false,
        });
        let pipeline = |entry: &str, capture: bool| {
            let sampled = |binding, sample_type| wgpu::BindGroupLayoutEntry {
                binding,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type,
                    view_dimension: wgpu::TextureViewDimension::D2,
                    multisampled: false,
                },
                count: None,
            };
            let buffer = |binding, bytes| wgpu::BindGroupLayoutEntry {
                binding,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: wgpu::BufferSize::new(bytes),
                },
                count: None,
            };
            let mut entries = vec![
                sampled(
                    0,
                    wgpu::TextureSampleType::Float {
                        filterable: !capture,
                    },
                ),
                sampled(
                    1,
                    if capture {
                        wgpu::TextureSampleType::Depth
                    } else {
                        wgpu::TextureSampleType::Float { filterable: true }
                    },
                ),
                buffer(2, FRAME_BYTES),
            ];
            if !capture {
                entries.push(buffer(3, WATER_REFLECTION_BYTES));
            }
            let group = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                label: Some(entry),
                entries: &entries,
            });
            let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some(entry),
                bind_group_layouts: &[Some(&group)],
                ..Default::default()
            });
            device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some(entry),
                layout: Some(&layout),
                vertex: wgpu::VertexState {
                    module: shader,
                    entry_point: Some("hz_surface_quad"),
                    compilation_options: Default::default(),
                    buffers: &[],
                },
                fragment: Some(wgpu::FragmentState {
                    module: shader,
                    entry_point: Some(entry),
                    compilation_options: Default::default(),
                    targets: &[Some(wgpu::TextureFormat::Rgba16Float.into())],
                }),
                primitive: Default::default(),
                depth_stencil: None,
                multisample: Default::default(),
                multiview_mask: None,
                cache: None,
            })
        };
        Self {
            uniform,
            capture_pipeline: pipeline("hz_water_capture", true),
            panorama_pipeline: pipeline("hz_water_panorama", false),
            frame: frame.clone(),
            dummy_sample: target(
                device,
                [1, 1],
                "Disabled Metal water reflection input",
                TARGET_USAGE,
            ),
            dummy_write: target(
                device,
                [1, 1],
                "Disabled Metal water reflection output",
                HISTORY_USAGE,
            ),
            scene: None,
            reflections: None,
            panorama: None,
            previous: None,
            captured: false,
            previous_history_on: false,
            active: false,
            panorama_update: false,
            panorama_frames: 0,
            panorama_counter: 0,
            panorama_anchor: [0.0; 3],
            since_water: 600,
        }
    }

    pub fn invalidate(&mut self) {
        self.previous = None;
        self.captured = false;
        self.previous_history_on = false;
        self.panorama_frames = 0;
        self.panorama_counter = 0;
        self.panorama_update = false;
        self.since_water = 600;
    }

    pub fn prepare(
        &mut self,
        device: &wgpu::Device,
        queue: &wgpu::Queue,
        input: WaterReflectionFrame,
        settings: WaterReflectionSettings,
    ) {
        let history_on = input.taa && !input.underwater && settings.history > 0.0;
        let panorama_on =
            input.taa && !input.underwater && input.dimension != -1 && settings.panorama > 0.0;
        let temporal_on = input.taa && !input.underwater && settings.temporal > 0.0;
        self.active = history_on || panorama_on || temporal_on;
        let delta = |a: [f64; 3], b: [f64; 3]| std::array::from_fn(|i| (a[i] - b[i]) as f32);
        let distance = |d: [f32; 3]| d.into_iter().map(f32::abs).sum::<f32>();
        let scene_resized = self
            .scene
            .as_ref()
            .is_none_or(|v| [v.texture().width(), v.texture().height()] != input.size);
        let previous = self.previous.filter(|&(camera, dimension)| {
            !input.paused
                && dimension == input.dimension
                && distance(delta(input.camera, camera)) <= 16.0
        });
        let previous_valid = self.captured && previous.is_some() && !scene_resized;
        let previous_camera = previous.map_or(input.camera, |(camera, _)| camera);
        let mut keep_reflection = previous_valid && self.previous_history_on;
        let mut mode = [0.0; 4];
        if history_on {
            let histories = self.reflections.get_or_insert_with(|| {
                HistoryTargets::new(
                    device,
                    input.size,
                    "Metal reflection history",
                    HISTORY_USAGE,
                )
            });
            keep_reflection &= !histories.resize(
                device,
                input.size,
                "Metal reflection history",
                HISTORY_USAGE,
            );
            histories.index ^= 1;
            mode = [
                settings.history,
                f32::from(u8::from(keep_reflection)),
                if histories.index == 1 { 1.0 } else { -1.0 },
                settings.clamp_box,
            ];
        } else {
            self.reflections = None;
        }
        self.previous_history_on = history_on;
        if self.active && scene_resized {
            self.scene = Some(target(
                device,
                input.size,
                "Metal previous world color and depth",
                TARGET_USAGE,
            ));
        } else if !self.active {
            self.scene = None;
        }
        let mut move_params = [0.0; 4];
        let mut panorama_params = [0.0; 4];
        self.panorama_update = false;
        if panorama_on {
            let pano = self.panorama.get_or_insert_with(|| {
                HistoryTargets::new(device, PANORAMA_SIZE, "Metal water panorama", TARGET_USAGE)
            });
            let eye_move = delta(previous_camera, self.panorama_anchor);
            let reset = !previous_valid || self.panorama_frames == 0 || distance(eye_move) > 16.0;
            if reset {
                self.panorama_frames = 0;
            }
            self.since_water = if input.water_visible {
                0
            } else {
                self.since_water.saturating_add(1)
            };
            let interval = if self.since_water < 600 {
                settings.panorama_interval.max(1)
            } else {
                12
            };
            if previous_valid
                && (reset
                    || self.panorama_frames < 3
                    || self.panorama_counter.is_multiple_of(interval))
            {
                self.panorama_update = true;
                pano.index ^= 1;
                self.panorama_frames = self.panorama_frames.saturating_add(1);
                self.panorama_anchor = previous_camera;
                move_params = [
                    eye_move[0],
                    eye_move[1],
                    eye_move[2],
                    f32::from(u8::from(reset)),
                ];
            }
            self.panorama_counter = self.panorama_counter.wrapping_add(1);
            if self.panorama_frames >= 3 {
                let shift = delta(input.camera, self.panorama_anchor);
                panorama_params = [shift[0], shift[1], shift[2], settings.panorama];
            }
        } else {
            self.panorama = None;
            self.panorama_frames = 0;
            self.panorama_counter = 0;
        }
        let params = [
            mode,
            panorama_params,
            move_params,
            [
                settings.panorama_blend,
                f32::from(u8::from(previous_valid)),
                if temporal_on { settings.temporal } else { 0.0 },
                0.0,
            ],
        ];
        let bytes: [u8; WATER_REFLECTION_BYTES as usize] =
            std::array::from_fn(|i| params.as_flattened()[i / 4].to_ne_bytes()[i % 4]);
        queue.write_buffer(&self.uniform, 0, &bytes);
        self.previous = Some((input.camera, input.dimension));
        self.captured = false;
    }

    /// Panorama, previous reflection, reflection write target, previous scene.
    pub fn views(&self) -> [&wgpu::TextureView; 4] {
        [
            self.panorama
                .as_ref()
                .map_or(&self.dummy_sample, |p| &p.views[p.index]),
            self.reflections
                .as_ref()
                .map_or(&self.dummy_sample, |p| &p.views[p.index ^ 1]),
            self.reflections
                .as_ref()
                .map_or(&self.dummy_write, |p| &p.views[p.index]),
            self.scene.as_ref().unwrap_or(&self.dummy_sample),
        ]
    }

    pub fn before_water(&self, device: &wgpu::Device, encoder: &mut wgpu::CommandEncoder) {
        if let Some(reflections) = &self.reflections {
            // Clear the write target every time it rotates. A pixel uncovered this frame
            // must not retain the matching sign tag from two frames earlier.
            let _clear = pass(
                encoder,
                &reflections.views[reflections.index],
                "Clear refreshed water reflection history",
            );
        }
        if self.panorama_update
            && let (Some(pano), Some(scene)) = (&self.panorama, &self.scene)
        {
            self.draw(
                device,
                encoder,
                &self.panorama_pipeline,
                [&pano.views[pano.index ^ 1], scene],
                &pano.views[pano.index],
                true,
            );
        }
    }

    pub fn capture(
        &mut self,
        device: &wgpu::Device,
        encoder: &mut wgpu::CommandEncoder,
        scene: &wgpu::TextureView,
        depth: &wgpu::TextureView,
    ) {
        if !self.active {
            return;
        }
        let Some(destination) = &self.scene else {
            return;
        };
        let dimensions = |v: &wgpu::TextureView| (v.texture().width(), v.texture().height());
        if dimensions(scene) != dimensions(destination)
            || dimensions(depth) != dimensions(destination)
            || scene.texture().sample_count() != 1
            || depth.texture().sample_count() != 1
            || !scene
                .texture()
                .usage()
                .contains(wgpu::TextureUsages::TEXTURE_BINDING)
            || !depth
                .texture()
                .usage()
                .contains(wgpu::TextureUsages::TEXTURE_BINDING)
        {
            return;
        }
        self.draw(
            device,
            encoder,
            &self.capture_pipeline,
            [scene, depth],
            destination,
            false,
        );
        self.captured = true;
    }

    fn draw(
        &self,
        device: &wgpu::Device,
        encoder: &mut wgpu::CommandEncoder,
        pipeline: &wgpu::RenderPipeline,
        inputs: [&wgpu::TextureView; 2],
        destination: &wgpu::TextureView,
        panorama: bool,
    ) {
        let mut entries = vec![
            wgpu::BindGroupEntry {
                binding: 0,
                resource: wgpu::BindingResource::TextureView(inputs[0]),
            },
            wgpu::BindGroupEntry {
                binding: 1,
                resource: wgpu::BindingResource::TextureView(inputs[1]),
            },
            wgpu::BindGroupEntry {
                binding: 2,
                resource: self.frame.as_entire_binding(),
            },
        ];
        if panorama {
            entries.push(wgpu::BindGroupEntry {
                binding: 3,
                resource: self.uniform.as_entire_binding(),
            });
        }
        let bind = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: None,
            layout: &pipeline.get_bind_group_layout(0),
            entries: &entries,
        });
        let mut pass = pass(encoder, destination, "Metal water reflection cache");
        pass.set_pipeline(pipeline);
        pass.set_bind_group(0, &bind, &[]);
        pass.draw(0..3, 0..1);
    }
}

fn pass<'a>(
    encoder: &'a mut wgpu::CommandEncoder,
    view: &wgpu::TextureView,
    label: &str,
) -> wgpu::RenderPass<'a> {
    encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
        label: Some(label),
        color_attachments: &[Some(wgpu::RenderPassColorAttachment {
            view,
            resolve_target: None,
            depth_slice: None,
            ops: wgpu::Operations {
                load: wgpu::LoadOp::Clear(wgpu::Color::TRANSPARENT),
                store: wgpu::StoreOp::Store,
            },
        })],
        ..Default::default()
    })
}
