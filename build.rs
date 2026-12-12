use std::{env, fs, path::Path};

fn section<'a>(source: &'a str, start: &str, end: &str) -> &'a str {
    let first = source.find(start).expect("missing upstream shader section");
    source[first..]
        .split_once(end)
        .expect("missing shader section boundary")
        .0
}

// Fail during development if an upstream change invalidates a local adapter.
fn splice(source: &mut String, from: &str, to: &str, count: usize) {
    assert_eq!(source.matches(from).count(), count, "shader hook changed: {from}");
    *source = source.replace(from, to);
}

fn assemble(out: &Path) {
    let clouds = include_str!("upstream/metal/src/main/resources/mcopt/shade/clouds.metal");
    // The fog pipeline only needs the procedural noise and weather kernels.
    let bakes = section(clouds, "// ---- bakes ", "// ---- the layer ");
    fs::write(out.join("cloud_bake.metal"), bakes).unwrap();

    let mut sky = include_str!("upstream/metal/src/main/resources/mcopt/shade/sky_lut.metal").to_owned();
    splice(&mut sky, "smoothstep(0.03, 0.2, dir.y)", "smoothstep(0.0, 0.35, dir.y)", 1);
    splice(
        &mut sky,
        "float pastel = L.fantasyPost.w;",
        "sky = hzDusk(sky, f.sunDirWorld.w, art);\nfloat pastel = L.fantasyPost.w;",
        1,
    );
    fs::write(out.join("sky_lut.metal"), sky).unwrap();

    let water = include_str!("upstream/metal/src/main/resources/mcopt/shade/water.metal");
    let mut waves = section(water, "// ---- waves ", "// ---- screen-space reflections ").to_owned();
    // Horizon samples the signed Laplacian in the fourth channel for fine ripples.
    // The pinned bake leaves that channel empty. Accumulate it in both wave loops.
    splice(
        &mut waves,
        "thread float &height, bool extras",
        "thread float &lap, thread float &height, bool extras",
        1,
    );
    splice(
        &mut waves,
        "height = 0.0;\n\tconst float base",
        "lap = height = 0.0;\n\tconst float base",
        1,
    );
    splice(
        &mut waves,
        "float e = float(exp2(half(s - 1.0) * 1.442695h));",
        "float e = exp(s - 1.0);\n\t\tlap += a * k * k * (c * c - s) * e;",
        2,
    );
    splice(
        &mut waves,
        "float height;\n\tfloat2 g = shadeWavesTiled",
        "float lap, height;\n\tfloat2 g = shadeWavesTiled",
        1,
    );
    splice(
        &mut waves,
        "float height;\n#ifdef SHADE_WATER_DETAIL_EXTRAS",
        "float lap, height;\n#ifdef SHADE_WATER_DETAIL_EXTRAS",
        1,
    );
    splice(&mut waves, "1.0, 0.0, height);", "1.0, 0.0, lap, height);", 1);
    splice(&mut waves, "2.4, height,", "2.4, lap, height,", 2);
    splice(&mut waves, "half(height), 0.0h", "half(height), half(lap)", 2);
    splice(&mut waves, "max_anisotropy(4)", "max_anisotropy(8)", 1);
    let mut surface = include_str!("native/horizon_water.metal").to_owned();
    splice(&mut surface, "// HZ_WAVE_MODULE", &waves, 1);
    fs::write(out.join("water.metal"), surface).unwrap();
}

fn main() {
    assemble(Path::new(&env::var_os("OUT_DIR").unwrap()));
    println!("cargo:rerun-if-changed=native/bridge.m");
    println!("cargo:rerun-if-changed=native/clouds.m");
    #[cfg(not(mcr_native))]
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("macos") {
        cc::Build::new()
            .file("native/bridge.m")
            .file("native/clouds.m")
            .flag("-fobjc-arc")
            .flag("-fblocks")
            .compile("horizon_metal_bloom");
        println!("cargo:rustc-link-lib=framework=Metal");
        println!("cargo:rustc-link-lib=framework=Foundation");
    }
}
