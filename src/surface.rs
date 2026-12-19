use horizon_shader_api::Frame;

// Original surface algorithms, with the address space of CPU-adapted uniforms changed
// to thread-local read-only data. Geometry and resource declarations are the adapter's.
fn adapt_source(header: &str, adapter: &str) -> String {
    let mut source = crate::sources::surface();
    for ty in ["ShadeFrame", "ShadeLook", "ShadeWaterParams"] {
        source = source
            .replace(&format!("constant {ty} &"), &format!("thread const {ty} &"))
            .replace(&format!("constant {ty} *"), &format!("thread const {ty} *"));
    }
    source = source.replace("const constant float4 *m", "thread const float4 *m");
    for entry in ["shade_water_bake_fs", "shade_water_bake_detail_fs"] {
        source = source.replace(
            &format!("fragment half4 {entry}(float4 pos [[position]], thread const ShadeFrame &f [[buffer(16)]])"),
            &format!("static half4 {entry}(float4 pos, thread const ShadeFrame &f)"),
        );
    }
    source + "\n" + header + "\n" + adapter
}

pub fn surface_source(tags: &[(u32, u32)], split: u32, linear: bool) -> String {
    let mut header = String::from("struct HorizonFrame {\n");
    let mut field_end = 0;
    for (index, (field, offset)) in Frame::WGSL.fields.iter().zip(Frame::OFFSETS).enumerate() {
        let (ty, size) = match field.ty {
            "f32" => ("float", 4),
            "u32" => ("uint", 4),
            "i32" => ("int", 4),
            "vec2<u32>" => ("uint2", 8),
            "array<vec4<f32>, 16>" => ("metal::array<float4, 16>", 256),
            "vec2<f32>" => ("float2", 8),
            "vec3<i32>" => ("alignas(16) packed_int3", 12),
            "vec3<f32>" => ("alignas(16) packed_float3", 12),
            "vec4<f32>" => ("float4", 16),
            "mat4x4<f32>" => ("float4x4", 64),
            "array<vec4<f32>, 8>" => ("metal::array<float4, 8>", 128),
            other => panic!("unsupported Metal frame field: {other}"),
        };
        // The API's public field list omits reserved bytes in the uniform.
        let gap = offset - field_end;
        if gap > 0 {
            header += &format!("    uchar _pad{index}[{gap}];\n");
        }
        header += &format!("    {ty} {};\n", field.name);
        field_end = offset + size;
    }
    header += "};\n";
    header += &format!(
        "static_assert(sizeof(HorizonFrame) == {});\n",
        size_of::<Frame>()
    );
    for (field, offset) in Frame::WGSL.fields.iter().zip(Frame::OFFSETS) {
        header += &format!(
            "static_assert(__builtin_offsetof(HorizonFrame, {}) == {offset});\n",
            field.name
        );
    }
    header +=
        &format!("constant uint HZ_SPRITE_SPLIT = {split};\nconstant bool HZ_LINEAR = {linear};\n");
    header += "static uint hzTags(uint layer) { switch(layer) {\n";
    for &(layer, value) in tags {
        header += &format!("case {layer}u: return {value}u;\n");
    }
    header += "default: return 0u; }}\n";
    header += include_str!("../native/horizon_dimensions.metal");
    adapt_source(&header, include_str!("../native/horizon_surface.metal"))
        + include_str!("../native/water_history.metal")
}

pub fn surface_module(
    device: &wgpu::Device,
    tags: &[(u32, u32)],
    split: u32,
    linear: bool,
) -> wgpu::ShaderModule {
    // The adapter binds concrete Metal resource slots, matching the terrain and native-frame
    // layouts in wgpu 31's Metal backend. No untrusted pack enters this passthrough path.
    unsafe {
        device.create_shader_module_passthrough(wgpu::ShaderModuleDescriptorPassthrough {
            label: Some("Original Metal terrain and water"),
            msl: Some(surface_source(tags, split, linear).into()),
            entry_points: [
                "hz_surface_solid",
                "hz_surface_far",
                "hz_surface_overworld",
                "hz_surface_opaque",
                "hz_surface_translucent",
                "hz_surface_quad",
                "hz_water_waves",
                "hz_water_detail",
                "hz_water_mip",
                "hz_water_capture",
                "hz_water_panorama",
            ]
            .into_iter()
            .map(|name| wgpu::PassthroughShaderEntryPoint {
                name: name.into(),
                workgroup_size: (0, 0, 0),
            })
            .collect::<Vec<_>>()
            .into(),
            ..Default::default()
        })
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn terrain_header_covers_the_live_camera_uniform() {
        let source = super::surface_source(&[], 512, true);
        assert!(source.contains("metal::array<float4, 16> dynamic_lights;"));
        assert!(source.contains("uint2 held_item;"));
        assert!(source.contains("__builtin_offsetof(HorizonFrame, biome_key)"));
        assert!(source.contains("alignas(16) packed_int3 camera_block;"));
        assert!(source.contains("__builtin_offsetof(HorizonFrame, camera_block)"));
    }
}
