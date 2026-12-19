//! GPU wave bakes from the original water module, recorded in Horizon's command encoder.
pub struct WaterBakes {
    pub waves: wgpu::TextureView,
    pub detail: wgpu::TextureView,
    wave_pipeline: wgpu::RenderPipeline,
    detail_pipeline: wgpu::RenderPipeline,
    mip_pipeline: wgpu::RenderPipeline,
    frame: wgpu::BindGroup,
    levels: [Vec<wgpu::TextureView>; 2],
    mip_inputs: [Vec<wgpu::BindGroup>; 2],
}

impl WaterBakes {
    pub fn new(device: &wgpu::Device, shader: &wgpu::ShaderModule, frame: &wgpu::Buffer) -> Self {
        let frame_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("Original water wave frame"),
            entries: &[wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Buffer {
                    ty: wgpu::BufferBindingType::Uniform,
                    has_dynamic_offset: false,
                    min_binding_size: wgpu::BufferSize::new(
                        size_of::<horizon_shader_api::Frame>() as u64
                    ),
                },
                count: None,
            }],
        });
        let mip_layout = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
            label: Some("Original water wave mip input"),
            entries: &[wgpu::BindGroupLayoutEntry {
                binding: 0,
                visibility: wgpu::ShaderStages::FRAGMENT,
                ty: wgpu::BindingType::Texture {
                    sample_type: wgpu::TextureSampleType::Float { filterable: false },
                    view_dimension: wgpu::TextureViewDimension::D2,
                    multisampled: false,
                },
                count: None,
            }],
        });
        let pipeline = |entry, group| {
            let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
                label: Some(entry),
                bind_group_layouts: &[Some(group)],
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
                primitive: Default::default(),
                depth_stencil: None,
                multisample: Default::default(),
                fragment: Some(wgpu::FragmentState {
                    module: shader,
                    entry_point: Some(entry),
                    compilation_options: Default::default(),
                    targets: &[Some(wgpu::ColorTargetState {
                        format: wgpu::TextureFormat::Rgba16Float,
                        blend: None,
                        write_mask: wgpu::ColorWrites::ALL,
                    })],
                }),
                multiview_mask: None,
                cache: None,
            })
        };
        let frame_group = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: Some("Original water wave frame"),
            layout: &frame_layout,
            entries: &[wgpu::BindGroupEntry {
                binding: 0,
                resource: frame.as_entire_binding(),
            }],
        });
        let textures = [512u32, 256].map(|side| {
            device.create_texture(&wgpu::TextureDescriptor {
                label: Some("Original Metal water wave field"),
                size: wgpu::Extent3d {
                    width: side,
                    height: side,
                    depth_or_array_layers: 1,
                },
                mip_level_count: side.ilog2() + 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: wgpu::TextureFormat::Rgba16Float,
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT
                    | wgpu::TextureUsages::TEXTURE_BINDING,
                texture_binding_view_dimension: None,
                view_formats: &[],
            })
        });
        let levels = textures.each_ref().map(|texture| {
            (0..texture.mip_level_count())
                .map(|mip| {
                    texture.create_view(&wgpu::TextureViewDescriptor {
                        base_mip_level: mip,
                        mip_level_count: Some(1),
                        ..Default::default()
                    })
                })
                .collect::<Vec<_>>()
        });
        let mip_inputs = levels.each_ref().map(|levels| {
            levels[..levels.len() - 1]
                .iter()
                .map(|view| {
                    device.create_bind_group(&wgpu::BindGroupDescriptor {
                        label: Some("Original wave mip input"),
                        layout: &mip_layout,
                        entries: &[wgpu::BindGroupEntry {
                            binding: 0,
                            resource: wgpu::BindingResource::TextureView(view),
                        }],
                    })
                })
                .collect()
        });
        Self {
            waves: textures[0].create_view(&Default::default()),
            detail: textures[1].create_view(&Default::default()),
            wave_pipeline: pipeline("hz_water_waves", &frame_layout),
            detail_pipeline: pipeline("hz_water_detail", &frame_layout),
            mip_pipeline: pipeline("hz_water_mip", &mip_layout),
            frame: frame_group,
            levels,
            mip_inputs,
        }
    }

    pub fn record(&self, encoder: &mut wgpu::CommandEncoder) {
        let mut draw = |pipeline, input: &wgpu::BindGroup, target: &wgpu::TextureView| {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("Original Metal water wave bake"),
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: target,
                    resolve_target: None,
                    depth_slice: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color::TRANSPARENT),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                ..Default::default()
            });
            pass.set_pipeline(pipeline);
            pass.set_bind_group(0, input, &[]);
            pass.draw(0..3, 0..1);
        };
        for (i, pipeline) in [&self.wave_pipeline, &self.detail_pipeline]
            .into_iter()
            .enumerate()
        {
            draw(pipeline, &self.frame, &self.levels[i][0]);
            for (level, input) in self.levels[i][1..].iter().zip(&self.mip_inputs[i]) {
                draw(&self.mip_pipeline, input, level);
            }
        }
    }
}
