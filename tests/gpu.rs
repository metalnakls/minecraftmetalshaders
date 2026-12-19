#![cfg(target_os = "macos")]
use metal_shaders::{
    Bloom, ExposureDimension, ExposureFrame, PostEncoding, SceneSky, ToneLook,
};

#[test]
#[ignore = "requires a real Metal GPU"]
fn original_meter_updates_the_following_hdr_frame() {
    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter = pollster::block_on(instance.request_adapter(&Default::default())).unwrap();
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    let mut bloom = Bloom::new(&device, 0.0).unwrap();
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("Original auto-exposure fixture"),
        size: wgpu::Extent3d {
            width: 64,
            height: 64,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba16Float,
        usage: wgpu::TextureUsages::COPY_SRC | wgpu::TextureUsages::RENDER_ATTACHMENT,
        texture_binding_view_dimension: None,
        view_formats: &[],
    });
    let target = texture.create_view(&Default::default());
    let buffer = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("Auto-exposure readback"),
        size: 8,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    let look = ToneLook {
        peak: 4.0,
        contrast: 1.0,
        saturation: 1.0,
        temperature: 0.0,
        bloom_mix: 0.0,
        vibrance: 0.0,
        purkinje: 0.0,
        vignette: 0.0,
        eye_sky: 1.0,
        tint: 0.0,
        hdr_scene_brightness: 1.0,
        inset: 0.20,
        pastel_sky: 0.0,
        bloom_dispersion: 0.0,
    };
    let exposure = ExposureFrame {
        sun_angle_degrees: 0.0,
        rain: 0.0,
        thunder: 0.0,
        eye_sky: 1.0,
        brightness: 0.0,
        night_vision: 0.0,
        moon_phase: 1.0,
        dimension: ExposureDimension::Nether,
        speed: 1.0,
        night_ev: 0.0,
        dark_adapt: 1.0,
        ev: 0.0,
        metering: 0.55,
    };
    bloom.prepare(&device, &texture, true).unwrap();
    let mut draw = |luminance: f64| {
        let mut before = device.create_command_encoder(&Default::default());
        drop(before.begin_render_pass(&wgpu::RenderPassDescriptor {
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &target,
                resolve_target: None,
                depth_slice: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Clear(wgpu::Color {
                        r: luminance,
                        g: luminance,
                        b: luminance,
                        a: 0.375,
                    }),
                    store: wgpu::StoreOp::Store,
                },
            })],
            ..Default::default()
        }));
        let native = bloom
            .record_scene_post_with_exposure(
                &device,
                &mut before,
                &texture,
                true,
                PostEncoding::Linear,
                look,
                false,
                exposure,
            )
            .unwrap();
        let mut after = device.create_command_encoder(&Default::default());
        after.copy_texture_to_buffer(
            wgpu::TexelCopyTextureInfo {
                origin: wgpu::Origin3d { x: 32, y: 32, z: 0 },
                ..texture.as_image_copy()
            },
            wgpu::TexelCopyBufferInfo {
                buffer: &buffer,
                layout: Default::default(),
            },
            wgpu::Extent3d {
                width: 1,
                height: 1,
                depth_or_array_layers: 1,
            },
        );
        queue.submit([before.finish(), native, after.finish()]);
        buffer.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let bytes = buffer.get_mapped_range(..).unwrap();
        let channel = |i: usize| {
            half::f16::from_bits(u16::from_le_bytes([bytes[i * 2], bytes[i * 2 + 1]])).to_f32()
        };
        assert_eq!(channel(3), 0.375);
        let red = channel(0);
        drop(bytes);
        buffer.unmap();
        red
    };
    assert!(
        (draw(1.0) - 1.0).abs() < 0.002,
        "initial exposure should be neutral"
    );
    // Luminance 1.0 is in bin 40, centered on -0.078125 EV. The original
    // Epic meter blends its 0.30 grey key with the Nether's 0.86 reference.
    let expected = 4.0 * (0.55 * (0.30f32.log2() + 0.078125) + 0.45 * 0.86f32.log2()).exp2();
    let actual = draw(4.0);
    assert!(
        (actual - expected).abs() < 0.015,
        "expected {expected}, got {actual}"
    );
}

// Run explicitly with GPU access and MTL_DEBUG_LAYER=1. Missing GPU is a failure, never a pass.
#[test]
#[ignore = "requires a real Metal GPU"]
fn native_pass_preserves_hdr_alpha_orientation_and_resize() {
    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter =
        pollster::block_on(instance.request_adapter(&Default::default())).expect("Metal adapter");
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    let mut bloom = Bloom::new(&device, 0.3).unwrap();
    for (w, h, linear) in [(64u32, 64u32, true), (128, 32, false)] {
        let size = wgpu::Extent3d {
            width: w,
            height: h,
            depth_or_array_layers: 1,
        };
        let texture = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("HDR bloom fixture"),
            size,
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba16Float,
            usage: wgpu::TextureUsages::COPY_SRC
                | wgpu::TextureUsages::COPY_DST
                | wgpu::TextureUsages::RENDER_ATTACHMENT,
            texture_binding_view_dimension: None,
            view_formats: &[],
        });
        let mut pixels = Vec::new();
        for y in 0..h {
            for x in 0..w {
                // A bright upper-left square, > paper white, on a dark field. Alpha carries
                // unrelated varying metadata and must survive every bloom filter unchanged.
                let bright = x < w / 4 && y < h / 4;
                let value = if bright { 4.0f32 } else { 0.0 };
                for v in [
                    value,
                    value,
                    value,
                    if (x + y) % 2 == 0 { 0.25 } else { 0.75 },
                ] {
                    pixels.extend_from_slice(&half::f16::from_f32(v).to_bits().to_le_bytes());
                }
            }
        }
        queue.write_texture(
            texture.as_image_copy(),
            &pixels,
            wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(w * 8),
                rows_per_image: Some(h),
            },
            size,
        );
        bloom.prepare(&device, &texture, linear).unwrap();
        let mut before = device.create_command_encoder(&Default::default());
        let native = bloom
            .record(&device, &mut before, &texture, linear)
            .unwrap();
        // Resize the bridge before the earlier raw buffer reaches the GPU.
        // The command buffer must retain that frame's whole texture generation.
        let replacement = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("Next frame size"),
            size: wgpu::Extent3d {
                width: w / 2,
                height: h / 2,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba16Float,
            usage: wgpu::TextureUsages::COPY_SRC | wgpu::TextureUsages::RENDER_ATTACHMENT,
            texture_binding_view_dimension: None,
            view_formats: &[],
        });
        bloom.prepare(&device, &replacement, linear).unwrap();
        let buffer = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("Bloom readback"),
            size: u64::from(w * h * 8),
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });
        let mut after = device.create_command_encoder(&Default::default());
        after.copy_texture_to_buffer(
            texture.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &buffer,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(w * 8),
                    rows_per_image: Some(h),
                },
            },
            size,
        );
        queue.submit([before.finish(), native, after.finish()]);
        buffer.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let bytes = buffer.get_mapped_range(..).expect("mapped bloom readback");
        let sample = |x: u32, y: u32, c: usize| {
            let i = ((y * w + x) * 8) as usize + c * 2;
            half::f16::from_bits(u16::from_le_bytes([bytes[i], bytes[i + 1]])).to_f32()
        };
        for y in 0..h {
            for x in 0..w {
                assert_eq!(
                    sample(x, y, 3),
                    if (x + y) % 2 == 0 { 0.25 } else { 0.75 },
                    "alpha at {x},{y}"
                );
                for c in 0..3 {
                    let v = sample(x, y, c);
                    assert!(v.is_finite() && v >= 0.0);
                }
            }
        }
        assert!(sample(w / 8, h / 8, 0) > 1.0, "HDR highlights clipped");
        assert!(
            sample(w / 4, h / 8, 0) > 0.01,
            "No bloom outside bright square"
        );
        assert!(
            sample(w / 8, h / 8, 0) > sample(w / 8, h - h / 8, 0) + 1.0,
            "Image flipped"
        );
        drop(bytes);
        buffer.unmap();
    }
}

#[test]
#[ignore = "requires a real Metal GPU"]
fn native_pass_composites_sdr_without_touching_alpha() {
    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter =
        pollster::block_on(instance.request_adapter(&Default::default())).expect("Metal adapter");
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    let mut bloom = Bloom::new(&device, 0.3).unwrap();
    let (w, h) = (64u32, 64u32);
    let size = wgpu::Extent3d {
        width: w,
        height: h,
        depth_or_array_layers: 1,
    };
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("SDR bloom fixture"),
        size,
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Bgra8UnormSrgb,
        usage: wgpu::TextureUsages::COPY_SRC
            | wgpu::TextureUsages::COPY_DST
            | wgpu::TextureUsages::RENDER_ATTACHMENT,
        texture_binding_view_dimension: None,
        view_formats: &[wgpu::TextureFormat::Bgra8Unorm],
    });
    let mut pixels = vec![0u8; (w * h * 4) as usize];
    for y in 0..h {
        for x in 0..w {
            let i = ((y * w + x) * 4) as usize;
            if x < w / 4 && y < h / 4 {
                pixels[i..i + 3].copy_from_slice(&[255, 255, 255]);
            }
            pixels[i + 3] = if (x + y) % 2 == 0 { 64 } else { 192 };
        }
    }
    queue.write_texture(
        texture.as_image_copy(),
        &pixels,
        wgpu::TexelCopyBufferLayout {
            offset: 0,
            bytes_per_row: Some(w * 4),
            rows_per_image: Some(h),
        },
        size,
    );
    bloom.prepare(&device, &texture, false).unwrap();
    let mut before = device.create_command_encoder(&Default::default());
    let native = bloom.record(&device, &mut before, &texture, false).unwrap();
    let buffer = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("SDR bloom readback"),
        size: u64::from(w * h * 4),
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    let mut after = device.create_command_encoder(&Default::default());
    after.copy_texture_to_buffer(
        texture.as_image_copy(),
        wgpu::TexelCopyBufferInfo {
            buffer: &buffer,
            layout: wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(w * 4),
                rows_per_image: Some(h),
            },
        },
        size,
    );
    queue.submit([before.finish(), native, after.finish()]);
    buffer.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
    device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
    let bytes = buffer.get_mapped_range(..).unwrap();
    let sample = |x: u32, y: u32, c: usize| bytes[((y * w + x) * 4) as usize + c];
    for y in 0..h {
        for x in 0..w {
            assert_eq!(
                sample(x, y, 3),
                if (x + y) % 2 == 0 { 64 } else { 192 },
                "alpha at {x},{y}"
            );
        }
    }
    assert!(sample(w / 8, h / 8, 0) >= 200, "bright source lost");
    assert!(sample(w / 4, h / 8, 0) > 0, "bloom absent outside source");
    assert!(
        sample(w / 8, h / 8, 0) > sample(w / 8, h - h / 8, 0) + 100,
        "SDR image flipped"
    );
    drop(bytes);
    buffer.unmap();
}

#[test]
#[ignore = "requires a real Metal GPU"]
fn original_metal_tone_curve_hits_midgrey_and_white_anchors_once() {
    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter =
        pollster::block_on(instance.request_adapter(&Default::default())).expect("Metal adapter");
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    let mut bloom = Bloom::new(&device, 0.0).unwrap();
    let size = wgpu::Extent3d {
        width: 64,
        height: 64,
        depth_or_array_layers: 1,
    };
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        label: Some("Original Metal display curve fixture"),
        size,
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba16Float,
        usage: wgpu::TextureUsages::COPY_SRC
            | wgpu::TextureUsages::COPY_DST
            | wgpu::TextureUsages::RENDER_ATTACHMENT,
        texture_binding_view_dimension: None,
        view_formats: &[],
    });
    let mut pixels = Vec::new();
    for _y in 0..64 {
        for x in 0..64 {
            let v = if x < 16 {
                0.18
            } else if x < 48 {
                1.0
            } else {
                12.0
            };
            for channel in [v, v, v, 0.375] {
                pixels.extend_from_slice(&half::f16::from_f32(channel).to_bits().to_le_bytes());
            }
        }
    }
    queue.write_texture(
        texture.as_image_copy(),
        &pixels,
        wgpu::TexelCopyBufferLayout {
            offset: 0,
            bytes_per_row: Some(64 * 8),
            rows_per_image: Some(64),
        },
        size,
    );
    bloom.prepare(&device, &texture, true).unwrap();
    let mut before = device.create_command_encoder(&Default::default());
    let look = ToneLook {
        peak: 1.0,
        contrast: 1.2,
        saturation: 1.0,
        temperature: 0.0,
        bloom_mix: 0.0,
        vibrance: 0.0,
        purkinje: 0.0,
        vignette: 0.0,
        eye_sky: 1.0,
        tint: 0.0,
        hdr_scene_brightness: 1.0,
        inset: 0.20,
        pastel_sky: 0.0,
        bloom_dispersion: 0.0,
    };
    let exposure = ExposureFrame {
        sun_angle_degrees: 0.0,
        rain: 0.0,
        thunder: 0.0,
        eye_sky: 1.0,
        brightness: 0.0,
        night_vision: 0.0,
        moon_phase: 1.0,
        dimension: ExposureDimension::Overworld,
        speed: 1.0,
        night_ev: 0.0,
        dark_adapt: 1.0,
        ev: 0.0,
        metering: 0.55,
    };
    let native = bloom
        .record_scene_post_with_exposure(
            &device,
            &mut before,
            &texture,
            true,
            PostEncoding::Srgb,
            look,
            true,
            exposure,
        )
        .unwrap();
    let buffer = device.create_buffer(&wgpu::BufferDescriptor {
        label: Some("Tone-map readback"),
        size: 64 * 64 * 8,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    let mut after = device.create_command_encoder(&Default::default());
    after.copy_texture_to_buffer(
        texture.as_image_copy(),
        wgpu::TexelCopyBufferInfo {
            buffer: &buffer,
            layout: wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(64 * 8),
                rows_per_image: Some(64),
            },
        },
        size,
    );
    queue.submit([before.finish(), native, after.finish()]);
    buffer.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
    device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
    let bytes = buffer.get_mapped_range(..).unwrap();
    let sample = |x: usize, channel: usize| {
        let i = (32 * 64 + x) * 8 + channel * 2;
        half::f16::from_bits(u16::from_le_bytes([bytes[i], bytes[i + 1]])).to_f32()
    };
    assert!(
        (sample(8, 0) - 0.4845).abs() < 0.025,
        "sRGB mid-grey anchor from linear input: {}",
        sample(8, 0)
    );
    assert!(sample(32, 0) > sample(8, 0) && sample(32, 0) < sample(56, 0));
    assert!(
        (sample(56, 0) - 1.0).abs() < 0.03,
        "white anchor: {}",
        sample(56, 0)
    );
    for x in [8, 32, 56] {
        assert!((sample(x, 3) - 0.375).abs() < 0.001);
    }
    drop(bytes);
    buffer.unmap();
    // The source renderer's full-scene HDR white anchor is 12 * sqrt(headroom).
    // The layered compositor decodes gamma 2.2, yielding four times paper white.
    let mut bloom = Bloom::new(&device, 0.0).unwrap();
    bloom.prepare(&device, &texture, true).unwrap();
    // Finish at half size, then enlarge display-referred values for the Retina HUD.
    let src_size = wgpu::Extent3d { width: 32, height: 32, ..size };
    let scene = device.create_texture(&wgpu::TextureDescriptor {
        label: None, size: src_size, mip_level_count: 1, sample_count: 1,
        dimension: wgpu::TextureDimension::D2, format: texture.format(),
        usage: wgpu::TextureUsages::TEXTURE_BINDING | wgpu::TextureUsages::COPY_DST,
        texture_binding_view_dimension: None,
        view_formats: &[],
    });
    let mut hdr_pixels = Vec::new();
    for _y in 0..32 {
        for x in 0..32 {
            let v = if x < 2 {
                0.0
            } else if x < 8 {
                0.18
            } else if x < 24 {
                1.0
            } else {
                24.0
            };
            for channel in [v, v, v, 0.375] {
                hdr_pixels.extend_from_slice(&half::f16::from_f32(channel).to_bits().to_le_bytes());
            }
        }
    }
    queue.write_texture(
        scene.as_image_copy(),
        &hdr_pixels,
        wgpu::TexelCopyBufferLayout {
            offset: 0,
            bytes_per_row: Some(32 * 8),
            rows_per_image: Some(32),
        },
        src_size,
    );
    let mut before = device.create_command_encoder(&Default::default());
    let native = bloom
        .record_scene_from(
            &device,
            &mut before,
            &texture,
            true,
            PostEncoding::Gamma22,
            ToneLook { peak: 4.0, ..look },
            true,
            exposure,
            Some(&scene),
        )
        .unwrap();
    let mut after = device.create_command_encoder(&Default::default());
    after.copy_texture_to_buffer(
        texture.as_image_copy(),
        wgpu::TexelCopyBufferInfo {
            buffer: &buffer,
            layout: wgpu::TexelCopyBufferLayout {
                offset: 0,
                bytes_per_row: Some(64 * 8),
                rows_per_image: Some(64),
            },
        },
        size,
    );
    queue.submit([before.finish(), native, after.finish()]);
    buffer.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
    device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
    let bytes = buffer.get_mapped_range(..).unwrap();
    let sample_hdr = |x: usize, channel: usize| {
        let i = (32 * 64 + x) * 8 + channel * 2;
        half::f16::from_bits(u16::from_le_bytes([bytes[i], bytes[i + 1]])).to_f32()
    };
    // hz_enlarge uses cubic interpolation. At 2x the sample a quarter
    // texel into a step takes 5/32 of the next texel. Recover each source
    // value from its two adjacent samples on the same side of the step.
    let w = 5.0 / 32.0;
    let recover = |a, b| ((1.0 - w) * sample_hdr(a, 0) - w * sample_hdr(b, 0)) / (1.0 - 2.0 * w);
    let expected = (1.0 - w) * recover(46, 45) + w * recover(49, 50);
    assert!((sample_hdr(47, 0) - expected).abs() < 0.005);
    assert!(sample_hdr(0, 0) < 0.01, "black lifted above zero");
    let decoded_peak = sample_hdr(56, 0).powf(2.2);
    assert!(
        (decoded_peak - 4.0).abs() < 0.04,
        "decoded HDR peak anchor: {decoded_peak}",
    );
    assert!((sample_hdr(8, 3) - 0.375).abs() < 0.001);
    drop(bytes);
    buffer.unmap();
}

#[test]
#[ignore = "requires a real Metal GPU"]
fn original_metal_atmosphere_lut_responds_to_sun() {
    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter =
        pollster::block_on(instance.request_adapter(&Default::default())).expect("Metal adapter");
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    let bloom = Bloom::new(&device, 0.0).unwrap();
    let look = |angle| ToneLook::epic(angle, 0.0, 1.0, 0.0, 100, 1.0, 1.0);
    let read = |angle: f32| {
        let mut before = device.create_command_encoder(&Default::default());
        let (texture, native) = bloom
            .render_sky_lut(
                &device,
                &mut before,
                &SceneSky::new(angle, 0.0, 0.0),
                look(angle),
            )
            .unwrap();
        let buffer = device.create_buffer(&wgpu::BufferDescriptor {
            label: Some("Original atmosphere LUT readback"),
            size: 128 * 80 * 8,
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });
        let mut after = device.create_command_encoder(&Default::default());
        after.copy_texture_to_buffer(
            texture.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &buffer,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(128 * 8),
                    rows_per_image: Some(80),
                },
            },
            texture.size(),
        );
        queue.submit([before.finish(), native, after.finish()]);
        buffer.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let bytes = buffer.get_mapped_range(..).unwrap();
        let i = (60 * 128 + 64) * 8;
        let rgb = (0..3)
            .map(|c| {
                half::f16::from_bits(u16::from_le_bytes([bytes[i + c * 2], bytes[i + c * 2 + 1]]))
                    .to_f32()
            })
            .collect::<Vec<_>>();
        drop(bytes);
        buffer.unmap();
        rgb
    };
    let day = read(0.0);
    let night = read(180.0);
    assert!(day.iter().chain(&night).all(|v| v.is_finite() && *v >= 0.0));
    assert!(
        day.iter().sum::<f32>() > night.iter().sum::<f32>() * 5.0,
        "source atmosphere did not follow the sun: day={day:?}, night={night:?}"
    );
}

#[test]
#[ignore = "requires a real Metal GPU"]
fn native_sky_survives_the_world_attachment_load() {
    use glam::{Mat4, Vec3};

    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter = pollster::block_on(instance.request_adapter(&Default::default())).unwrap();
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    let mut bloom = Bloom::new(&device, 0.0).unwrap();
    let texture = device.create_texture(&wgpu::TextureDescriptor {
        size: wgpu::Extent3d {
            width: 33,
            height: 33,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba16Float,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
        texture_binding_view_dimension: None,
        view_formats: &[],
        label: Some("Native sky world attachment"),
    });
    let view = texture.create_view(&Default::default());
    let depth = device.create_texture(&wgpu::TextureDescriptor {
        format: wgpu::TextureFormat::Depth32Float,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
        ..scene_descriptor(33, 33)
    });
    let depth = depth.create_view(&Default::default());
    let (sin, cos) = 42.2_f32.to_radians().sin_cos();
    let rainbow = [sin, 0.8660254 * cos, 0.5 * cos, 1.0];
    let buffer = device.create_buffer(&wgpu::BufferDescriptor {
        label: None,
        size: 33 * 512,
        usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
        mapped_at_creation: false,
    });
    let projection = Mat4::perspective_infinite_reverse_rh(1.0, 1.0, 0.05);
    let camera = Mat4::look_to_rh(Vec3::ZERO, Vec3::new(0.0, 0.8660254, 0.5), Vec3::Y);
    let look = ToneLook::epic(0.0, 0.0, 4.0, 0.0, 100, 1.0, 1.0);
    let village = std::cell::Cell::new(false);
    let mut read = |angle, linear, overlay: Option<metal_shaders::AtmosphereOverlay>, depth_value, aurora| {
        let camera = if village.get() {
            let sun = SceneSky::new(angle, 0.0, 0.0).sun();
            Mat4::look_to_rh(Vec3::ZERO, Vec3::from_array(sun), Vec3::Y)
        } else { camera };
        let sky = SceneSky::new(angle, 0.0, 0.0).with_aurora(aurora, 50.0).with_camera([0.0, 68.0, 0.0]).with_view(
            projection.to_cols_array(),
            (projection * camera).inverse().to_cols_array(),
            [33, 33],
        );
        let mut before = device.create_command_encoder(&Default::default());
        let native = bloom
            .record_sky_background(&device, &mut before, &view, &sky, look, linear)
            .unwrap();
        let overlay = overlay.map(|overlay| {
            drop(before.begin_render_pass(&wgpu::RenderPassDescriptor {
                depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                    view: &depth,
                    depth_ops: Some(wgpu::Operations {
                        load: wgpu::LoadOp::Clear(depth_value),
                        store: wgpu::StoreOp::Store,
                    }),
                    stencil_ops: None,
                }),
                ..Default::default()
            }));
            bloom.record_atmosphere_overlay(&device, &view, &depth, &sky, Some(overlay), linear)
                .unwrap()
        });
        let mut after = device.create_command_encoder(&Default::default());
        drop(after.begin_render_pass(&wgpu::RenderPassDescriptor {
            color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                view: &view,
                resolve_target: None,
                depth_slice: None,
                ops: wgpu::Operations {
                    load: wgpu::LoadOp::Load,
                    store: wgpu::StoreOp::Store,
                },
            })],
            ..Default::default()
        }));
        after.copy_texture_to_buffer(
            texture.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &buffer,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(512),
                    rows_per_image: Some(33),
                },
            },
            texture.size(),
        );
        // A shaded wall in front of the sun isolates the fog from the HDR sky.
        let wall = village.get().then(|| {
            let mut wall = device.create_command_encoder(&Default::default());
            drop(wall.begin_render_pass(&wgpu::RenderPassDescriptor {
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &view, resolve_target: None, depth_slice: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color::BLACK),
                        store: wgpu::StoreOp::Store,
                    },
                })], ..Default::default()
            }));
            wall.finish()
        });
        queue.submit([before.finish(), native].into_iter().chain(wall).chain(overlay).chain([after.finish()]));
        buffer.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let bytes = buffer.get_mapped_range(..).unwrap();
        let center = 16 * 512 + 16 * 8;
        let red =
            half::f16::from_bits(u16::from_le_bytes([bytes[center], bytes[center + 1]])).to_f32();
        drop(bytes);
        buffer.unmap();
        red
    };
    let day = read(0.0, true, None, 0.0, 0.0);
    let gamma = read(0.0, false, None, 0.0, 0.0);
    let night = read(180.0, true, None, 0.0, 0.0);
    let aurora = read(180.0, true, None, 0.0, 3.0);
    assert!(aurora.is_finite() && aurora > night, "aurora did not light the sky: {aurora}, clear {night}");
    let bow = metal_shaders::AtmosphereOverlay {
        rainbow,
        ..Default::default()
    };
    let paint = metal_shaders::AtmosphereOverlay {
        painted_sky: [9.0, 1.0, 0.5, 0.0],
        brush: [3.0, 1.0, 0.35, 400.0],
        ..Default::default()
    };
    let fog = metal_shaders::AtmosphereOverlay {
        fog: metal_shaders::FogOverlay {
            size: [0.5, 0.0, 0.0, 0.0],
            shape: [0.5, 256.0, 24.0, 1.0],
            base: [60.0, 80.0, 2.0, 1.0],
            noise: [8.0, 1.0, 0.3, 0.95],
            light: [1.0, 1.0, 1.0, 0.75],
            ambient: [0.1, 0.1, 0.1, 0.35],
            phase: [0.8, 0.12, 0.1, 0.9],
            scatter: [0.68, 0.55, 0.48, 0.25],
            sun: [0.0, 0.8660254, 0.5, 1.0],
            temporal: [0.0, 0.0, 28.0, 0.0],
            view: [1.0, 0.0, 0.55, 0.0],
        },
        ..Default::default()
    };
    let fogged = read(0.0, true, Some(fog), 0.0, 0.0);
    assert!(fogged.is_finite() && (fogged - day).abs() > 0.01, "no fog in fixture: {fogged}, clear {day}");
    village.set(true);
    let mut dusk = fog;
    let light = SceneSky::new(88.0, 0.0, 0.0).lighting();
    dusk.fog.light[..3].copy_from_slice(&light.direct);
    dusk.fog.ambient[..3].copy_from_slice(&light.ambient_up);
    dusk.fog.sun[..3].copy_from_slice(&light.direction);
    dusk.fog.shape[0] = 0.13 * 0.12;
    dusk.fog.noise[3] = 0.72;
    let sunward = read(88.0, true, Some(dusk), 0.05 / 64.0, 0.0);
    dusk.fog.light[..3].fill(0.0);
    let ambient = read(88.0, true, Some(dusk), 0.05 / 64.0, 0.0);
    eprintln!("fog red {sunward} ambient {ambient} direct {:?}", light.direct);
    assert!(sunward > ambient && sunward - ambient < light.direct[0] * 0.5);
    village.set(false);
    let sky_arc = read(0.0, true, Some(bow), 0.0, 0.0);
    let near_geometry = read(0.0, true, Some(bow), 1.0, 0.0);
    let painted = read(0.0, true, Some(paint), 0.0, 0.0);
    assert!(painted.is_finite() && (painted - day).abs() > 0.01);
    assert!((sky_arc - day).abs() > 0.01, "rainbow did not change the sky: {sky_arc}");
    assert_eq!(near_geometry, day, "rainbow touched near geometry");
    assert!(day.is_finite() && day > 1.0, "no HDR sun at center: {day}");
    assert!(
        (gamma.powf(2.2) / day - 1.0).abs() < 0.01,
        "incorrect gamma: {gamma}, {day}"
    );
    assert!(
        night.is_finite() && night < day / 5.0,
        "night: {night}, day: {day}"
    );
}

#[test]
#[ignore = "requires a real Metal GPU"]
fn original_clouds_render_and_preserve_alpha_across_history_resets() {
    use glam::{Mat4, Vec3};
    use metal_shaders::{CloudFrame, Clouds};

    let mut desc = wgpu::InstanceDescriptor::new_without_display_handle();
    desc.backends = wgpu::Backends::METAL;
    let instance = wgpu::Instance::new(desc);
    let adapter = pollster::block_on(instance.request_adapter(&Default::default())).unwrap();
    let (device, queue) = pollster::block_on(adapter.request_device(&Default::default())).unwrap();
    let bloom = Bloom::new(&device, 0.0).unwrap();
    let mut clouds = Clouds::new(&device).unwrap();
    for (width, height, linear, alto_only) in [
        (48, 32, true, false),
        (65, 41, false, false),
        (48, 32, true, false),
        (64, 48, true, true),
    ] {
        clouds.invalidate();
        let scene = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("Cloud history and resize fixture"),
            size: wgpu::Extent3d {
                width,
                height,
                depth_or_array_layers: 1,
            },
            mip_level_count: 1,
            sample_count: 1,
            dimension: wgpu::TextureDimension::D2,
            format: wgpu::TextureFormat::Rgba16Float,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::COPY_SRC,
            texture_binding_view_dimension: None,
            view_formats: &[],
        });
        let depth = device.create_texture(&wgpu::TextureDescriptor {
            label: Some("Cloud fixture reverse depth"),
            format: wgpu::TextureFormat::Depth32Float,
            usage: wgpu::TextureUsages::RENDER_ATTACHMENT | wgpu::TextureUsages::TEXTURE_BINDING,
            ..scene_descriptor(width, height)
        });
        let view = scene.create_view(&Default::default());
        let depth_view = depth.create_view(&Default::default());
        let projection =
            Mat4::perspective_infinite_reverse_rh(1.2, width as f32 / height as f32, 0.05);
        let camera = Mat4::look_to_rh(Vec3::ZERO, Vec3::new(0.0, 0.8, -0.6), Vec3::Y);
        let rain = if alto_only { 0.0 } else { 1.0 };
        let sky = SceneSky::new(30.0, rain, rain);
        for frame in 0..10 {
            let mut before = device.create_command_encoder(&Default::default());
            drop(before.begin_render_pass(&wgpu::RenderPassDescriptor {
                color_attachments: &[Some(wgpu::RenderPassColorAttachment {
                    view: &view,
                    resolve_target: None,
                    depth_slice: None,
                    ops: wgpu::Operations {
                        load: wgpu::LoadOp::Clear(wgpu::Color {
                            r: 0.1,
                            g: 0.2,
                            b: 0.3,
                            a: 0.375,
                        }),
                        store: wgpu::StoreOp::Store,
                    },
                })],
                depth_stencil_attachment: Some(wgpu::RenderPassDepthStencilAttachment {
                    view: &depth_view,
                    depth_ops: Some(wgpu::Operations {
                        load: wgpu::LoadOp::Clear(0.0),
                        store: wgpu::StoreOp::Store,
                    }),
                    stencil_ops: None,
                }),
                ..Default::default()
            }));
            let (lut, lut_commands) = bloom
                .render_sky_lut(
                    &device,
                    &mut before,
                    &sky,
                    ToneLook::epic(0.0, 1.0, 4.0, 0.0, 100, 1.0, 1.0),
                )
                .unwrap();
            let lut_view = lut.create_view(&Default::default());
            let (prepared, lighting) = clouds
                .prepare(
                    &device,
                    &mut before,
                    &lut_view,
                    &CloudFrame {
                        camera: [0.0, 64.0, 0.0],
                        view_proj: (projection * camera).to_cols_array_2d(),
                        jitter: [0.0; 2],
                        screen: [width, height],
                        day_ticks: if alto_only { 36000.0 } else { 6000.0 } + frame as f64,
                        cloud_height: 192.0,
                        rain,
                        biome_humidity: 0.6,
                        thunder: rain,
                        exposure: 1.0,
                        linear,
                        sky: &sky,
                        settings: metal_shaders::CloudSettings {
                            tier: 1,
                            coverage: if alto_only { -1.0 } else { 0.0 },
                            clear_days: 0.0,
                            storm_deck: if linear { 0.0 } else { 1.0 },
                            storm_horizon: if linear { 0.0 } else { 1.0 },
                            storm_cells: if linear { 0.0 } else { 1.0 },
                            density: 1.0,
                            opacity: 1.0,
                            thickness: 150.0,
                            wind: 1.0,
                            cirrus: !alto_only,
                            altocumulus: if alto_only { 2.0 } else { 0.0 },
                            reflected: true,
                            shadow_strength: 0.8,
                        },
                    },
                )
                .unwrap();
            let commands = clouds
                .record(&device, &view, &depth_view, &lut_view, &sky, &prepared)
                .unwrap();
            queue.submit([before.finish(), lut_commands, lighting, commands]);
        }
        let row_bytes = (width * 8).next_multiple_of(256);
        let output = device.create_buffer(&wgpu::BufferDescriptor {
            label: None,
            size: u64::from(row_bytes * height),
            usage: wgpu::BufferUsages::COPY_DST | wgpu::BufferUsages::MAP_READ,
            mapped_at_creation: false,
        });
        let mut after = device.create_command_encoder(&Default::default());
        after.copy_texture_to_buffer(
            scene.as_image_copy(),
            wgpu::TexelCopyBufferInfo {
                buffer: &output,
                layout: wgpu::TexelCopyBufferLayout {
                    offset: 0,
                    bytes_per_row: Some(row_bytes),
                    rows_per_image: Some(height),
                },
            },
            scene.size(),
        );
        queue.submit([after.finish()]);
        output.map_async(wgpu::MapMode::Read, .., |result| result.unwrap());
        device.poll(wgpu::PollType::wait_indefinitely()).unwrap();
        let bytes = output.get_mapped_range(..).unwrap();
        let mut changed = 0;
        for row in bytes.chunks_exact(row_bytes as usize) {
            for pixel in row[..width as usize * 8].as_chunks::<8>().0 {
                let rgba: [f32; 4] = std::array::from_fn(|i| {
                    half::f16::from_bits(u16::from_le_bytes([pixel[i * 2], pixel[i * 2 + 1]]))
                        .to_f32()
                });
                assert!(
                    rgba.iter().all(|v| v.is_finite() && *v >= 0.0),
                    "invalid cloud pixel: {rgba:?}"
                );
                assert_eq!(rgba[3], 0.375, "clouds changed scene alpha");
                changed += usize::from((rgba[0] - 0.1).abs() > 0.001);
            }
        }
        assert!(
            changed > 0,
            "no clouds rendered at {width}x{height}, linear={linear}, altocumulus only={alto_only}"
        );
    }
}

fn scene_descriptor(width: u32, height: u32) -> wgpu::TextureDescriptor<'static> {
    wgpu::TextureDescriptor {
        label: None,
        size: wgpu::Extent3d {
            width,
            height,
            depth_or_array_layers: 1,
        },
        mip_level_count: 1,
        sample_count: 1,
        dimension: wgpu::TextureDimension::D2,
        format: wgpu::TextureFormat::Rgba16Float,
        usage: wgpu::TextureUsages::RENDER_ATTACHMENT,
        texture_binding_view_dimension: None,
        view_formats: &[],
    }
}
