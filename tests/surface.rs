#![cfg(target_os = "macos")]
use metal_shaders::{SceneSky, surface_module};
use horizon_shader_api::Frame;
use wgpu::util::DeviceExt;

#[test]
#[ignore = "requires a real Metal GPU"]
fn original_msl_surfaces_use_the_horizon_binding_layout() {
    struct CompilerLog;
    impl log::Log for CompilerLog {
        fn enabled(&self, m: &log::Metadata<'_>) -> bool {
            m.level() <= log::Level::Error
        }
        fn log(&self, r: &log::Record<'_>) {
            if self.enabled(r.metadata()) {
                eprintln!("{}", r.args());
            }
        }
        fn flush(&self) {}
    }
    let _ = log::set_logger(&CompilerLog);
    log::set_max_level(log::LevelFilter::Error);
    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter = pollster::block_on(instance.request_adapter(&Default::default())).unwrap();
    let (device, queue) = pollster::block_on(adapter.request_device(&wgpu::DeviceDescriptor {
        required_features: wgpu::Features::PASSTHROUGH_SHADERS,
        required_limits: adapter.limits(),
        ..Default::default()
    }))
    .unwrap();
    let scope = device.push_error_scope(wgpu::ErrorFilter::Validation);
    let module = surface_module(&device, &[], 2048, true);
    assert!(pollster::block_on(scope.pop()).is_none());
    let vf = wgpu::ShaderStages::VERTEX_FRAGMENT;
    let texture = |binding, view_dimension, sample_type| wgpu::BindGroupLayoutEntry {
        binding,
        visibility: vf,
        ty: wgpu::BindingType::Texture {
            sample_type,
            view_dimension,
            multisampled: false,
        },
        count: None,
    };
    let uniform = |binding| wgpu::BindGroupLayoutEntry {
        binding,
        visibility: vf,
        ty: wgpu::BindingType::Buffer {
            ty: wgpu::BufferBindingType::Uniform,
            has_dynamic_offset: false,
            min_binding_size: None,
        },
        count: None,
    };
    let sampler = |binding, kind| wgpu::BindGroupLayoutEntry {
        binding,
        visibility: vf,
        ty: wgpu::BindingType::Sampler(kind),
        count: None,
    };
    let float = wgpu::TextureSampleType::Float { filterable: true };
    let unfiltered = wgpu::TextureSampleType::Float { filterable: false };
    let d2 = wgpu::TextureViewDimension::D2;
    let array = wgpu::TextureViewDimension::D2Array;
    let mut g0 = vec![
        uniform(0),
        texture(1, array, float),
        sampler(2, wgpu::SamplerBindingType::Filtering),
        texture(3, d2, float),
        sampler(4, wgpu::SamplerBindingType::Filtering),
    ];
    g0.extend((5..12).map(|i| texture(i, array, float)));
    g0.push(texture(12, d2, float));
    let g3 = [
        uniform(0),
        texture(1, d2, float),
        sampler(2, wgpu::SamplerBindingType::Filtering),
        texture(3, d2, wgpu::TextureSampleType::Depth),
        sampler(4, wgpu::SamplerBindingType::Comparison),
        texture(6, d2, wgpu::TextureSampleType::Depth),
        texture(7, d2, wgpu::TextureSampleType::Depth),
        texture(8, d2, float),
        texture(9, wgpu::TextureViewDimension::D3, float),
        uniform(10),
        texture(11, d2, unfiltered),
        texture(12, array, float),
        texture(13, array, float),
        texture(14, d2, float),
        texture(15, d2, unfiltered),
        texture(64, d2, float),
        texture(65, d2, float),
        texture(66, d2, wgpu::TextureSampleType::Depth),
        uniform(67),
        texture(68, d2, float),
        texture(69, d2, float),
        uniform(70),
        texture(71, d2, float),
        texture(72, d2, float),
        texture(73, d2, unfiltered),
        wgpu::BindGroupLayoutEntry {
            binding: 74,
            visibility: wgpu::ShaderStages::FRAGMENT,
            ty: wgpu::BindingType::StorageTexture {
                access: wgpu::StorageTextureAccess::WriteOnly,
                format: wgpu::TextureFormat::Rgba16Float,
                view_dimension: d2,
            },
            count: None,
        },
        texture(75, d2, float),
        uniform(76),
    ];
    let layout0 = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: None,
        entries: &g0,
    });
    let layout3 = device.create_bind_group_layout(&wgpu::BindGroupLayoutDescriptor {
        label: None,
        entries: &g3,
    });
    let layout = device.create_pipeline_layout(&wgpu::PipelineLayoutDescriptor {
        label: None,
        bind_group_layouts: &[Some(&layout0), None, None, Some(&layout3)],
        ..Default::default()
    });
    let vertex = device.create_shader_module(wgpu::ShaderModuleDescriptor { label: None, source: wgpu::ShaderSource::Wgsl(r#"
struct Out {
 @builtin(position) clip: vec4<f32>, @location(0) uv: vec2<f32>, @location(1) @interpolate(flat) layer: u32,
 @location(2) tint: vec4<f32>, @location(3) light: vec2<f32>, @location(4) lightmap: vec3<f32>,
 @location(5) position: vec3<f32>, @location(6) spherical: f32, @location(7) cylindrical: f32,
 @location(8) @interpolate(flat) look: u32, @location(9) @interpolate(flat) look_tint: u32,
 @location(10) @interpolate(flat) fade: u32,
 @location(12) base: vec3<f32>, @location(13) displaced: f32, @location(14) @interpolate(flat) normal: vec3<f32>,
}
override PAN: f32 = -1.0;
override WATER: u32 = 0u;
override SKY: f32 = 1.0;
override BAKED_SHADE: f32 = 1.0;
@vertex fn fixture(@builtin(vertex_index) i: u32) -> Out {
 let uv = vec2(f32((i << 1u) & 2u), f32(i & 2u));
 var o: Out;
 o.clip = vec4(uv * 2.0 - 1.0, 0.5, 1.0); o.uv = uv;
 o.tint = vec4(1.0); o.light = vec2(0.0, SKY); o.lightmap = vec3(1.0);
 o.position = vec3(uv.x * 8.0 - 4.0, -2.0, -4.0 - uv.y * 8.0);
 if PAN == -2.0 { o.position.y = 2.0; }
 o.base = o.position; o.spherical = length(o.position); o.cylindrical = o.spherical;
 o.look = WATER << 3u;
 if PAN == -3.0 || PAN == -4.0 {
     // Vertical water eight blocks away. Only continuous falls carry bit 15.
     o.position = vec3((uv - vec2(0.5)) * 0.32, -8.0);
     o.spherical = length(o.position); o.cylindrical = o.spherical; o.base = o.position;
     o.clip.z = 0.05 / 8.0;
     o.look |= 3u;
     if PAN == -3.0 { o.look |= 32768u; }
 }
 if WATER == 0u {
     let biome = vec3(120.0, 190.0, 65.0) / 255.0;
     o.look_tint = 0x41be78u;
     o.look = 2u << 4u;
     o.tint = vec4(biome * (0.8 * BAKED_SHADE), 0.8);
 }
 if PAN >= 0.0 {
     o.layer = 2048u;
     o.look |= 129u;
     o.uv = vec2(uv.x * 4.0 - 0.125 + PAN, uv.y * 0.125);
     // At one texel per input pixel, the alternating stripe is exactly
     // at Nyquist. A half-texel shift must not reverse the entire pattern.
     if PAN >= 4.0 {
         // Same one-texel footprint rotated 45 degrees on a sloping face.
         o.uv = vec2((uv.x + uv.y) * 0.70710678 + PAN - 4.0, (uv.y - uv.x) * 0.125);
     } else if PAN >= 3.0 {
         o.uv = vec2(uv.x * 0.5 + PAN - 3.0 - 0.234375, uv.y * 0.5);
     } else if PAN >= 2.0 {
         o.uv = vec2(uv.x + PAN - 2.0, uv.y);
     }
 }
 return o;
}
"#.into()) });
    let fixture = |water, shade, opaque, sky, pan| {
        device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
            label: None,
            layout: Some(&layout),
            vertex: wgpu::VertexState {
                module: &vertex,
                entry_point: Some("fixture"),
                compilation_options: wgpu::PipelineCompilationOptions {
                    constants: &[("WATER", f64::from(water)), ("BAKED_SHADE", shade), ("SKY", sky), ("PAN", pan)],
                    ..Default::default()
                },
                buffers: &[],
            },
            primitive: Default::default(),
            depth_stencil: None,
            multisample: Default::default(),
            fragment: Some(wgpu::FragmentState {
                module: &module,
                entry_point: Some(if water {
                    "hz_surface_translucent"
                } else if opaque {
                    "hz_surface_opaque"
                } else {
                    "hz_surface_solid"
                }),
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
    let pipe = |w, s, o, l| fixture(w, s, o, l, -1.0);
    let solid = pipe(false, 1.0, false, 1.0);
    let shade_in_vertex_color = pipe(false, 0.5, false, 1.0);
    let water = pipe(true, 1.0, false, 1.0);
    let color = |dimension, size| {
        device.create_texture(&wgpu::TextureDescriptor {
            label: None,
            size,
            mip_level_count: 1,
            sample_count: 1,
            dimension,
            format: wgpu::TextureFormat::Rgba16Float,
            usage: wgpu::TextureUsages::TEXTURE_BINDING
                | wgpu::TextureUsages::COPY_DST
                | wgpu::TextureUsages::RENDER_ATTACHMENT,
            texture_binding_view_dimension: None,
            view_formats: &[],
        })
    };
    let size = wgpu::Extent3d {
        width: 16,
        height: 16,
        depth_or_array_layers: 1,
    };
    let cloud_history = color(wgpu::TextureDimension::D2, size);
    let cloud_history_view = cloud_history.create_view(&Default::default());
    let image = color(wgpu::TextureDimension::D2, size);
    let texels: Vec<u8> = (0..256)
        .flat_map(|_| {
            [0.5f32, 0.25, 0.1, 1.0]
                .into_iter()
                .flat_map(|v| half::f16::from_f32(v).to_bits().to_le_bytes())
        })
        .collect();
    queue.write_texture(
        image.as_image_copy(),
        &texels,
        wgpu::TexelCopyBufferLayout {
            offset: 0,
            bytes_per_row: Some(128),
            rows_per_image: Some(16),
        },
        size,
    );
    let image_view = image.create_view(&Default::default());
    let array_view = image.create_view(&wgpu::TextureViewDescriptor {
        dimension: Some(array),
        ..Default::default()
    });
    let volume = device.create_texture(&wgpu::TextureDescriptor {
        label: None,
        size: wgpu::Extent3d {
            width: 1,
            height: 1,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D3,
        format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING,
        texture_binding_view_dimension: None,
        view_formats: &[],
    });
    let volume_view = volume.create_view(&Default::default());
    let depth_descriptor = wgpu::TextureDescriptor {
        label: None,
        size,
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Depth32Float,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::RENDER_ATTACHMENT,
        texture_binding_view_dimension: None,
        view_formats: &[],
    };
    let depth = device.create_texture(&depth_descriptor);
    let pyramid = metal_shaders::WaterDepthPyramid::new(&device, &depth);
    let depth_view = depth.create_view(&Default::default());
    let near_depth = device.create_texture(&depth_descriptor);
    let near_view = near_depth.create_view(&Default::default());
    // A repeating sprite with alternating columns has a flat 50% mip chain.
    // Pan a four-texel footprint across the wrap at a shallow viewing angle.
    let stripes = device.create_texture(&wgpu::TextureDescriptor {
        label: None, size, mip_level_count: 5, sample_count: 1,
        dimension: wgpu::TextureDimension::D2, format: wgpu::TextureFormat::Rgba8Unorm,
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        texture_binding_view_dimension: None,
        view_formats: &[],
    });
    for mip in 0..5 {
        let side = 16 >> mip;
        let pixels: Vec<u8> = (0..side * side).flat_map(|i| {
            let v = if mip > 0 { 128 } else if i % 2 == 0 { 0 } else { 255 };
            [v, v, v, 255]
        }).collect();
        queue.write_texture(
            wgpu::TexelCopyTextureInfo { mip_level: mip, ..stripes.as_image_copy() },
            &pixels,
            wgpu::TexelCopyBufferLayout { bytes_per_row: Some(side * 4), ..Default::default() },
            wgpu::Extent3d { width: side, height: side, ..size },
        );
    }
    let striped_view = stripes.create_view(&wgpu::TextureViewDescriptor {
        dimension: Some(array), ..Default::default()
    });
    let atlas = device.create_sampler(&wgpu::SamplerDescriptor {
        min_filter: wgpu::FilterMode::Linear,
        mag_filter: wgpu::FilterMode::Linear,
        mipmap_filter: wgpu::MipmapFilterMode::Linear,
        anisotropy_clamp: 4,
        ..Default::default()
    });
    let filtering = device.create_sampler(&Default::default());
    let comparing = device.create_sampler(&wgpu::SamplerDescriptor {
        compare: Some(wgpu::CompareFunction::LessEqual),
        ..Default::default()
    });
    let dummy = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
        label: None,
        contents: &[0; 16],
        usage: wgpu::BufferUsages::UNIFORM,
    });
    let mut entries0 = vec![wgpu::BindGroupEntry {
        binding: 0,
        resource: dummy.as_entire_binding(),
    }];
    for item in &g0[1..] {
        entries0.push(wgpu::BindGroupEntry {
            binding: item.binding,
            resource: match item.binding {
                2 => wgpu::BindingResource::Sampler(&atlas),
                4 => wgpu::BindingResource::Sampler(&filtering),
                5 => wgpu::BindingResource::TextureView(&striped_view),
                1 | 6..=11 => wgpu::BindingResource::TextureView(&array_view),
                _ => wgpu::BindingResource::TextureView(&image_view),
            },
        });
    }
    let group0 = device.create_bind_group(&wgpu::BindGroupDescriptor {
        label: None,
        layout: &layout0,
        entries: &entries0,
    });
    let output = device.create_texture(&wgpu::TextureDescriptor {
        label: None,
        size,
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba16Float,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        texture_binding_view_dimension: None,
        view_formats: &[],
    });
    let out_view = output.create_view(&Default::default());
    let reflection_history =
        ["Water reflection history A", "Water reflection history B"].map(|label| {
            device.create_texture(&wgpu::TextureDescriptor {
                label: Some(label),
                size,
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format: wgpu::TextureFormat::Rgba16Float,
                usage: wgpu::TextureUsages::TEXTURE_BINDING
                    | wgpu::TextureUsages::STORAGE_BINDING
                    | wgpu::TextureUsages::COPY_SRC,
                texture_binding_view_dimension: None,
                view_formats: &[],
            })
        });
    let reflection_history_view = reflection_history
        .each_ref()
        .map(|t| t.create_view(&Default::default()));
    let readback = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: 256 * 19,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    let clock = std::cell::Cell::new(0.0);
    let rain = std::cell::Cell::new(0.0);
    let radius = std::cell::Cell::new(0.0);
    let fog_color = std::cell::Cell::new([0.01, 0.02, 0.9]);
    let submerged = std::cell::Cell::new(None);
    let run = |angle,
               pipeline: &wgpu::RenderPipeline,
               far_depth,
               near_depth,
               inner_covers_pixel: bool,
               fogged: bool,
               cloud_layer: [f32; 2]| {
        let light = SceneSky::new(angle, 0.0, 0.0).lighting();
        let projection = glam::Mat4::perspective_infinite_reverse_rh(1.0, 1.0, 0.05);
        let mut f = Frame {
            view: glam::Mat4::IDENTITY.to_cols_array_2d(),
            projection: projection.to_cols_array_2d(),
            previous_view_projection: projection.to_cols_array_2d(),
            view_inverse: glam::Mat4::IDENTITY.to_cols_array_2d(),
            projection_inverse: projection.inverse().to_cols_array_2d(),
            resolution: [16.0; 2],
            camera_position: [0.0, 64.0, 0.0],
            sun_direction: SceneSky::new(angle, 0.0, 0.0).sun(),
            has_shadow: 1,
            shadow_view_proj: (glam::Mat4::from_translation(glam::Vec3::new(0.0, 0.0, 0.5))
                * glam::Mat4::from_scale(glam::Vec3::new(0.05, 0.05, 0.01)))
            .to_cols_array_2d(),
            shadow_distance: 128.0,
            shadow_resolution: size.width as f32,
            ..Default::default()
        };
        f.mods[6][2..].copy_from_slice(&[100.0, 200.0]);
        f.mods[7][0] = clock.get();
        f.mods[7][3] = 4.0;
        f.mods[0] = [
            light.direction[0],
            light.direction[1],
            light.direction[2],
            light.sun_elevation.to_radians().sin(),
        ];
        for (i, rgb) in [
            light.direct,
            light.ambient_up,
            light.ambient_down,
            light.ambient_toward,
            light.ambient_away,
        ]
        .into_iter()
        .enumerate()
        {
            f.mods[i + 1] = [rgb[0], rgb[1], rgb[2], 0.0];
        }
        f.mods[1][3] = 0.0;
        f.mods[2][3] = if fogged { 1.0 } else { f32::MAX };
        if fogged {
            f.mods[6][2..].copy_from_slice(&[100.0, 100.0]);
            f.fog_color = [0.9, 0.1, 0.3];
        }
        f.rain = rain.get();
        if radius.get() > 0.0 {
            f.render_distance = radius.get();
            f.mods[6][2..].copy_from_slice(&[1e9, 2e9]);
        }
        if let Some(clear) = submerged.get() {
            f.eye_in = 1;
            f.mods[7][2] = if clear { -1.0 } else { 0.0 };
            f.mods[1][3] = -8.0;
            f.mods[2][3] = 32.0;
            f.fog_color = fog_color.get();
        }
        let buffer = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: None,
            contents: bytemuck::bytes_of(&f),
            usage: wgpu::BufferUsages::UNIFORM,
        });
        let mut near = f;
        near.shadow_distance *= 0.25;
        if !inner_covers_pixel {
            near.shadow_view_proj[3][0] += 2.0;
        }
        let near_buffer = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: None,
            contents: bytemuck::bytes_of(&near),
            usage: wgpu::BufferUsages::UNIFORM,
        });
        let waves = metal_shaders::WaterBakes::new(&device, &module, &buffer);
        // Neutral cloud lighting and water controls for the cascade test.
        let mut surface = [[1.0f32; 4]; 12];
        surface[5] = [0.3916, 0.7682, 0.8714, 1.0]; // Clear in linear light
        surface[8..].fill([0.0; 4]);
        surface[0] = [0.0, 0.0, 0.0, 0.5];
        surface[1] = [0.0, 0.0, 0.0, 0.5];
        surface[2] = [136.0, 286.0, cloud_layer[0], cloud_layer[1]];
        if cloud_layer[1] > 1.0 {
            // Project the fixture's forward reflected directions to the center of the cloud history.
            surface[10][3] = -1.0;
        }
        let surface_buffer = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("Surface lighting controls"),
            contents: bytemuck::cast_slice(&surface),
            usage: wgpu::BufferUsages::UNIFORM,
        });
        // Mode 2 records the first reflected image, mode 3 reprojects it, and mode 4
        // uses the identical new lighting as mode 3 with the previous history invalidated.
        let write_index = usize::from(cloud_layer[1] >= 3.0);
        let tag = if write_index == 0 { 1.0 } else { -1.0 };
        let history_params = if cloud_layer[1] > 1.0 {
            [0.85, f32::from(u8::from(cloud_layer[1] == 3.0)), tag, 1.0]
        } else {
            [0.0f32; 4]
        };
        let history_buffer = device.create_buffer_init(&wgpu::util::BufferInitDescriptor {
            label: Some("Water reflection history fixture inputs"),
            contents: bytemuck::cast_slice(&[history_params, [0.0; 4], [0.0; 4], [0.0; 4]]),
            usage: wgpu::BufferUsages::UNIFORM,
        });
        let entries3: Vec<_> = g3
            .iter()
            .map(|item| wgpu::BindGroupEntry {
                binding: item.binding,
                resource: match item.binding {
                    0 => buffer.as_entire_binding(),
                    10 => dummy.as_entire_binding(),
                    2 => wgpu::BindingResource::Sampler(&filtering),
                    4 => wgpu::BindingResource::Sampler(&comparing),
                    3 | 6 | 7 => wgpu::BindingResource::TextureView(&depth_view),
                    9 => wgpu::BindingResource::TextureView(&volume_view),
                    12 | 13 => wgpu::BindingResource::TextureView(&array_view),
                    15 => wgpu::BindingResource::TextureView(pyramid.view()),
                    64 => wgpu::BindingResource::TextureView(&waves.waves),
                    65 => wgpu::BindingResource::TextureView(&waves.detail),
                    66 => wgpu::BindingResource::TextureView(&near_view),
                    67 => near_buffer.as_entire_binding(),
                    70 => surface_buffer.as_entire_binding(),
                    71 => wgpu::BindingResource::TextureView(&cloud_history_view),
                    73 => wgpu::BindingResource::TextureView(
                        &reflection_history_view[write_index ^ 1],
                    ),
                    74 => wgpu::BindingResource::TextureView(&reflection_history_view[write_index]),
                    76 => history_buffer.as_entire_binding(),
                    _ => wgpu::BindingResource::TextureView(&image_view),
                },
            })
            .collect();
        let group3 = device.create_bind_group(&wgpu::BindGroupDescriptor {
            label: None,
            layout: &layout3,
            entries: &entries3,
        });
        let mut encoder = device.create_command_encoder(&Default::default());
        waves.record(&mut encoder);
        drop(encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &cloud_history_view,
                resolve_target: None,
                depth_slice: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color {
                        r: if write_index == 0 { 4.0 } else { 3.5 },
                        g: 0.0,
                        b: 0.0,
                        a: 0.25,
                    }),
                    store: wgpu::StoreOp::Store,
                },
            })],
            ..Default::default()
        }));
        for (view, depth) in [(&depth_view, far_depth), (&near_view, near_depth)] {
            drop(encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                    view,
                    depth_ops: Some(wgpu::Operations {
                        load: wgpu::LoadOp::Clear(depth),
                        store: wgpu::StoreOp::Store,
                    }),
                    stencil_ops: None,
                }),
                ..Default::default()
            }));
        }
        pyramid.record(&mut encoder);
        {
            let mut pass = encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &out_view,
                    resolve_target: None,
                    depth_slice: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                ..Default::default()
            });
            pass.set_pipeline(pipeline);
            pass.set_bind_group(0, &group0, &[]);
            pass.set_bind_group(3, &group3, &[]);
            pass.draw(0..3, 0..1);
        }
        encoder.copy_texture_to_buffer(
            output.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &readback,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(256),
                    rows_per_image: Some(16),
                },
            },
            size,
        );
        let range = pyramid.view().texture();
        encoder.copy_texture_to_buffer(
            range.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &readback,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 256 * 16,
                    bytes_per_row: Some(256),
                    rows_per_image: Some(2),
                },
            },
            range.size(),
        );
        if cloud_layer[1] > 1.0 {
            encoder.copy_texture_to_buffer(
                wgpu::TexelCopyTextureInfo {
                    origin: wgpu::Origin3d { x: 8, y: 8, z: 0 },
                    ..reflection_history[write_index].as_image_copy()
                },
                wgpu::TexelCopyBufferInfo {
                    buffer: &readback,
                    layout: wgpu::TexelCopyBufferLayout {
                        offset: 256 * 18,
                        bytes_per_row: None,
                        rows_per_image: None,
                    },
                },
                wgpu::Extent3d {
                    width: 1,
                    height: 1,
                    depth_or_array_layers: 1,
                },
            );
        }
        queue.submit([encoder.finish()]);
        readback.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let bytes = readback.get_mapped_range(..).unwrap();
        for row in [16, 17] {
            let lo = row * 256;
            let nearest =
                half::f16::from_bits(u16::from_le_bytes([bytes[lo], bytes[lo + 1]])).to_f32();
            let farthest =
                half::f16::from_bits(u16::from_le_bytes([bytes[lo + 2], bytes[lo + 3]])).to_f32();
            assert!(
                nearest >= far_depth && farthest <= far_depth && nearest - farthest < 0.004,
                "pyramid row {row} does not conservatively bound {far_depth}: {nearest}..{farthest}"
            );
        }
        if cloud_layer[1] > 1.0 {
            let offset = 256 * 18 + 6;
            let recorded_tag =
                half::f16::from_bits(u16::from_le_bytes([bytes[offset], bytes[offset + 1]]))
                    .to_f32();
            assert!(
                tag * recorded_tag > 0.5,
                "the water fragment did not record its reflection history: {recorded_tag}"
            );
        }
        let offset = 8 * 256 + 8 * 8;
        let rgba: [f32; 4] = std::array::from_fn(|i| {
            half::f16::from_bits(u16::from_le_bytes([
                bytes[offset + i * 2],
                bytes[offset + i * 2 + 1],
            ]))
            .to_f32()
        });
        drop(bytes);
        readback.unmap();
        assert!(
            rgba.iter().all(|v| v.is_finite() && *v >= 0.0),
            "invalid original MSL output: {rgba:?}"
        );
        assert_eq!(rgba[3], 1.0);
        rgba
    };
    let day = run(0.0, &solid, 0.2, 1.0, true, false, [0.0; 2]);
    let room = pipe(false, 1.0, false, 0.0);
    let draw = |p: &wgpu::RenderPipeline| run(0.0, p, 0.2, 1.0, true, false, [0.0; 2]);
    let pan = |offset| draw(&fixture(false, 1.0, true, 1.0, offset));
    let samples = [0.999, 1.0, 1.001, 1.5].map(pan);
    eprintln!("seam {samples:?}");
    let nyquist = [0.0, 0.25, 0.5, 0.75, 1.0].map(|x| pan(2.0 + x / 16.0));
    eprintln!("one texel per pixel {nyquist:?}");
    for value in nyquist {
        assert!((value[1] - samples[3][1]).abs() < 0.003, "{nyquist:?}");
    }
    let diagonal = [0.0, 0.25, 0.5, 0.75, 1.0].map(|x| pan(4.0 + x / 16.0));
    eprintln!("diagonal one texel per pixel {diagonal:?}");
    for value in diagonal {
        assert!((value[1] - samples[3][1]).abs() < 0.003, "{diagonal:?}");
    }
    // Two pixels per texel still resolve the individual dark and bright stripes.
    assert!(pan(3.0 + 1.0 / 16.0)[1] - pan(3.0)[1] > 0.5);
    let wave = draw(&water);
    clock.set(1.0);
    let next = draw(&water);
    clock.set(0.0);
    eprintln!("motion {wave:?} {next:?}");
    assert_eq!(wave, draw(&water));
    assert_ne!(wave, next);
    for value in samples {
        assert!((value[1] - samples[3][1]).abs() < 0.003, "{samples:?}");
    }
    // Moving the cave wall farther behind a sheet should not thicken the water.
    let fall = fixture(true, 1.0, false, 0.0, -3.0);
    let side = fixture(true, 1.0, false, 0.0, -4.0);
    let wall = |p: &wgpu::RenderPipeline, distance: f32| {
        run(0.0, p, 0.05 / distance, 1.0, true, false, [0.0; 2])
    };
    let close = wall(&fall, 12.0);
    let far = wall(&fall, 48.0);
    eprintln!("waterfall wall 12={close:?}, 48={far:?}");
    assert!((close[0] - far[0]).abs() < 0.005 && far[0] > 0.15);
    assert!(wall(&side, 12.0)[0] > wall(&side, 48.0)[0] + 0.01);
    let indoors = draw(&room);
    rain.set(1.0);
    assert_eq!(indoors, draw(&room), "rain changed unlit stone");
    let wet = draw(&solid);
    assert!(wet[1] - wet[2] < day[1] - day[2], "rain={wet:?} day={day:?}");
    rain.set(0.0);
    radius.set(17.0);
    let edge = draw(&solid);
    radius.set(2048.0);
    assert_eq!(draw(&solid), day);
    // Border haze blends toward the fixture sky LUT in linear light.
    for (i, sky) in [0.5, 0.25, 0.1].into_iter().enumerate() {
        let blend = (edge[i] - day[i]) / (sky - day[i]);
        assert!((0.05..0.95).contains(&blend), "fog={edge:?} day={day:?}");
    }
    radius.set(0.0);
    submerged.set(Some(false));
    let blue = run(0.0, &solid, 0.2, 1.0, true, false, [0.0; 2]);
    submerged.set(Some(true));
    let clear = run(0.0, &solid, 0.2, 1.0, true, false, [0.0; 2]);
    // Grazing view from below. A missed reflection must not restore biome blue.
    let below = fixture(true, 1.0, false, 1.0, -2.0);
    rain.set(1.0);
    let from_below = draw(&below);
    eprintln!("underwater reflection {from_below:?}");
    fog_color.set([0.9, 0.02, 0.01]);
    assert_eq!(from_below, draw(&below));
    submerged.set(Some(false));
    let colored = draw(&below);
    fog_color.set([0.01, 0.02, 0.9]);
    assert_ne!(colored, draw(&below));
    rain.set(0.0);
    submerged.set(None);
    assert!(clear[2] < blue[2], "clear={clear:?}, blue={blue:?}");
    assert!((clear[1] / day[1] - 1.0).abs() < 0.05);
    let opaque = pipe(false, 1.0, true, 1.0);
    assert_eq!(run(0.0, &opaque, 0.2, 1.0, true, false, [0.0; 2]), day);
    let same_material = run(0.0, &shade_in_vertex_color, 0.2, 1.0, true, false, [0.0; 2]);
    assert_eq!(
        same_material, day,
        "the native material must ignore baked face shade"
    );
    let night = run(180.0, &solid, 1.0, 1.0, true, false, [0.0; 2]);
    let cloud_shadow = run(0.0, &solid, 0.2, 1.0, true, false, [1.0, 0.0]);
    assert!(
        cloud_shadow[0] < day[0],
        "cloud shadow={cloud_shadow:?}, clear={day:?}"
    );
    let reflected_water = run(0.0, &water, 0.2, 1.0, true, false, [0.0, 1.0]);
    let on_screen = run(0.0, &water, 0.2, 1.0, true, false, [0.0, 2.0]);
    let reused = run(0.0, &water, 0.2, 1.0, true, false, [0.0, 3.0]);
    let seeded_only = run(0.0, &water, 0.2, 1.0, true, false, [0.0, 4.0]);
    assert!(
        reused[0] > seeded_only[0],
        "valid history did not carry the earlier red reflection into the next frame: {reused:?} vs {seeded_only:?}"
    );
    let water = run(0.0, &water, 0.2, 1.0, true, false, [0.0; 2]);
    assert_ne!(
        reflected_water, water,
        "the cloud dome must change reflected water"
    );
    assert!(
        on_screen[0] > reflected_water[0],
        "the resolved cloud history must override the dome on screen"
    );
    // A partly skylit room with an empty near map must still see a
    // roof recorded by the full map. Compare against both maps blocked.
    let room = pipe(false, 1.0, false, 13.0 / 15.0);
    let covered = run(0.0, &room, 0.2, 0.2, true, false, [0.0; 2]);
    let missed = run(0.0, &room, 0.2, 1.0, true, false, [0.0; 2]);
    let open = run(0.0, &room, 1.0, 1.0, true, false, [0.0; 2]);
    assert_eq!(missed, covered, "near cascade lost the roof");
    assert!(open[0] > covered[0], "real opening should admit light");
    // A tiny interpolation error in a fully exposed face must not
    // switch abruptly to the blocked fallback map.
    let ridge = pipe(false, 1.0, false, 0.9999);
    let ridge_light = draw(&ridge);
    assert!((ridge_light[0] - day[0]).abs() < 0.005, "{ridge_light:?} vs {day:?}");
    let near_shadow = run(0.0, &solid, 1.0, 0.2, true, false, [0.0; 2]);
    let far_shadow = run(0.0, &solid, 0.2, 1.0, false, false, [0.0; 2]);
    let air_fog = run(0.0, &solid, 0.2, 1.0, true, true, [0.0; 2]);
    for (actual, expected) in air_fog.into_iter().zip([0.5, 0.25, 0.1, 1.0]) {
        assert!(
            (actual - expected).abs() < 0.001,
            "air fog must use the sky LUT: {air_fog:?}"
        );
    }
    for shadow in [near_shadow, far_shadow] {
        assert!(
            shadow[..3].iter().sum::<f32>() < day[..3].iter().sum::<f32>() * 0.6,
            "shadow={shadow:?}, day={day:?}"
        );
    }
    assert!(
        day[..3].iter().sum::<f32>() > night[..3].iter().sum::<f32>() * 5.0,
        "day={day:?}, night={night:?}"
    );
    assert!(
        (water[0] - day[0]).abs() > 0.01,
        "water did not use its original material: {water:?}, {day:?}"
    );
}
