// Copyright 2026 mcopt-shade contributors. Apache-2.0.
#ifndef MCOPT_SHADE_TORCH_LIGHT
#define MCOPT_SHADE_TORCH_LIGHT
#include <metal_stdlib>
using namespace metal;

// Warm direct light close to a flame; weaker surrounding fill becomes neutral without gaining energy.
// The block-light level also supplies a distance estimate for placed torches (whose position is not in the lightmap).
static inline float shadeTorchWarmth(float level) { return smoothstep(0.45, 0.9, level); }
static inline float shadeTorchLuma(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
static inline float3 shadeTorchSpectrum(float3 c, float level) {
	return mix(float3(shadeTorchLuma(c)), c, shadeTorchWarmth(level));
}
// Only ordinary flame-coloured lights use the neutral outer fill. Soul fire and other coloured lights retain their hue.
static inline bool shadeTorchTint(float3 tint) {
	float hi = max(max(tint.r, tint.g), tint.b), lo = min(min(tint.r, tint.g), tint.b);
	return hi - lo <= max(hi, 1e-5) * 0.01;
}
#endif

// Local leaf transmission and cave lighting for Horizon terrain.
static float3 hzLit2(half3 albedo, half3 n, half sky, half block, half shadow, bool thin, bool foliage, constant ShadeFrame &f,
						constant ShadeLook &L, bool leaf = false, float3 toEye = float3(0.0), half3 tint = half3(1.0h)) {
	if (!shadeFeature(L, SHADE_FEATURE_LIGHT_V2)) return shadeLit(albedo, n, sky, block, shadow, thin, foliage, f);
	float3 Ld = f.lightDirWorld.xyz;
	half nl = half(dot(float3(n), Ld));
	half ndl = thin ? half(0.3) + half(0.5) * abs(nl)
		: foliage ? half(0.25) + half(0.75) * saturate(nl) + half(0.5 * L.user0.z) * saturate(-nl) // (1.1) user0.z: leaves' light through them
		: (nl > half(0.0) ? (nl + half(0.08)) / half(1.08) : half(0.0));
	if (L.user2.w > 0.0 && !thin && !foliage) {
		ndl = mix(ndl, half(smoothstep(-0.25, 0.75, float(nl))), half(0.85 * L.user2.w));
	}
	// Leaves are a collection of thin surfaces, not a single hard cube face. Broad transmission follows the view
	// toward the light and stays shadow/skylight gated; the existing leaf-light control scales it without emission.
	if (leaf) {
		half forward = half(pow(saturate(dot(-toEye * rsqrt(max(dot(toEye, toEye), 1e-12)), Ld)), 4.0));
		ndl = 0.35h + 0.55h * saturate(nl)
			+ half(L.user0.z) * (0.22h * saturate(-nl) + 0.38h * forward);
	}
	// Diffuse skylight propagates sideways through openings. Reserve full
	// direct sun for exposed surfaces and keep ambient and torch light separate.
	half gate = smoothstep(half(10.0 / 15.0), half(1.0), sky);
	if (!thin && !foliage && nl <= 0.0h) ndl = 0.0h;
	half3 sun = half3(f.sunColor.xyz);
	half3 direct = sun * (ndl * shadow * gate);
	float2 axis = shadeSkyAxis(f);
	half towardSun = half(dot(float2(n.xz), axis)) * half(0.5) + half(0.5);
	half3 side = mix(half3(f.ambientAway.xyz), half3(f.ambientToward.xyz), towardSun);
	half3 ambient = n.y >= half(0.0) ? mix(side, half3(f.ambientSky.xyz), n.y) : mix(side, half3(f.ambientGround.xyz), -n.y);
	if (leaf) {
		half3 canopy = (half3(f.ambientSky.xyz) + half3(f.ambientToward.xyz) + half3(f.ambientAway.xyz)) / 3.0h;
		ambient = mix(ambient, canopy, 0.45h);
	}
	half g = shadeSkyCurve(sky);
	ambient *= g * (foliage ? half(1.0 + (leaf ? 0.15 : 0.35) * L.user0.z) : half(1.0)) * half3(L.ambientArt.rgb);
	if (L.user2.w > 0.0) {
		ambient *= mix(half3(1.0h), half3(0.94h, 0.96h, 1.10h), half(0.55 * L.user2.w))
			* half(1.0 + 0.0275 * L.user2.w);
	}
	// warm fill where the sun doesn't reach: what the sunlit ground and walls around bounce back
	half3 fill = sun * (half(L.ambientArt.w) * (half(1.0) - shadow * saturate(nl)) * g * g * gate) * half3(L.bounce.rgb);
	half F = block > 0.0h ? shadeBlockCurve(block, shadeIndoor(sky, f), L) : 0.0h;
	if (L.user2.w > 0.0) F = mix(F, half(pow(max(float(block), 1e-3), 2.6)), half(0.5 * L.user2.w));
	half day = half(saturate(f.sunDirWorld.w * 4.0 + 0.2));
	half3 torch = half3(shadeTorchSpectrum(f.ambientBlock.xyz, float(block))) * F * (half(1.0) - half(0.25) * smoothstep(half(0.5), half(1.0), sky) * day);
	// Unlit cave visibility has no coloured illuminant. Actual sky and torch light carry their own colours.
	half3 minimum = half3(half(f.ambientBlock.w));
	if (L.user3.x > 0.0) {
		// Use the surface's skylight, never the camera's: a bright garden seen through a doorway stays bright.
		// Open shade retains sky fill; enclosed surfaces lose more of the artistic ambient and bounce.
		half natural = half(min(L.user3.x, 1.0));
		ambient *= mix(half(1.0), mix(half(0.45), half(0.85), g), natural);
		fill *= mix(half(1.0), mix(half(0.35), half(0.65), g), natural);
		minimum *= mix(half(1.0), half(0.65), natural);
		if (L.user3.x > 1.0) {
			// Above the original Natural look, use another positive attenuation rather than extrapolate
			// the first blend through zero. Torch light and direct sun visibility remain intact.
			half extra = half(L.user3.x - 1.0);
			ambient *= mix(half(1.0), mix(half(0.65), half(0.90), g), extra);
			fill *= mix(half(1.0), mix(half(0.60), half(0.85), g), extra);
			minimum *= mix(half(1.0), half(0.75), extra);
		}
	}
	if (SHADE_CAMERA_UNDERWATER(f)) { // the camera is under water: daylight arrives filtered by the water above
		direct *= half3(0.22h, 0.5h, 0.62h);
		ambient *= half3(0.35h, 0.62h, 0.8h);
		fill *= half3(0.3h, 0.55h, 0.7h);
	}
	half face = half(1.0) - half(0.06) * abs(n.x) * (half(1.0) - abs(n.y));
	// Desaturate only the daylight contribution exposed to rain. Skylight
	// drops one level under an overhang. Leave torch and emissive light intact.
	float3 daylight = float3(albedo) * float3(direct + ambient + fill);
	if (f.weather.x > 0.0 && f.flags.x == 0 && !SHADE_CAMERA_UNDERWATER(f)) {
		float wet = f.weather.x * smoothstep(14.0 / 15.0, 1.0, float(sky));
		daylight = mix(daylight, float3(shadeLuma(daylight)), 0.16 * wet);
	}
	half ember = block > 0.0h ? shadeEmberWeight(albedo, tint, sky, f, L) : 0.0h;
	half3 reflected = shadeEmberAlbedo(albedo, ember);
	float3 lit = (daylight + float3(reflected * torch) + float3(albedo * minimum)) * float(face);
	if (L.user2.z > 0.0 && dot(toEye, toEye) > 1e-4 && dot(toEye, toEye) < 2304.0) {
		float distance = length(toEye);
		float fresnel = pow(1.0 - saturate(dot(float3(n), toEye / distance)), 8.0);
		float edge = smoothstep(0.55, 1.0, fresnel) * (1.0 - smoothstep(16.0, 48.0, distance));
		float3 cold = mix(float3(0.30, 0.95, 1.0), float3(0.75, 0.40, 1.0), saturate(fresnel * 1.6 - 0.3));
		float gate = saturate(float(sky) * 1.2);
		float lightK = saturate(shadeLuma(lit) * 6.0) * (0.25 + 0.75 * gate);
		lit += mix(float3(1.0), cold, 0.35) * (edge * gate * lightK * L.user2.z * 0.30);
	}
	return lit;
}
