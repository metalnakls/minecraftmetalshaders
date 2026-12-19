#![cfg(target_os = "macos")]

use glam::{Mat4, Vec3};
use metal_shaders::{
    WaterHistory, WaterReflectionFrame, WaterReflectionSettings, surface_module,
};
use horizon_shader_api::Frame;

#[test]
#[ignore = "requires a real Metal GPU"]
fn panorama_retains_the_old_view_and_resets_temporal_history_on_jumps() {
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
    let shader = surface_module(&device, &[], 2048, true);
    let uniform = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: size_of::<Frame>() as u64,
        usage: wgpu::BufferUsages::UNIFORM | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let tile_size = 16;
    let texture = |format, side| {
        device.create_texture(&wgpu::TextureDescriptor {
            label: None,
            size: wgpu::Extent3d {
                width: side,
                height: side,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
            texture_binding_view_dimension: None,
            view_formats: &[],
        })
    };
    let scene =
        texture(wgpu::TextureFormat::Rgba16Float, tile_size).create_view(&Default::default());
    let depth =
        texture(wgpu::TextureFormat::Depth32Float, tile_size).create_view(&Default::default());
    let readback = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: 768,
        usage: wgpu::BufferUsages::MAP_READ | wgpu::BufferUsages::COPY_DST,
        mapped_at_creation: false,
    });
    let mut history = WaterHistory::new(&device, &shader, &uniform);
    let settings = WaterReflectionSettings {
        panorama: 1.0,
        panorama_interval: 1,
        panorama_blend: 1.0,
        history: 0.85,
        ..Default::default()
    };
    let projection = Mat4::perspective_infinite_reverse_rh(1.0, 1.0, 0.05);
    let forward = projection;
    let back = projection * Mat4::look_to_rh(Vec3::ZERO, Vec3::Z, Vec3::Y);
    let mut run = |previous_projection: Mat4, color: wgpu::Color, camera, side, samples| {
        history.prepare(
            &device,
            &queue,
            WaterReflectionFrame {
                size: [side; 2],
                camera,
                dimension: 0,
                underwater: false,
                paused: false,
                taa: true,
                water_visible: true,
            },
            settings,
        );
        queue.write_buffer(
            &uniform,
            0,
            bytemuck::bytes_of(&Frame {
                projection: projection.to_cols_array_2d(),
                previous_view_projection: previous_projection.to_cols_array_2d(),
                ..Default::default()
            }),
        );
        let mut encoder = device.create_command_encoder(&Default::default());
        history.before_water(&device, &mut encoder);
        drop(encoder.begin_render_pass(&wgpu::RenderPassDescriptor {
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &scene,
                resolve_target: None,
                depth_slice: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(color),
                    store: wgpu::StoreOp::Store,
                },
            })],
            depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                view: &depth,
                depth_ops: Some(wgpu::Operations {
                    load: wgpu::LoadOp::Clear(0.00625),
                    store: wgpu::StoreOp::Store,
                }),
                stencil_ops: None,
            }),
            ..Default::default()
        }));
        history.capture(&device, &mut encoder, &scene, &depth);
        encoder.copy_buffer_to_buffer(&history.uniform, 0, &readback, 0, 64u64);
        if samples {
            let panorama = history.views()[0].texture();
            // Place the one-texel blits on separate Metal-aligned buffer rows.
            for (i, x) in [1536, 512].into_iter().enumerate() {
                encoder.copy_texture_to_buffer(
                    wgpu::TexelCopyTextureInfo {
                        origin: wgpu::Origin3d { x, y: 170, z: 0 },
                        ..panorama.as_image_copy()
                    },
                    wgpu::TexelCopyBufferInfo {
                        buffer: &readback,
                        layout: wgpu::TexelCopyBufferLayout {
                            offset: 256 + i as u64 * 256,
                            bytes_per_row: Some(256),
                            rows_per_image: Some(1),
                        },
                    },
                    wgpu::Extent3d {
                        width: 1,
                        height: 1,
                        depth_or_array_layers: 1,
                    },
                );
            }
        }
        queue.submit([encoder.finish()]);
        readback.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let range = readback.get_mapped_range(..).unwrap();
        let mut bytes = [0; 768];
        bytes.copy_from_slice(&range);
        drop(range);
        readback.unmap();
        bytes
    };
    let red = wgpu::Color {
        r: 0.5,
        g: 0.0,
        b: 0.0,
        a: 1.0,
    };
    let blue = wgpu::Color {
        r: 0.0,
        g: 0.0,
        b: 0.25,
        a: 1.0,
    };
    let camera = [0.0; 3];
    let value = |bytes: &[u8], word: usize| {
        f32::from_ne_bytes(bytes[word * 4..word * 4 + 4].try_into().unwrap())
    };
    run(forward, red, camera, tile_size, false);
    assert_eq!(value(&run(forward, red, camera, tile_size, false), 1), 1.0);
    run(forward, blue, camera, tile_size, false);
    // The blue scene was captured after turning, so this update sees only +Z.
    // The red -Z texels survive outside the new viewport.
    let turned = run(back, blue, camera, tile_size, true);
    let pixel = |bytes: &[u8], offset| -> [f32; 4] {
        std::array::from_fn(|i| {
            half::f16::from_bits(u16::from_le_bytes([
                bytes[offset + 2 * i],
                bytes[offset + 2 * i + 1],
            ]))
            .to_f32()
        })
    };
    let old = pixel(&turned, 256usize);
    let new = pixel(&turned, 512usize);
    assert!(
        old[0] > 3.9 && old[2] == 0.0 && (old[3] - 8.0).abs() < 0.1,
        "off-screen panorama lost red terrain: {old:?}"
    );
    assert!(
        new[2] > 1.9 && new[0] == 0.0 && (new[3] - 8.0).abs() < 0.1,
        "turned view did not add blue terrain: {new:?}"
    );
    assert_eq!(value(&turned, 7), 1.0, "panorama was not ready");

    let farther = [40.0, 0.0, 0.0];
    let teleported = run(back, blue, farther, tile_size, false);
    assert_eq!(
        value(&teleported, 1),
        0.0,
        "old reflection was used after a teleport"
    );
    assert_eq!(
        value(&teleported, 7),
        0.0,
        "old panorama was used after a teleport"
    );
    let reset = run(back, blue, farther, tile_size, true);
    assert_eq!(
        pixel(&reset, 256),
        [0.0; 4],
        "reset panorama kept stale off-screen terrain"
    );
    let resized = run(back, blue, farther, tile_size + 1, false);
    assert_eq!(
        value(&resized, 1),
        0.0,
        "old reflection was used after resize"
    );
    assert_eq!(
        value(&resized, 7),
        0.0,
        "old panorama was used after resize"
    );
}
