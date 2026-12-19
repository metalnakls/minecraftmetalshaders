//! Depth history and two-layer in-scattering for the bundled Metal shader.
use glam::{DVec3, Mat4};
use std::time::{Duration, Instant};
use wgpu::util::DeviceExt;

const HALF: wgpu::TextureFormat = wgpu::TextureFormat::Rgba16Float;

pub struct Rays {
    history: [wgpu::TextureView; 2],
    scatter: [wgpu::TextureView; 2],
    resolve: wgpu::RenderPipeline,
    march: wgpu::RenderPipeline,
    compose: wgpu::RenderPipeline,
    format: wgpu::TextureFormat,
    slot: usize,
    last: Option<(Mat4, DVec3, Instant)>,
}

pub use horizon_native_metal_bloom::RayInputs as Inputs;

fn texture(device: &wgpu::Device, size: wgpu::Extent3d, label: &str) -> wgpu::TextureView {
    device
        .create_texture(&wgpu::TextureDescriptor {
            label: Some(label),
            size,
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: HALF,
            usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::RENDER_ATTACHMENT,
            texture_binding_view_dimension: None,
            view_formats: &[],
        })
        .create_view(&Default::default())
}

fn target(format: wgpu::TextureFormat) -> wgpu::ColorTargetState {
    wgpu::ColorTargetState {
        format,
        blend: None,
        write_mask: wgpu::ColorWrites::ALL,
    }
}

impl Rays {
    fn targets(
        device: &wgpu::Device,
        size: wgpu::Extent3d,
    ) -> ([wgpu::TextureView; 2], [wgpu::TextureView; 2]) {
        let half = wgpu::Extent3d {
            width: size.width.div_ceil(2),
            height: size.height.div_ceil(2),
            ..size
        };
        (
            std::array::from_fn(|_| texture(device, size, "God rays depth layers")),
            std::array::from_fn(|_| texture(device, half, "God rays in-scattering")),
        )
    }

    fn new(device: &wgpu::Device, size: wgpu::Extent3d, format: wgpu::TextureFormat) -> Self {
        let (history, scatter) = Self::targets(device, size);
        let module = device.create_shader_module(wgpu::ShaderModuleDescriptor { label: Some("Metal rays"), source: wgpu::ShaderSource::Wgsl(include_str!("../shaders/metal_rays.wgsl").into()) });
        let pipeline = |entry: &str, targets: &[Option<wgpu::ColorTargetState>]| {
            device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
                label: Some(entry),
                layout: None,
                vertex: wgpu::VertexState {
                    module: &module,
                    entry_point: Some("triangle"),
                    compilation_options: Default::default(),
                    buffers: &[],
                },
                primitive: Default::default(),
                depth_stencil: None,
                multisample: Default::default(),
                fragment: Some(wgpu::FragmentState {
                    module: &module,
                    entry_point: Some(entry),
                    compilation_options: Default::default(),
                    targets,
                }),
                multiview_mask: None,
                cache: None,
            })
        };
        let mut blend = target(format);
        blend.blend = Some(wgpu::BlendState::PREMULTIPLIED_ALPHA_BLENDING);
        blend.write_mask = wgpu::ColorWrites::COLOR;
        Self {
            history,
            scatter,
            resolve: pipeline("resolve_depth", &[Some(target(HALF))]),
            march: pipeline("march", &[Some(target(HALF)), Some(target(HALF))]),
            compose: pipeline("composite", &[Some(blend)]),
            format,
            slot: 0,
            last: None,
        }
    }

    pub fn record(
        state: &mut Option<Self>,
        device: &wgpu::Device,
        encoder: &mut wgpu::CommandEncoder,
        input: Inputs<'_>,
        format: wgpu::TextureFormat,
    ) {
        let size = input.depth.texture().size();
        if state.as_ref().is_none_or(|s| s.format != format) {
            *state = Some(Self::new(device, size, format));
        }
        let this = state.as_mut().unwrap();
        if this.history[0].texture().size() != size {
            (this.history, this.scatter) = Self::targets(device, size);
            this.last = None;
        }
        let now = Instant::now();
        let previous = this.last.filter(|(_, cam, time)| {
            now.duration_since(*time) < Duration::from_secs(1) && cam.distance(input.camera) < 32.
        });
        let reprojection = previous.map_or(input.projection, |(vp, camera, _)| {
            vp * Mat4::from_translation((input.camera - camera).as_vec3())
        });
        let mut data = [[0f32; 4]; 19];
        data[0..4].copy_from_slice(&input.projection.inverse().to_cols_array_2d());
        data[4..8].copy_from_slice(&reprojection.to_cols_array_2d());
        data[8..12].copy_from_slice(&input.shadow_projection.to_cols_array_2d());
        data[12] = [
            input.camera.y as f32,
            input.strength,
            input.rain,
            input.density,
        ];
        data[13] = input.sun.extend(input.distortion).to_array();
        data[14] = input
            .radiance
            .extend(f32::from(previous.is_some()))
            .to_array();
        if let Some((_, projection)) = input.cloud {
            data[15..18].copy_from_slice(&projection);
        }
        data[18][0] = f32::from(input.jittered);
        let u = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("God rays frame"),
            contents: bytemuck::cast_slice(&data),
            usage: wgpu::BufferUsages::UNIFORM,
        });
        let run = |encoder: &mut wgpu::CommandEncoder,
                   pipeline: &wgpu::RenderPipeline,
                   reads: &[(u32, &wgpu::TextureView)],
                   outputs: &[&wgpu::TextureView],
                   load| {
            let mut entries = vec![wgpu::BindGroupEntry {
                binding: 0,
                resource: u.as_entire_binding(),
            }];
            entries.extend(reads.iter().map(|(binding, v)| wgpu::BindGroupEntry {
                binding: *binding,
                resource: wgpu::BindingResource::TextureView(v),
            }));
            let bind = device.create_bind_group(&wgpu::BindGroupDescriptor {
                label: Some("God rays inputs"),
                layout: &pipeline.get_bind_group_layout(0),
                entries: &entries,
            });
            let attachments: Vec<_> = outputs
                .iter()
                .map(|v| {
                    Some(wgpu::RenderPassColorAttachment {
                        view: v,
                        depth_slice: None,
                        resolve_target: None,
                        ops: wgpu::Operations {
                            load,
                            store: wgpu::StoreOp::Store,
                        },
                    })
                })
                .collect();
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("Two-layer god rays"),
                color_attachments: &attachments,
                ..Default::default()
            });
            pass.set_pipeline(pipeline);
            pass.set_bind_group(0, &bind, &[]);
            pass.draw(0..3, 0..1);
        };
        let clear = wgpu::LoadOp::Clear(wgpu::Color::TRANSPARENT);
        let next = this.slot ^ 1;
        run(
            encoder,
            &this.resolve,
            &[(1, input.depth), (2, &this.history[this.slot])],
            &[&this.history[next]],
            clear,
        );
        run(
            encoder,
            &this.march,
            &[
                (3, input.shadow),
                (4, &this.history[next]),
                (7, input.cloud.map_or(&this.history[this.slot], |(v, _)| v)),
            ],
            &[&this.scatter[0], &this.scatter[1]],
            clear,
        );
        run(
            encoder,
            &this.compose,
            &[
                (4, &this.history[next]),
                (5, &this.scatter[0]),
                (6, &this.scatter[1]),
            ],
            &[input.scene],
            wgpu::LoadOp::Load,
        );
        this.slot = next;
        this.last = Some((input.projection, input.camera, now));
    }
}

#[derive(Default)]
pub struct Pass(Option<Rays>);

impl horizon_native_metal_bloom::Rays for Pass {
    fn record(&mut self, device: &wgpu::Device, encoder: &mut wgpu::CommandEncoder,
              input: Inputs<'_>, format: wgpu::TextureFormat) {
        Rays::record(&mut self.0, device, encoder, input, format);
    }
}
