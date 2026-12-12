//! Metal option definitions and interpretation. Profile I/O belongs to Horizon.
use horizon_shader_api::{OptionKind, OptionPage, PackOption, PageItem};
use horizon_native_metal_bloom::{CloudMode, FogProfile, LookProfile};

macro_rules! number {
    ($id:literal, $name:literal, $description:literal, $min:expr, $max:expr, $default:expr, $step:expr) => {
        PackOption {
            id: $id.into(),
            name: $name.into(),
            description: $description.into(),
            kind: OptionKind::Float {
                default: $default,
                min: $min,
                max: $max,
                step: $step,
            },
        }
    };
}
macro_rules! toggle {
    ($id:literal, $name:literal, $description:literal, $default:expr) => {
        PackOption {
            id: $id.into(),
            name: $name.into(),
            description: $description.into(),
            kind: OptionKind::Bool { default: $default },
        }
    };
}
macro_rules! choice {
    ($id:literal, $name:literal, $description:literal, $default:expr, [$($label:literal),+]) => {
        PackOption {
            id: $id.into(), name: $name.into(), description: $description.into(),
            kind: OptionKind::Choice { values: vec![$($label.into()),+], default: $default },
        }
    };
}

pub fn options(props: &horizon_java_properties::Properties) -> (Vec<PackOption>, Vec<OptionPage>) {
    let general = vec![
        choice!(
            "mcopt.shade.preset",
            "Preset",
            "Cloud sampling quality and update frequency.",
            1,
            ["Performance", "Balanced", "Quality", "Ultra"]
        ),
        choice!(
            "mcopt.shade.look",
            "Style",
            "Selects the scene lighting and colour grade.",
            0,
            ["Epic", "Storybook", "Natural", "Fantasy"]
        ),
    ];
    let pages = [
        (
            "fog",
            "Fog",
            "Analytic haze or volumetric valley fog.",
            vec![
                choice!(
                    "mcopt.shade.fog.mode",
                    "Fog mode",
                    "Selects classic haze or cloudlike fog banks.",
                    0,
                    ["Classic", "Volumetric"]
                ),
                number!(
                    "mcopt.shade.fog.sigma",
                    "Density",
                    "Changes how quickly fog banks obscure the view.",
                    0.0,
                    0.39,
                    0.13,
                    0.0013
                ),
                number!(
                    "mcopt.shade.fog.coverage",
                    "Coverage",
                    "Sets how much of the land can hold fog.",
                    0.05,
                    0.95,
                    0.72,
                    0.01
                ),
                number!(
                    "mcopt.shade.fog.lid",
                    "Layer thickness",
                    "Sets how many blocks the fog layer can rise.",
                    4.0,
                    200.0,
                    22.0,
                    1.0
                ),
                number!(
                    "mcopt.shade.fog.burnOff",
                    "Morning burn-off",
                    "Controls how much sunlight disperses fog in the morning.",
                    0.0,
                    1.0,
                    1.0,
                    0.01
                ),
            ],
        ),
        (
            "painterly",
            "Painterly",
            "Painted sky and brush effects.",
            vec![
                number!(
                    "mcopt.shade.fantasy.paintedSky",
                    "Painted sky",
                    "Lays painted bands across the sky.",
                    0.0,
                    1.0,
                    0.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.fantasy.painterly",
                    "Brush strength",
                    "Softens the scene into brush strokes while preserving bright light sources.",
                    0.0,
                    1.0,
                    0.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.fantasy.brush",
                    "Brush radius",
                    "Sets the size of the brush in pixels.",
                    2.0,
                    5.0,
                    3.0,
                    0.1
                ),
            ],
        ),
        (
            "lighting",
            "Lighting",
            "Sun, moon and sky brightness.",
            vec![
                number!(
                    "mcopt.shade.user.godrays",
                    "God rays",
                    "Strength of sunlight and moonlight scattered through the air.",
                    0.0,
                    200.0,
                    100.0,
                    1.0
                ),
                number!(
                    "mcopt.shade.user.sunLight",
                    "Sunlight",
                    "How strongly the sun lights surfaces.",
                    0.2,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.moonLight",
                    "Moonlight",
                    "How strongly the moon lights surfaces.",
                    0.2,
                    4.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.skyLight",
                    "Skylight",
                    "Sky light that fills the shadows.",
                    0.2,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.nightEv",
                    "Night brightness",
                    "Exposure adjustment at night, in EV.",
                    -2.0,
                    3.0,
                    0.0,
                    0.1
                ),
            ],
        ),
        (
            "shadows",
            "Shadows",
            "Contact shadows and shadows from clouds.",
            vec![
                toggle!(
                    "mcopt.shade.pcss",
                    "Soft shadows",
                    "Shadows get softer farther from what casts them.",
                    true
                ),
                number!(
                    "mcopt.shade.user.shadowSoftness",
                    "Softness",
                    "How soft the shadow edges become with distance.",
                    0.25,
                    4.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.shadowDist",
                    "Distance",
                    "How far shadows reach. Farther means less detail.",
                    64.0,
                    512.0,
                    128.0,
                    1.0
                ),
                choice!(
                    "mcopt.shade.shadowRes",
                    "Resolution",
                    "Shadow map size. Takes effect when the shader pack loads.",
                    if props
                        .get("mcopt.shade.preset")
                        .is_some_and(|v| v.eq_ignore_ascii_case("ultra"))
                    {
                        2
                    } else {
                        1
                    },
                    ["1024", "2048", "3072", "4096"]
                ),
                toggle!(
                    "mcopt.shade.clouds.shadows",
                    "Cloud shadows",
                    "Clouds darken the ground and water.",
                    true
                ),
                number!(
                    "mcopt.shade.clouds.shadowStrength",
                    "Strength (clouds)",
                    "How much light the clouds block.",
                    0.0,
                    1.0,
                    0.8,
                    0.01
                ),
            ],
        ),
        (
            "colour",
            "Colour and camera",
            "Exposure, colour, bloom and HDR scene brightness.",
            vec![
                number!(
                    "mcopt.shade.ev",
                    "Brightness",
                    "Exposure adjustment, in EV.",
                    -2.0,
                    2.0,
                    0.0,
                    0.1
                ),
                number!(
                    "mcopt.shade.user.saturation",
                    "Saturation",
                    "Colour intensity, in percent.",
                    0.0,
                    150.0,
                    100.0,
                    1.0
                ),
                number!(
                    "mcopt.shade.user.contrast",
                    "Contrast",
                    "Difference between light and dark.",
                    0.7,
                    1.4,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.vibrance",
                    "Vibrance",
                    "Boosts muted colours.",
                    0.0,
                    4.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.temperature",
                    "Temperature",
                    "Warmer or cooler white balance.",
                    -60.0,
                    60.0,
                    0.0,
                    1.0
                ),
                number!(
                    "mcopt.shade.user.tint",
                    "Tint",
                    "Shifts white balance between green and magenta.",
                    -1.0,
                    1.0,
                    0.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.purkinje",
                    "Night blue tint",
                    "Strength of the low-light blue tint.",
                    0.0,
                    2.0,
                    1.0,
                    0.01
                ),
                choice!(
                    "mcopt.shade.exposure",
                    "Exposure",
                    "Automatic adapts to the scene. Fixed uses the reference exposure.",
                    0,
                    ["Auto", "Fixed"]
                ),
                number!(
                    "mcopt.shade.user.autoExposure",
                    "Eye adaptation",
                    "How strongly exposure follows the scene.",
                    0.0,
                    2.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.exposureSpeed",
                    "Adaptation speed",
                    "How quickly exposure responds.",
                    0.2,
                    5.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.bloom",
                    "Bloom",
                    "Glow around bright objects, in percent.",
                    0.0,
                    200.0,
                    100.0,
                    1.0
                ),
                number!(
                    "mcopt.shade.user.vignette",
                    "Vignette",
                    "Corner darkening in low light.",
                    0.0,
                    4.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.hdrSceneBrightness",
                    "HDR scene brightness",
                    "Exposure of the HDR world image.",
                    0.5,
                    2.0,
                    1.0,
                    0.01
                ),
            ],
        ),
        (
            "atmosphere",
            "Atmosphere",
            "Air haze and ground mist.",
            vec![
                number!(
                    "mcopt.shade.user.haze",
                    "Air haze",
                    "Strength of the bluish atmospheric haze, in percent.",
                    0.0,
                    200.0,
                    100.0,
                    1.0
                ),
                number!(
                    "mcopt.shade.user.mist",
                    "Ground mist",
                    "Strength of the low mist.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.morningMist",
                    "Dawn mist",
                    "Amount of extra mist in the morning.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
            ],
        ),
        (
            "clouds",
            "Clouds",
            "Volumetric clouds, weather and reflections.",
            vec![
                choice!(
                    "mcopt.shade.clouds.mode",
                    "Clouds",
                    "Volumetric clouds, Minecraft clouds, or off.",
                    0,
                    ["Volumetric", "Vanilla", "Off"]
                ),
                number!(
                    "mcopt.shade.user.cloudCoverage",
                    "Amount",
                    "Adjusts the weather's natural cloud coverage.",
                    -0.5,
                    0.5,
                    0.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.clearDays",
                    "Clear days",
                    "Sets how often fair-weather days have few clouds.",
                    0.0,
                    1.0,
                    0.35,
                    0.01
                ),
                number!(
                    "mcopt.shade.clouds.stormDeck",
                    "Storm contrast",
                    "Deepens dark cloud bases and brightens their seams.",
                    0.0,
                    1.0,
                    0.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.clouds.stormHorizon",
                    "Storm horizon",
                    "Lightens the distant underside of the overcast deck.",
                    0.0,
                    1.0,
                    0.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.clouds.stormCells",
                    "Thundercloud variation",
                    "Adds broad light and dark areas during thunder.",
                    0.0,
                    1.0,
                    0.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.clouds.alto",
                    "Altocumulus",
                    "Sets the density of the higher, patchy cloud layer.",
                    0.0,
                    2.0,
                    0.0,
                    0.05
                ),
                number!(
                    "mcopt.shade.clouds.density",
                    "Density",
                    "Makes clouds thinner or thicker.",
                    0.3,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.cloudOpacity",
                    "Opacity",
                    "How much the clouds occlude the sky.",
                    0.0,
                    1.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.clouds.thickness",
                    "Thickness",
                    "Height of the cloud layer in blocks.",
                    20.0,
                    600.0,
                    150.0,
                    1.0
                ),
                number!(
                    "mcopt.shade.clouds.wind",
                    "Wind",
                    "How fast clouds move.",
                    0.0,
                    4.0,
                    1.0,
                    0.01
                ),
                toggle!(
                    "mcopt.shade.clouds.cirrus",
                    "Cirrus",
                    "Draw high, thin clouds.",
                    true
                ),
                toggle!(
                    "mcopt.shade.clouds.dome",
                    "Reflected clouds",
                    "Reflect clouds beyond the screen in water.",
                    true
                ),
            ],
        ),
        (
            "water",
            "Water",
            "Water colour, waves, reflections, and foam.",
            vec![
                choice!(
                    "mcopt.shade.water.color",
                    "Colour",
                    "Natural uses each biome's water colour.",
                    0,
                    ["Natural", "Blue", "Turquoise", "Green", "Clear"]
                ),
                number!(
                    "mcopt.shade.water.clarity",
                    "Clarity",
                    "How far you can see into the water, in percent.",
                    25.0,
                    300.0,
                    100.0,
                    1.0
                ),
                number!(
                    "mcopt.shade.waterWaves",
                    "Waves",
                    "Height of the waves.",
                    0.0,
                    2.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.waterReflect",
                    "Reflections",
                    "How strongly the water reflects.",
                    0.0,
                    2.0,
                    1.0,
                    0.01
                ),
                toggle!(
                    "mcopt.shade.user.ssr",
                    "Scene reflections",
                    "Reflect nearby scenery as well as sky.",
                    true
                ),
                toggle!(
                    "mcopt.shade.water.reflSides",
                    "Side reflections",
                    "Remember scenery beyond the screen edges when temporal antialiasing is on.",
                    true
                ),
                toggle!(
                    "mcopt.shade.water.reflHist",
                    "Reflection history",
                    "Stabilize moving reflections when temporal antialiasing is on.",
                    false
                ),
                number!(
                    "mcopt.shade.ssrDist",
                    "Mirror reach",
                    "Distance at which the water can reflect terrain.",
                    32.0,
                    1024.0,
                    512.0,
                    1.0
                ),
                number!(
                    "mcopt.shade.user.glint",
                    "Sun glint",
                    "Bright highlights on the waves.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.caustics",
                    "Caustics",
                    "Strength of the light patterns under water.",
                    0.0,
                    2.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.foam",
                    "Foam",
                    "Foam along the shore.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.refraction",
                    "Refraction",
                    "How much the waves distort the bottom.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.water.falls",
                    "Waterfalls",
                    "Ripples on falling water and whitewater in currents.",
                    0.0,
                    2.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.water.torchCaustics",
                    "Torch caustics",
                    "Torch light patterns under water.",
                    0.0,
                    2.0,
                    1.0,
                    0.01
                ),
            ],
        ),
        (
            "dimensions",
            "Nether and End",
            "Fog, light and sky in other dimensions.",
            vec![
                number!(
                    "mcopt.shade.user.netherFog",
                    "Nether fog",
                    "Density of the Nether's fog.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.netherFogGlow",
                    "Fog glow",
                    "Brightness of the Nether's fog.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.netherLight",
                    "Ambient light",
                    "Brightness of the Nether's ambient light.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.lavaGlow",
                    "Lava glow",
                    "Upward light cast by lava seas.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.endFog",
                    "End fog",
                    "Density of the End's fog.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.endLight",
                    "End light",
                    "Brightness of the End's light.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
                number!(
                    "mcopt.shade.user.endSky",
                    "End sky",
                    "Brightness of the End's sky.",
                    0.0,
                    3.0,
                    1.0,
                    0.01
                ),
            ],
        ),
    ];
    let mut options = general;
    let mut screens = vec![OptionPage {
        id: "general".into(),
        name: "Shader settings".into(),
        description: "Metal shader settings.".into(),
        columns: 2,
        items: (0..options.len()).map(PageItem::Option).collect(),
    }];
    for (id, name, description, group) in pages {
        let start = options.len();
        options.extend(group);
        let next = screens.len();
        screens[0].items.push(PageItem::Page(next));
        screens.push(OptionPage {
            id: id.into(),
            name: name.into(),
            description: description.into(),
            columns: 2,
            items: (start..options.len()).map(PageItem::Option).collect(),
        });
    }
    (options, screens)
}

pub fn from_properties(properties: &horizon_java_properties::Properties) -> LookProfile {
    let number = |key: &str, fallback: f32, min: f32, max: f32| {
        properties
            .get(key)
            .and_then(|value| value.trim().parse::<f32>().ok())
            .filter(|value| value.is_finite())
            .unwrap_or(fallback)
            .clamp(min, max)
    };
    let bloom_percent = properties
        .get("mcopt.shade.user.bloom")
        .and_then(|value| value.trim().parse::<i32>().ok())
        .unwrap_or(100)
        .clamp(0, 200) as u32;
    let user = |key, fallback, min, max| {
        number(&format!("mcopt.shade.user.{key}"), fallback, min, max)
    };
    let enabled = |key| {
        !properties
            .get(key)
            .is_some_and(|v| v.trim().eq_ignore_ascii_case("false"))
    };
    let choice = |key, values: &[&str], default| {
        properties
            .get(key)
            .and_then(|value| {
                values
                    .iter()
                    .position(|v| v.eq_ignore_ascii_case(value.trim()))
            })
            .unwrap_or(default)
    };
    let fantasy_profile = properties
        .get("profile")
        .is_some_and(|v| v.trim().eq_ignore_ascii_case("fantasy"));
    let style = choice(
        "mcopt.shade.look",
        &["epic", "storybook", "natural", "fantasy"],
        if fantasy_profile { 3 } else { 0 },
    );
    let fantasy = |key, fallback, max| {
        if style == 3 {
            number(key, fallback, 0.0, max)
        } else {
            0.0
        }
    };
    let auto = choice("mcopt.shade.exposure", &["auto", "fixed"], 0) == 0;
    let metering = if auto {
        user("autoExposure", 1.0, 0.0, 2.0)
    } else {
        0.0
    };
    let water = choice(
        "mcopt.shade.water.color",
        &["natural", "blue", "turquoise", "green", "clear"],
        if fantasy_profile { 2 } else { 0 },
    );
    let hex = [0u32, 0x3F76E4, 0x43D5EE, 0x4C9E7A, 0xA8E3F0][water];
    let linear = |shift: u32| {
        let c = ((hex >> shift) & 255) as f32 / 255.0;
        if c <= 0.04045 {
            c / 12.92
        } else {
            ((c + 0.055) / 1.055).powf(2.4)
        }
    };
    let water_quality = choice(
        "mcopt.shade.water.quality",
        &["normal", "medium", "fast", "auto"],
        0,
    );
    let ssr = if enabled("mcopt.shade.user.ssr")
        && enabled("mcopt.shade.ssr")
        && !matches!(water_quality, 1 | 2)
    {
        number("mcopt.shade.ssrDist", 512.0, 32.0, 1024.0)
    } else {
        0.0
    };
    LookProfile {
        temperature: number("mcopt.shade.user.temperature", 0.0, -60.0, 60.0),
        bloom_percent,
        vibrance: number("mcopt.shade.user.vibrance", 1.0, 0.0, 4.0),
        exposure_speed: number("mcopt.shade.user.exposureSpeed", 1.0, 0.2, 5.0),
        fog: (choice(
            "mcopt.shade.fog.mode",
            &["classic", "volumetric"],
            usize::from(fantasy_profile),
        ) == 1)
            .then(|| FogProfile {
                sigma: number("mcopt.shade.fog.sigma", 0.13, 0.0, 0.6),
                coverage: number("mcopt.shade.fog.coverage", 0.72, 0.05, 0.95),
                kind: number("mcopt.shade.fog.type", 0.15, 0.0, 1.0),
                floor: 63.0 + number("mcopt.shade.fog.base", 1.0, -64.0, 128.0),
                lid: number("mcopt.shade.fog.lid", 22.0, 4.0, 200.0),
                burn_off: number("mcopt.shade.fog.burnOff", 1.0, 0.0, 1.0),
                haze_residual: number("mcopt.shade.fog.hazeResidual", 0.0, 0.0, 1.0),
                scale: number("mcopt.shade.fog.scale", 0.5, 0.125, 1.0),
                steps: number("mcopt.shade.fog.steps", 24.0, 4.0, 96.0),
            }),
        ray_strength: user("godrays", 100.0, 0.0, 200.0) / 100.0,
        weather: enabled("mcopt.shade.weather"),
        rain_slant: enabled("mcopt.shade.rainSlant"),
        weather_lite: properties
            .get("mcopt.shade.weatherLite")
            .is_some_and(|v| v.trim().eq_ignore_ascii_case("true")),
        weather_flash: if enabled("mcopt.shade.lightning") {
            number("mcopt.shade.flashLight", 5.0, 0.0, 10.0)
        } else {
            0.0
        },
        night_ev: number("mcopt.shade.user.nightEv", 0.0, -2.0, 3.0),
        dark_adapt: number("mcopt.shade.user.darkAdapt", 1.0, 0.0, 2.0),
        rainbow_amount: number("mcopt.shade.user.rainbow", 1.0, 0.0, 2.0),
        aurora_mode: choice("mcopt.shade.aurora", &["off", "auto", "always", "rare"], 1),
        aurora_gain: number("mcopt.shade.user.auroraBrightness", 1.0, 0.0, 3.0),
        painted_sky: [
            number("mcopt.shade.fantasy.paintedSkyStrokes", 9.0, 2.0, 40.0),
            number(
                "mcopt.shade.fantasy.paintedSky",
                if fantasy_profile { 0.55 } else { 0.0 },
                0.0,
                1.0,
            ),
            number("mcopt.shade.fantasy.paintedSkyWander", 0.5, 0.0, 1.0),
            0.0,
        ],
        paint_brush: [
            number("mcopt.shade.fantasy.brush", 3.0, 2.0, 5.0),
            number(
                "mcopt.shade.fantasy.painterly",
                if fantasy_profile { 0.35 } else { 0.0 },
                0.0,
                1.0,
            ),
            number("mcopt.shade.fantasy.grain", 0.35, 0.0, 1.0),
            number("mcopt.shade.fantasy.paintFade", 96.0, 16.0, 512.0),
        ],
        pastel_sky: fantasy(
            "mcopt.shade.fantasy.pastelSky",
            if fantasy_profile { 0.55 } else { 0.0 },
            1.0,
        ),
        fantasy_bloom: fantasy("mcopt.shade.fantasy.bloomDispersion", 0.5, 1.0),
        fantasy_rim: fantasy("mcopt.shade.fantasy.iridescence", 0.5, 2.0),
        fog_motes: fantasy(
            "mcopt.shade.fantasy.motes",
            if fantasy_profile { 0.7 } else { 0.0 },
            2.0,
        ),
        contrast: number("mcopt.shade.user.contrast", 1.0, 0.7, 1.4),
        saturation: number("mcopt.shade.user.saturation", 100.0, 0.0, 150.0) / 100.0,
        tint: number("mcopt.shade.user.tint", 0.0, -1.0, 1.0),
        hdr_scene_brightness: number("mcopt.shade.hdrSceneBrightness", 1.0, 0.5, 2.0),
        shadow_distance: number("mcopt.shade.shadowDist", 128.0, 16.0, 1024.0),
        shadow_softness: if enabled("mcopt.shade.pcss") {
            user("shadowSoftness", 1.0, 0.25, 4.0)
        } else {
            0.0
        },
        style,
        ev: number("mcopt.shade.ev", 0.0, -2.0, 2.0),
        metering,
        purkinje: user("purkinje", 1.0, 0.0, 2.0),
        vignette: user("vignette", 1.0, 0.0, 4.0),
        cloud_mode: match choice(
            "mcopt.shade.clouds.mode",
            &["volumetric", "vanilla", "off"],
            0,
        ) {
            1 => CloudMode::Vanilla,
            2 => CloudMode::Off,
            _ => CloudMode::Volumetric,
        },
        clouds: horizon_native_metal_bloom::CloudSettings {
            tier: choice(
                "mcopt.shade.preset",
                &["performance", "balanced", "quality", "ultra"],
                1,
            ),
            coverage: user("cloudCoverage", 0.0, -0.5, 0.5),
            clear_days: user("clearDays", 0.35, 0.0, 1.0),
            storm_deck: number("mcopt.shade.clouds.stormDeck", 0.0, 0.0, 1.0),
            storm_horizon: number("mcopt.shade.clouds.stormHorizon", 0.0, 0.0, 1.0),
            storm_cells: number("mcopt.shade.clouds.stormCells", 0.0, 0.0, 1.0),
            density: number("mcopt.shade.clouds.density", 1.0, 0.3, 3.0),
            opacity: user("cloudOpacity", 1.0, 0.0, 1.0),
            thickness: number("mcopt.shade.clouds.thickness", 150.0, 20.0, 600.0),
            wind: number("mcopt.shade.clouds.wind", 1.0, 0.0, 4.0),
            altocumulus: number("mcopt.shade.clouds.alto", 0.0, 0.0, 2.0),
            cirrus: enabled("mcopt.shade.clouds.cirrus"),
            reflected: enabled("mcopt.shade.clouds.dome"),
            shadow_strength: if enabled("mcopt.shade.clouds.shadows") {
                number("mcopt.shade.clouds.shadowStrength", 0.8, 0.0, 1.0)
            } else {
                0.0
            },
        },
        clear_water: water == 4,
        water_reflections: horizon_native_metal_bloom::WaterReflectionSettings {
            panorama: if enabled("mcopt.shade.water.pano")
                && enabled("mcopt.shade.water.reflSides")
            {
                number("mcopt.shade.water.reflPano", 1.0, 0.0, 1.0)
            } else {
                0.0
            },
            panorama_interval: number("mcopt.shade.water.reflPanoEvery", 3.0, 1.0, 60.0) as u32,
            panorama_blend: number("mcopt.shade.water.reflPanoBlend", 0.5, 0.02, 1.0),
            temporal: if enabled("mcopt.shade.water.rtr") {
                number("mcopt.shade.water.reflTemporal", 0.8, 0.0, 0.95)
            } else {
                0.0
            },
            history: if properties
                .get("mcopt.shade.water.reflHist")
                .is_some_and(|v| v.trim().eq_ignore_ascii_case("true"))
            {
                number("mcopt.shade.water.reflHistK", 0.85, 0.0, 0.97)
            } else {
                0.0
            },
            clamp_box: number("mcopt.shade.water.reflHistBox", 1.0, 0.001, 16.0),
        },
        surface: [
            [
                user("sunLight", 1.0, 0.2, 3.0),
                user("moonLight", 1.0, 0.2, 4.0),
                user("skyLight", 1.0, 0.2, 3.0),
                user("haze", 100.0, 0.0, 200.0) / 100.0,
            ],
            [
                number("mcopt.shade.waterWaves", 1.0, 0.0, 2.0),
                ssr,
                number("mcopt.shade.waterReflect", 1.0, 0.0, 2.0),
                user("caustics", 1.0, 0.0, 2.0),
            ],
            [
                linear(16),
                linear(8),
                linear(0),
                f32::from(u8::from(water != 0)),
            ],
            [
                number("mcopt.shade.water.clarity", 100.0, 25.0, 300.0) / 100.0,
                user("foam", 1.0, 0.0, 3.0),
                user("refraction", 1.0, 0.0, 3.0),
                user("glint", 1.0, 0.0, 3.0),
            ],
            [
                number("mcopt.shade.water.falls", 1.0, 0.0, 2.0),
                number("mcopt.shade.water.torchCaustics", 1.0, 0.0, 2.0),
                user("mist", 1.0, 0.0, 3.0),
                user("morningMist", 1.0, 0.0, 3.0),
            ],
        ],
        dimensions: [
            "netherFog",
            "netherFogGlow",
            "netherLight",
            "lavaGlow",
            "endFog",
            "endLight",
            "endSky",
        ]
        .map(|k| user(k, 1.0, 0.0, 3.0)),
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::from_properties;
    use horizon_java_properties::Properties;

    #[test]
    fn clear_water_is_distinct_from_natural_and_blue() {
        for (name, clear) in [("natural", false), ("clear", true), ("blue", false)] {
            let file = format!("mcopt.shade.water.color={name}");
            let profile = from_properties(&Properties::load_file(file.as_bytes()).unwrap());
            assert_eq!(profile.clear_water, clear);
            if clear {
                let [r, g, b, weight] = profile.surface[2];
                assert!(0.35 < r && r < g && g < b && b < 0.9);
                assert_eq!(weight, 1.0);
            }
        }
    }

    #[test]
    fn java_look_profile_preserves_fractional_controls() {
        let file = b"mcopt.shade.user.temperature=12\nmcopt.shade.user.bloom=200\n\
            mcopt.shade.user.vibrance=2.2\nmcopt.shade.user.exposureSpeed=0.64\n\
            mcopt.shade.user.nightEv=0.1\nmcopt.shade.user.shadowSoftness=4";
        let profile = from_properties(&Properties::load_file(file).unwrap());
        assert_eq!(profile.temperature, 12.0);
        assert_eq!(profile.bloom_percent, 200);
        assert_eq!(profile.vibrance, 2.2);
        assert_eq!(profile.exposure_speed, 0.64);
        assert_eq!(profile.night_ev, 0.1);
        assert_eq!(profile.shadow_softness, 4.0);
    }
}
