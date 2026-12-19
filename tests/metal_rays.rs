//! Two real depth layers, a moving silhouette, and a fully occluded shadow map.
#![cfg(target_os = "macos")]
use metal_shaders::rays as metal_rays;
use glam::{DVec3, Mat4, Vec3};
use metal_rays::{Inputs, Rays};

#[test]
#[ignore = "requires a Metal GPU"]
fn two_layer_shafts_follow_geometry_and_light_visibility() {
    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter = pollster::block_on(instance.request_adapter(&Default::default())).unwrap();
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    let size = wgpu::Extent3d {
        width: 16,
        height: 8,
        depth_or_array_layers: 1,
    };
    let texture = |format| {
        device
            .create_texture(&wgpu::TextureDescriptor {
                label: None,
                size,
                mip_level_count: 1,
                sample_count: 1,
                dimension: wgpu::TextureDimension::D2,
                format,
                usage: wgpu::TextureUsages::TEXTURE_BINDING
                    | wgpu::TextureUsages::RENDER_ATTACHMENT
                    | wgpu::TextureUsages::COPY_SRC,
                texture_binding_view_dimension: None,
                view_formats: &[],
            })
            .create_view(&Default::default())
    };
    let format = wgpu::TextureFormat::Rgba16Float;
    let scene = texture(format);
    let depth = texture(wgpu::TextureFormat::Depth32Float);
    let shadow = texture(wgpu::TextureFormat::Depth32Float);
    let shader=device.create_shader_module(wgpu::ShaderModuleDescriptor{label:None,source:wgpu::ShaderSource::Wgsl(
        "@vertex fn vs(@builtin(vertex_index) i:u32)->@builtin(position) vec4<f32>{let q=vec2<f32>(f32((i<<1u)&2u),f32(i&2u));return vec4(q*2.-1.,0.05,1.);}".into())});
    let write = device.create_render_pipeline(&wgpu::RenderPipelineDescriptor {
        label: None,
        layout: None,
        vertex: wgpu::VertexState {
            module: &shader,
            entry_point: Some("vs"),
            buffers: &[],
            compilation_options: Default::default(),
        },
        primitive: Default::default(),
        depth_stencil: Some(wgpu::DepthStencilState {
            format: wgpu::TextureFormat::Depth32Float,
            depth_write_enabled: Some(true),
            depth_compare: Some(wgpu::CompareFunction::Always),
            stencil: Default::default(),
            bias: Default::default(),
        }),
        multisample: Default::default(),
        fragment: None,
        multiview_mask: None,
        cache: None,
    });
    let attachment = |view, value| wgpu::RenderPassDepthStencilAttachment {
        view,
        depth_ops: Some(wgpu::Operations {
            load: wgpu::LoadOp::Clear(value),
            store: wgpu::StoreOp::Store,
        }),
        stencil_ops: None,
    };
    let projection = Mat4::perspective_rh(1.0, 2.0, 512., 0.05);
    let mut rays = None;
    let mut draw = |lit: bool, edge: u32| {
        let mut e = device.create_command_encoder(&Default::default());
        {
            let mut p = e.begin_render_pass(&wgpu::RenderPassDescriptor {
                depth_stencil_attachment: Some(attachment(&depth, 0.)),
                ..Default::default()
            });
            p.set_pipeline(&write);
            p.set_scissor_rect(0, 0, edge, 8);
            p.draw(0..3, 0..1);
        }
        drop(e.begin_render_pass(&wgpu::RenderPassDescriptor {
            depth_stencil_attachment: Some(attachment(&shadow, if lit { 1. } else { 0. })),
            ..Default::default()
        }));
        drop(e.begin_render_pass(&wgpu::RenderPassDescriptor {
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &scene,
                resolve_target: None,
                depth_slice: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color {
                        r: 0.,
                        g: 0.,
                        b: 0.,
                        a: 0.375,
                    }),
                    store: wgpu::StoreOp::Store,
                },
            })],
            ..Default::default()
        }));
        Rays::record(
            &mut rays,
            &device,
            &mut e,
            Inputs {
                scene: &scene,
                depth: &depth,
                shadow: &shadow,
                cloud: None,
                jittered: false,
                projection,
                shadow_projection: Mat4::from_translation(Vec3::Z * 0.5)
                    * Mat4::from_scale(Vec3::splat(0.001)),
                camera: DVec3::new(0., 67., 0.),
                sun: Vec3::NEG_Z,
                radiance: Vec3::ONE,
                distortion: 0.,
                rain: 0.,
                density: 0.005,
                strength: 1.,
            },
            format,
        );
        let out = device.create_buffer(&wgpu::BufferDescriptor {
            label: None,
            size: 128,
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });
        let mut region = scene.texture().as_image_copy();
        region.origin.y = 3;
        e.copy_texture_to_buffer(
            region,
            wgpu::TexelCopyBufferInfo {
                buffer: &out,
                layout: Default::default(),
            },
            wgpu::Extent3d { height: 1, ..size },
        );
        queue.submit([e.finish()]);
        out.map_async(wgpu::MapMode::Read, .., |r| r.unwrap());
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let bytes = out.get_mapped_range(..).unwrap();
        let values: Vec<_> = bytes
            .chunks_exact(8)
            .map(|pixel| {
                let channel =
                    |i| half::f16::from_bits(u16::from_le_bytes([pixel[i], pixel[i + 1]])).to_f32();
                assert_eq!(channel(6), 0.375);
                channel(0)
            })
            .collect();
        drop(bytes);
        out.unmap();
        values
    };
    let first = draw(true, 8);
    assert!(
        first[3] < first[7] && first[7] < first[12],
        "near/edge/far {first:?}"
    );
    let moved = draw(true, 7);
    assert!(moved[7] >= first[7], "departing foreground {moved:?}");
    let dark = draw(false, 7);
    assert!(dark[12] < 0.01 * first[12], "unlit shafts {dark:?}");
}
