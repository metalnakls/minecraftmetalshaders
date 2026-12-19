//! Conservative depth ranges for the native water reflection march.

pub struct WaterDepthPyramid {
    pipelines: [wgpu::RenderPipeline; 3],
    depth: PyramidDepth,
}

struct PyramidDepth {
    fine: wgpu::TextureView,
    middle: wgpu::Texture,
    middle_view: wgpu::TextureView,
    packed: wgpu::Texture,
    packed_view: wgpu::TextureView,
    inputs: [wgpu::BindGroup; 3],
    far_extent: wgpu::Extent3d,
}

impl WaterDepthPyramid {
    pub fn new(device: &wgpu::Device, depth: &wgpu::Texture) -> Self {
        let entries = ["hz_pyramid_fine", "hz_pyramid_middle", "hz_pyramid_far"];
        // Only the Metal renderer constructs this pipeline. Bindings match coarse.metal.
        let shader = unsafe {
            device.create_shader_module_passthrough(wgpu::ShaderModuleDescriptorPassthrough {
                label: Some("Original Metal water depth pyramid"),
                msl: Some(include_str!("../native/coarse.metal").into()),
                entry_points: ["hz_coarse_vs", entries[0], entries[1], entries[2]]
                    .into_iter()
                    .map(|name| wgpu::PassthroughShaderEntryPoint {
                        name: name.into(),
                        workgroup_size: (0, 0, 0),
                    })
                    .collect::<Vec<_>>()
                    .into(),
                ..Default::default()
            })
        };
        let pipelines = entries.map(|entry| {
            let sample_type = if entry == entries[0] {
                wgpu::TextureSampleType::Depth
            } else {
                wgpu::TextureSampleType::Float { filterable: false }
            };
            let group = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
                label: Some(entry),
                entries: &[wgpu::BindGroupLayoutEntry {
                    binding: 0,
                    visibility: wgpu::ShaderStages::FRAGMENT,
                    ty: wgpu::BindingType::Texture {
                        sample_type,
                        view_dimension: wgpu::TextureViewDimension::D2,
                        multisampled: false,
                    },
                    count: None,
                }],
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
                    module: &shader,
                    entry_point: Some("hz_coarse_vs"),
                    compilation_options: Default::default(),
                    buffers: &[],
                },
                primitive: Default::default(),
                depth_stencil: None,
                multisample: Default::default(),
                fragment: Some(wgpu::FragmentState {
                    module: &shader,
                    entry_point: Some(entry),
                    compilation_options: Default::default(),
                    targets: &[Some(wgpu::TextureFormat::Rg16Float.into())],
                }),
                multiview_mask: None,
                cache: None,
            })
        });
        Self {
            depth: PyramidDepth::new(device, depth, &pipelines),
            pipelines,
        }
    }

    pub fn resize(&mut self, device: &wgpu::Device, depth: &wgpu::Texture) {
        self.depth = PyramidDepth::new(device, depth, &self.pipelines);
    }

    pub fn view(&self) -> &wgpu::TextureView {
        &self.depth.packed_view
    }

    pub fn record(&self, encoder: &mut wgpu::CommandEncoder) {
        let d = &self.depth;
        let targets = [&d.fine, &d.middle_view, &d.packed_view];
        for (level, view) in targets.into_iter().enumerate() {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                label: Some("Original Metal water depth reduction"),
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
            });
            if level == 2 {
                pass.set_viewport(
                    0.0,
                    d.middle.height() as f32,
                    d.far_extent.width as f32,
                    d.far_extent.height as f32,
                    0.0,
                    1.0,
                );
            }
            pass.set_pipeline(&self.pipelines[level]);
            pass.set_bind_group(0, &d.inputs[level], &[]);
            pass.draw(0..3, 0..1);
        }
        // Keep the two levels in one shader binding. Far ranges start below the middle tiles.
        encoder.copy_texture_to_texture(
            d.middle.as_image_copy(),
            d.packed.as_image_copy(),
            d.middle.size(),
        );
    }
}

impl PyramidDepth {
    fn new(
        device: &wgpu::Device,
        depth: &wgpu::Texture,
        pipelines: &[wgpu::RenderPipeline; 3],
    ) -> Self {
        let extent = |side| wgpu::Extent3d {
            width: depth.width().div_ceil(side),
            height: depth.height().div_ceil(side),
            depth_or_array_layers: 1,
        };
        let texture = |label, size, extra| {
            device.create_texture(&wgpu::TextureDescriptor {
                label: Some(label),
                size,
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: wgpu::TextureFormat::Rg16Float,
                usage: wgpu::TextureUsages::RENDER_ATTACHMENT
                    | wgpu::TextureUsages::TEXTURE_BINDING
                    | extra,
                texture_binding_view_dimension: None,
                view_formats: &[],
            })
        };
        let fine = texture(
            "Metal water depth, 8-pixel tiles",
            extent(8),
            wgpu::TextureUsages::empty(),
        )
        .create_view(&Default::default());
        let middle = texture(
            "Metal water depth, 16-pixel tiles",
            extent(16),
            wgpu::TextureUsages::COPY_SRC,
        );
        let far_extent = extent(128);
        let packed = texture(
            "Metal water depth, packed 16- and 128-pixel tiles",
            wgpu::Extent3d {
                height: middle.height() + far_extent.height,
                ..middle.size()
            },
            wgpu::TextureUsages::COPY_DST | wgpu::TextureUsages::COPY_SRC,
        );
        let middle_view = middle.create_view(&Default::default());
        let packed_view = packed.create_view(&Default::default());
        let source = depth.create_view(&Default::default());
        let inputs = [&source, &fine, &middle_view];
        let inputs = std::array::from_fn(|i| {
            device.create_bind_group(&wgpu::BindGroupDescriptor {
                label: Some("Original Metal water depth input"),
                layout: &pipelines[i].get_bind_group_layout(0),
                entries: &[wgpu::BindGroupEntry {
                    binding: 0,
                    resource: wgpu::BindingResource::TextureView(inputs[i]),
                }],
            })
        });
        Self {
            fine,
            middle,
            middle_view,
            packed,
            packed_view,
            inputs,
            far_extent,
        }
    }
}
