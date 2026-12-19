// Horizon's frame lanes for the original mcopt dimension lighting.
static bool hzDimensionFrame(constant HorizonFrame &h, thread ShadeFrame &f, thread ShadeLook &l) {
    if (h.dimension == 0 || h.eye_in != 0u || h.blindness > 0.0 || h.darkness > 0.0) return false;
    f.lightDirWorld = float4(h.mods[0].xyz, float(h.dimension == 1));
    f.sunColor = float4(h.mods[1].xyz, 0.0);
    f.ambientSky = float4(h.mods[2].xyz, 0.0);
    f.ambientGround = float4(h.mods[3].xyz, 0.0);
    f.ambientToward = f.ambientAway = float4(h.mods[4].xyz, 0.0);
    f.horizon[SHADE_DP_LAVA] = float4(h.mods[5].xyz, 0.0);
    l.dimTint = float4(0.0, 31.0, 0.0, float(h.dimension == -1 ? 1 : 2));
    l.flash = float4(h.mods[3].w, h.mods[4].w, h.mods[5].w, h.mods[7].y);
    return true;
}

// Copyright 2026 mcopt-shade contributors. Apache-2.0.
// The animated resource-pack texture supplies the moving molten/crust pattern on tops and falls.
// Self-emission is independent of sunlight, biome tint and face shading; the normal post pass adds bloom/halation.
static inline float3 shadeLavaSurface(float3 texel, float3 world, float time, float3 glow) {
	float3 base = float3(shadeToLinear(half3(saturate(texel))));
	float heat = smoothstep(0.08, 0.60, shadeLuma(base));
	float pulse = 1.0 + 0.04 * sin(world.x * 0.7 + world.z * 0.53 + world.y * 0.31 + time * 0.55);
	// Preserve the Horizon brightness and pulse while using upstream molten hues.
	float energy = shadeLuma(base) * (1.4 + 3.6 * heat);
	return glow * (energy * pulse / max(shadeLuma(glow), 1e-5));
}
