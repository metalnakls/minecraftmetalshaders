//! Assemble the pinned mcopt-shade modules in ShadeMsl order. Only Horizon
//! adapters and compile-time choices live outside the upstream tree.
macro_rules! shade {
    ($file:literal) => {
        include_str!(concat!("../upstream/metal/src/main/resources/mcopt/shade/", $file, ".metal"))
    };
}

const PRELUDE: &str = concat!(
    "#define MCOPT_SHADE\n#define SHADE_HAZE_EDGE 1\n#define SHADE_HAZE_MIE_G 0.5\n",
    "#define SHADE_RGSS_GATE 1\n#define SHADE_RGSS_ONE 1\n",
    shade!("shade_look"), "\n",
    shade!("shade_common"), "\n",
    shade!("shade_clouds"), "\n",
    shade!("shade_m2"), "\n",
    shade!("shade_dims"), "\n",
    shade!("shade_dynlight"), "\n",
);

#[cfg(target_os = "macos")]
pub(crate) fn post() -> String {
    [
        PRELUDE,
        shade!("shade_post"),
        include_str!("../native/horizon_post.metal"),
        include_str!("../native/paint.metal"),
        include_str!(concat!(env!("OUT_DIR"), "/cloud_bake.metal")),
        include_str!("../native/fog.metal"),
        include_str!(concat!(env!("OUT_DIR"), "/sky_lut.metal")),
    ]
    .join("\n")
}

#[cfg(target_os = "macos")]
pub(crate) fn clouds() -> String {
    [
        PRELUDE,
        shade!("clouds"),
        include_str!("../native/cloud_adapter.metal"),
    ]
    .join("\n")
}

pub(crate) fn surface() -> String {
    [
        include_str!("../native/surface_defines.metal"),
        PRELUDE,
        include_str!("../native/horizon_lighting.metal"),
        shade!("weather_surface"),
        include_str!(concat!(env!("OUT_DIR"), "/water.metal")),
    ]
    .join("\n")
}
