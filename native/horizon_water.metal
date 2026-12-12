// Horizon variant with screen clouds, panorama and reflection history bindings.
// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.
//
// mcopt native shading: the water and reflections module (shader bible E14, E15 basics, E26 surface). Original code; the
// techniques are public (Schlick 1994, Walter et al. 2007 GGX, Beer-Lambert, McGuire & Mara 2014 screen-space ray
// marching, Tessendorf 2001 deep-water dispersion, caustics as the inverse Jacobian of the refracted light field).
//
// Assembled by ShadeMsl after shade_common.metal (mcopt.metal.shade.water.ShadeWater.prelude puts the SHADE_* defines in
// front) for the translucent terrain fragment; written as a self-contained include so other water renderers (far terrain,
// Distant Horizons' transparent pass) can call the same functions.
//
// UNITS AND SPACES: shade_common.metal's. Positions are camera-relative world (blocks), +y up. Colours are linear radiance
// BEFORE exposure (what shadeLit returns); the caller applies air fog and the output transform (M1: shadeFogAir +
// shadeFinish; M2 HDR: pre-exposure and the post tonemap). Depth is reversed-Z in [0, 1] (1 near, 0 = sky/clear).
//
// INPUTS (bound by mcwater.m on every shaded encoder, fragment stage):
//   texture(18) sceneCopy  the main pass's colour attachment 0, copied at the switch to translucent terrain: the opaque
//                          scene (sky, terrain, entities) without the translucents. M1: tone-mapped sRGB in RGBA8 (read
//                          back to radiance by shadeWaterSceneRadiance); M2 HDR: pre-exposed linear radiance (MCOPT_HDR or
//                          SHADE_HDR).
//   texture(19) depthCopy  the depth attachment at the same moment (Depth32Float, reversed-Z).
//   texture(20) waves      (SHADE_WAVE_BAKE) the baked wave field, RGBA16F SHADE_WAVE_BAKE_SIZE^2 mipmapped (slope xz, height, Laplacian)
//   texture(21) coarse     the SSR march's half-size nearest depth (R32F reversed-Z), made after the copy
//   buffer(23)  ShadeWaterParams (below). state.x == 1 only after this frame's copy: otherwise callers must not read the
//                          copies (they are 1x1 dummies or last frame's).
//   prev                   (M2 HDR, optional) last frame's finished HDR world (ShadeResources.prevScene: everything incl.
//                          clouds, translucents, Distant Horizons, pre-exposed with ShadeGpu.exposure.z). Where the caller
//                          gives it (ShadeWaterIn.prevExposure > 0), SSR hits take their colour from it (reprojected with
//                          prevViewProj) and the sky reflection reads the rendered sky on screen in the reflected direction
//                          (clouds, sun disc, stars, far LODs) instead of only the atmosphere LUT.
#ifndef MCOPT_SHADE_WATER
#define MCOPT_SHADE_WATER

// (FT2.6) the live pricing / A/B switches (shade_common.metal SHADE_WDEV_IS): this module's flag defines (SHADE_WDEV_ON among them)
// come after shade_common.metal, so its test there never saw them and every variant ran as the default; defined again here
#if defined(SHADE_LEAN_ABOVE) && defined(SHADE_WDEV_ON)
#undef SHADE_WDEV_IS
#define SHADE_WDEV_IS(f, k) (shadeWdev(f) == (k))
#endif
#ifndef SHADE_SSR_THICK_K
#define SHADE_SSR_THICK_K 1.0 // (FT2.6, ShadeWater: mcopt.shade.water.ssrThick) the march's thickness in steps' depth extents
#endif
#ifndef SHADE_SSR_BEHIND
#define SHADE_SSR_BEHIND 0 // (FT2.6, ShadeWater: mcopt.shade.water.ssrBehind) a miss takes the first crossing behind something
#endif
#ifndef SHADE_SSR_STEPS
#define SHADE_SSR_STEPS 16
#endif

// Mirrors mcwater.m's WaterParams (64 bytes, written by ShadeWater.frame).
struct ShadeWaterParams {
	float4 still;  // atlas uv rectangle (u0, v0, u1, v1) of minecraft:block/water_still (all 0: unknown)
	float4 flow;   // the same for minecraft:block/water_flow
	float4 state;  // x 1 when the copies hold this frame's opaque scene, y water surface height above the eye (under water),
	               // z wetness 0..1, w 1 when texture(20) holds this frame's baked waves
	float4 tune;   // x wave strength (mcopt.shade.waterWaves), y SSR max distance (blocks; (1.1) 0 = screen reflections off), z reflection strength, w caustics 0/1
};

constexpr sampler shadeWaterLinear(filter::linear, address::clamp_to_edge, coord::normalized);

// 1 still water, 2 flowing water, 0 another translucent sprite, -1 the sprites are unknown (resource reload).
static inline int shadeWaterSprite(float2 uv, constant ShadeWaterParams &wp) {
	if (wp.still.z <= 0.0) return -1;
	if (all(uv >= wp.still.xy) && all(uv <= wp.still.zw)) return 1;
	if (all(uv >= wp.flow.xy) && all(uv <= wp.flow.zw)) return 2;
	return 0;
}

// ---- reading the copies --------------------------------------------------------------------------------------------------
// Linear view depth (the clip w, blocks along the view axis) of a reversed-Z depth value. Renderpearl's projection keeps
// clip w = -z_view, so z_ndc = -A + B / w with A = proj[2][2], B = proj[3][2] (column-major: [column][row]).
static inline float shadeLinearW(float z, constant ShadeFrame &f) {
	return f.proj[3][2] / max(z + f.proj[2][2], 1e-7);
}

// The scene's linear view depth (clip w: blocks along the view axis) at pixel px of the rendered rect behind the
// translucents, SHADE_WATER_SKY_W where nothing was drawn (sky). The ONE place the module reads the depth copy: with far
// terrain (Distant Horizons, whose depth has its own projection) this becomes a read of the merged scene-distance image
// (far-terrain-plan section 3.2-2; convert if that image holds radial distance), and SSR, refraction, absorption and foam
// all see the LODs.
#define SHADE_WATER_SKY_W 1e6
static inline float shadeWaterSceneW(depth2d<float> depth, uint2 px, constant ShadeFrame &f) {
	float z = depth.read(px);
	return z > 0.0 ? shadeLinearW(z, f) : SHADE_WATER_SKY_W;
}

// A display-referred colour (M1's tone-mapped sRGB) back to linear radiance before exposure: undo the sRGB curve, then
// the hue-preserving tone curve on the brightest channel (shadeOutput keeps the channel ratios below its white blend),
// then the exposure. Clipped highlights come back as ~5.6 / exposure.
static inline float3 shadeWaterDisplayRadiance(half3 stored, float exposure) {
	float3 o = float3(shadeToLinear(stored));
	float mo = max(max(o.r, o.g), max(o.b, 1e-5));
	float tm = min(mo, 0.9985);
	float y = (tm + sqrt(tm * tm + 0.024144 * tm)) * (1.0 / 2.012);    // undo the toe: 1.006 y^2 - tm y - 0.006 tm = 0
	float m = -log2(max(1.0 - y, 1e-4)) * (0.69314718 / 1.1);          // undo 1 - e^-1.1x
	return o * (m / mo) / max(exposure, 1e-6);
}

// The scene copy's value back to linear radiance before exposure. M1 (RGBA8 target): the display transform undone. HDR
// target (MCOPT_HDR, the M2 base, or SHADE_HDR): the copy already holds pre-exposed linear radiance, so only the
// exposure the frame was drawn with (ShadeWaterIn.exposure: sf.time.z in M1, ShadeGpu.exposure.x in M2) is divided out.
static inline float3 shadeWaterSceneRadiance(half3 stored, float exposure) {
#if defined(MCOPT_HDR) || defined(SHADE_HDR)
	return float3(stored) / max(exposure, 1e-6);
#else
	return shadeWaterDisplayRadiance(stored, exposure);
#endif
}

// Under dynamic resolution (TAAU) the world draws into the sub-rect (0, 0, render size) of fixed-size targets, and so
// do the copies: NDC maps to that sub-rect, not to the whole texture. SHADE_WATER_SUBRECT (define it with the TAAU merge,
// where ShadeFrame.screen.xy is the live render size) switches to it; otherwise the render size is the copy's size.
// SSR step jitter: still per pixel without TAA (a fixed pattern); with TAA (SHADE_WATER_TAA) it changes every frame and the
// temporal resolve integrates it into a smooth hit/miss edge instead of the per-quad speckle.
#ifdef SHADE_WATER_TAA
#define SHADE_WATER_NOISE_FRAME(f) ((f).flags2.x)
#else
#define SHADE_WATER_NOISE_FRAME(f) 0
#endif

static inline float2 shadeWaterRenderSize(constant ShadeFrame &f, float2 textureSize) {
#ifdef SHADE_WATER_SUBRECT
	return min(f.screen.xy, textureSize);
#else
	return textureSize;
#endif
}

// HZ_WAVE_MODULE

// ---- screen-space reflections -----------------------------------------------------------------------------------------------
// March a world-space ray (from p0 along unit r, at most maxDist blocks) in screen space against the depth copy: clip-space
// end points (the far one pulled in front of the camera), the segment clipped to the screen, steps spaced denser near the
// start (contact reflections matter most), then 4 bisection steps on the first crossing behind the depth buffer and a
// thickness test in linear depth, so thin things in front of a far background don't smear into long streaks. A crossing
// that fails the thickness test keeps marching (the ray passed behind something). The march costs no more for a longer
// ray: it is in screen space, so distant shores mirror in open water as cheaply as the trees next to it.
//
// Quad-shared (SHADE_SSR_QUAD, the default): the 4 pixels of a 2x2 quad trace ONE ray (their average origin and
// direction) together, each lane marching its own quarter of the segment with a quarter of the steps; the nearest hit
// among the lanes wins and all four take it (quad shuffles). Half-resolution SSR at a quarter of the cost, without a
// separate pass or target; at Retina density, and under the waves' wobble, the 2x2 blocks don't show. Callers must reach it
// in quad-uniform control flow (the water branch is: one triangle per quad, the sprite test is made quad-uniform).

// The setup shared by both variants: screen-space start s0 and extent ds (NDC xy, depth z), false when there is nothing to
// march (the ray starts behind the camera or leaves the screen at once). screenEnd: the segment ends at a screen edge.
static inline bool shadeSsrSegment(float3 p0, float3 r, float maxDist, constant ShadeFrame &f, thread float3 &s0, thread float3 &ds,
                                   thread bool &screenEnd) {
	float4 c0 = f.viewProj * float4(p0, 1.0);
	float4 dc = f.viewProj * float4(r, 0.0);
	float len = maxDist;
	if (dc.w < 0.0) len = min(len, (c0.w - 0.1) / -dc.w * 0.95);
	if (len <= 0.05 || c0.w <= 0.05) return false;
	float4 c1 = c0 + dc * len;
	s0 = c0.xyz / c0.w;
	float3 s1 = c1.xyz / c1.w;
	float2 d = s1.xy - s0.xy;
#ifdef SHADE_SSR_EDGE
	// M2.1: only the top and bottom edges end the segment. Past a side edge the march goes on against the edge column (the
	// reads are clamped), which stands in for what is just off screen: a shore or a tree line that leaves the screen at the
	// side keeps mirroring out to the screen edge instead of fading into the sky fallback (M2's cut-off reflections).
	const float side = 2.0;
#else
	const float side = 1.0;
#endif
	float tx = d.x > 1e-6 ? (side - s0.x) / d.x : d.x < -1e-6 ? (-side - s0.x) / d.x : 1e6;
	float ty = d.y > 1e-6 ? (1.0 - s0.y) / d.y : d.y < -1e-6 ? (-1.0 - s0.y) / d.y : 1e6;
	float tEnd = min(1.0, min(tx, ty));
	if (tEnd <= 0.0) return false;
	screenEnd = tEnd < 1.0;
	ds = (s1 - s0) * tEnd;
	return true;
}

// Current-frame water SSR from mcopt-shade 2.0.1-alpha. The packed min/max pyramid
// opens 128- and 16-pixel intervals only where the ray could cross the depth copy.
static inline float2 shadeSsrhRange16(texture2d<float> pyr, float2 px) { return pyr.read(uint2(px) >> 4u).xy; }
static inline float2 shadeSsrhRange128(texture2d<float> pyr, float2 px, uint row) { return pyr.read((uint2(px) >> 7u) + uint2(0u, row)).xy; }

// The camera-relative world y of the depth copy's value z at pixel position px of the rendered rect
static inline float shadeSsrhY(float2 px, float z, float2 size, constant ShadeFrame &f) {
	float4 v = float4((floor(clamp(px, float2(0.0), size - 1.0)) + 0.5) / size * 2.0 - 1.0, z, 1.0);
	return dot(float4(f.invViewProj[0].y, f.invViewProj[1].y, f.invViewProj[2].y, f.invViewProj[3].y), v)
		/ dot(float4(f.invViewProj[0].w, f.invViewProj[1].w, f.invViewProj[2].w, f.invViewProj[3].w), v);
}

// (candidate 9, Gael 2026-11-10: "debajo del agua se reflejan estos puntitos blancos ... y se hacen como tiras blancas"; a falling
// leaf over the lake mirrored as a tall dark bar) SHADE_SSRH_THICK gives whatever a ray passes behind the depth of a block: right
// for trunks, crowns and houses, wrong for a particle or a dropped item, which then "catches" every ray that passes up to 2 blocks
// behind its few pixels: a streak along those rays (the coarse march rarely landed a step on one, and its jitter averaged it
// away). Whether the thing at pixel px (linear depth wh) is SMALL: nothing of about its depth 0.45 or 0.8 blocks away on screen in
// 8 directions around it (a particle is up to 0.32 wide; a roof's edge or a post is thin one way only: not small). dir: the
// ray's screen direction; pxB: the pixels a block spans at depth 1. A small thing gets no thickness (a ray hits it only where it really crosses it) and never stands in
// for what a ray passed behind. Test crossings within 48 blocks, where individual particles still span enough pixels.
#define SHADE_SSRH_THIN_W 48.0
static inline bool shadeSsrhSmall(depth2d<float> depth, float2 px, float2 dir, float wh, float pxB, float2 top, float A, float B) {
	float e = pxB / max(wh, 0.05);
	if (e < 6.0) return false; // (a block under 6 pixels there: too far to tell)
	float tol = 0.4 + 0.04 * wh;
	float2 n = float2(-dir.y, dir.x);
	// 8 directions (along the ray, across it, the diagonals) at 0.45 and 0.8 blocks: all of them empty. (3 probes, 2026-11-10 x41:
	// on grass and leaves, which are full of holes, they said "small" in one frame and not in the next while walking: the pond's
	// walking flicker 9.2 -> 10.0, against 9.1 without the test.)
	for (int i = 0; i < 8; i++) {
		float2 dq = (i & 1) != 0 ? (dir + ((i & 2) != 0 ? n : -n)) * 0.7071 : ((i & 2) != 0 ? n : dir);
		if ((i & 4) != 0) dq = -dq;
		float za = depth.read(uint2(clamp(px + dq * (0.45 * e), float2(0.0), top)));
		float zb = depth.read(uint2(clamp(px + dq * (0.8 * e), float2(0.0), top)));
		if ((za > 0.0 && abs(B / max(za + A, 1e-7) - wh) < tol) || (zb > 0.0 && abs(B / max(zb + A, 1e-7) - wh) < tol)) return false;
	}
	return true;
}
// How far behind the depth copy (blocks) a ray can be at the first sample behind it when it really crossed that surface since the
// last sample: its own depth step (stepW) and, on one surface (the last sample's depth wp close to wh), what the surface came nearer
static inline float shadeSsrhThin(float wh, float wp, float stepW) {
	float slope = abs(wp - wh);
	return 0.1 + 0.015 * wh + stepW * 1.5 + (slope < 0.3 + 0.03 * wh ? slope : 0.0);
}

// The hit of the screen segment s0 + ds t, t in 0..1 (shadeSsrSegment): (uv over the rendered rect, fade, t), w < 0 for none.
// yFloor: nothing below this camera-relative height can be hit (a ray that rises from a surface: that surface's height - 0.3;
// -1e30 for none; FT1.2's shadeSsrBelowStart, tested at each crossing).
static float4 shadeSsrTrace(float3 s0, float3 ds, bool screenEnd, float yFloor, constant ShadeFrame &f,
                            depth2d<float> depth, texture2d<float> pyr) {
	float2 tex = float2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float A = f.proj[2][2], B = f.proj[3][2];
	float2 a = (s0.xy * 0.5 + 0.5) * size, d = ds.xy * 0.5 * size; // the ray in pixels: a + d t
	float2 top = size - 1.0;
	int n0 = max(int(ceil(length(d) * (1.0 / 128.0))), 1);
	uint org = uint((int(tex.y) + 15) / 16); // the 128-pixel blocks' first row
	float inv0 = 1.0 / float(n0), inv1 = inv0 * 0.125, inv2 = inv1 * 0.125;
	float wStart = B / max(s0.z + A, 1e-7);
	// (2.0.1 fix) foreground occluders closer to camera than water (tall grass, piers) cannot be hit by a receding ray
	float zFg = ds.z <= 0.0 ? (B / max(wStart - 0.15, 0.05) - A) : 2.0;
	bool front = true; // the ray is in front of the scene where the walk stands
	float2 dirO = d / max(length(d), 1e-6); // the ray on screen, and the pixels a block spans at depth 1 (shadeSsrhSmall)
	float pxB = 0.5 * size.y * abs(f.proj[1][1]);
	int budget = 32;
	for (int i = 0; i < n0 && budget > 0; i++) {
		float ta = float(i) * inv0;
		float za = s0.z + ds.z * ta, zb = za + ds.z * inv0;
		float2 r0 = shadeSsrhRange128(pyr, clamp(a + d * (ta + 0.5 * inv0), float2(0.0), top), org);
		if (min(za, zb) > r0.x || r0.x <= 0.0) { front = true; continue; } // in front of everything around it
		if (!front && max(za, zb) < r0.y) continue;          // still behind everything around it
		float2 r1[8];
		for (int j = 0; j < 8; j++) r1[j] = shadeSsrhRange16(pyr, clamp(a + d * (ta + (float(j) + 0.5) * inv1), float2(0.0), top));
		for (int j = 0; j < 8 && budget > 0; j++) {
			float t1 = ta + float(j) * inv1;
			float z1a = s0.z + ds.z * t1, z1b = z1a + ds.z * inv1;
			if (min(z1a, z1b) > r1[j].x || r1[j].x <= 0.0) { front = true; continue; }
			if (!front && max(z1a, z1b) < r1[j].y) continue;
			budget--;
			float zs[9];
			for (int k = 0; k < 9; k++) zs[k] = depth.read(uint2(clamp(a + d * (t1 + float(k) * inv2), float2(0.0), top)));
			for (int k = 0; k < 9; k++) {
				float t = t1 + float(k) * inv2;
				float zr = s0.z + ds.z * t;
				bool fr = zr > zs[k] || zs[k] > zFg;
				// (never the sky: a ray that outruns the far plane is "behind" depth 0)
				if (front && !fr && zs[k] > 0.0 && (yFloor < -1e20 || shadeSsrhY(a + d * t, zs[k], size, f) >= yFloor)) { // the ray went from in front of the scene to behind it since the last sample
					float wh = B / max(zs[k] + A, 1e-7), wr = B / max(zr + A, 1e-7);
					float stepW = abs(wr - B / max(zr - ds.z * inv2 + A, 1e-7));
					float thick = min(2.0, 0.25 * wh + 0.15) + 0.03 * wh + stepW * SHADE_SSR_THICK_K;
					float zp = zs[max(k - 1, 0)];
					float thin = shadeSsrhThin(wh, zp > 0.0 ? B / max(zp + A, 1e-7) : 1e9, stepW);
					if (wr - wh > thin && wh < SHADE_SSRH_THIN_W && shadeSsrhSmall(depth, a + d * t, dirO, wh, pxB, top, A, B)) {
						thick = thin;
					}
					if (wr - wh < thick) {
						float tH = t;
						if (k > 0 && zp > 0.0 && zp <= zFg && zr - ds.z * inv2 > zp
							&& abs(B / max(zp + A, 1e-7) - wh) < thick) {
							float dA = zr - ds.z * inv2 - zp, dB = zs[k] - zr; // in front by dA at the last sample, behind by dB here
							tH = t - inv2 * dB / max(dA + dB, 1e-12);
						}
						float3 sh = s0 + ds * tH;
						float2 uv = sh.xy * 0.5 + 0.5;
						float2 edge = smoothstep(0.0, 0.07, min(uv, 1.0 - uv));
						float fade = edge.x * edge.y * (1.0 - smoothstep(0.6, 1.0, (wr - wh) / thick));
						if (!screenEnd) fade *= 1.0 - smoothstep(0.75, 1.0, tH);
						return float4(uv, fade, tH);
					}
				}
				front = fr;
			}
		}
	}
	return float4(0.0, 0.0, 0.0, -1.0);
}

// Quad reductions by xor shuffles (independent of how the hardware numbers the lanes).
static inline float shadeQuadSum(float v) { v += quad_shuffle_xor(v, 1); return v + quad_shuffle_xor(v, 2); }
static inline float3 shadeQuadSum(float3 v) { v += quad_shuffle_xor(v, 1); return v + quad_shuffle_xor(v, 2); }
static inline float shadeQuadMin(float v) { v = min(v, quad_shuffle_xor(v, 1)); return min(v, quad_shuffle_xor(v, 2)); }
static inline float shadeQuadMax(float v) { v = max(v, quad_shuffle_xor(v, 1)); return max(v, quad_shuffle_xor(v, 2)); }

// The colour (radiance before exposure) at uv over the rendered rect of the copies: from last frame's finished HDR world
// when the caller gives one (prevExposure > 0; reprojected through the depth copy's point with prevViewProj, so it holds
// clouds, translucents and post-VL light too), else from this frame's opaque scene copy.
// M2 HDR: last frame's image is taken before the final pass, which adds the height haze and mist from depth (E06). A
// point read from it (camera-relative p, not the sky) gets that haze here, so mirrored clouds and far shores match what
// the eye sees on screen (without it, clouds the haze brightens on screen mirror as dark "mud slicks" at sunset).
// (FT2.7, audit idx 33) only over the leg from the reflecting surface o to the point (from o's height): the final pass hazes the
// water pixel itself from the camera (the water writes depth), so a haze from the camera here counted that leg twice and far
// shores mirrored milkier than the shores themselves.
static inline float3 shadeWaterHazed(float3 c, float3 p, float3 o, constant ShadeFrame &f, constant ShadeLook *L) {
	float3 s = p - o;
	if (L == nullptr || !shadeFeature(*L, SHADE_FEATURE_HAZE) || f.flags.x != SHADE_DIM_OVERWORLD || f.fogColor.a >= 0.5 || dot(s, s) <= 4.0) return c;
	float3 T;
	float3 S = shadeHazeInscatterFrom(s, f.cameraBlock.y + f.cameraFract.y + o.y, f, *L, 1.0, T);
	return c * T + S;
}

static float3 shadeWaterHitColor(float2 uv, float3 o, float exposure, float prevExposure, constant ShadeFrame &f, constant ShadeLook *L, texture2d<half> scene,
                                 depth2d<float> depth, texture2d<half> prev) {
	float2 tex = float2(depth.get_width(), depth.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	if (prevExposure > 0.0) {
		float z = depth.read(uint2(clamp(uv * size, float2(0.0), size - 1.0)));
		float4 wp = f.invViewProj * float4(uv * 2.0 - 1.0, z, 1.0);
		float3 pw = wp.xyz / wp.w;
		// (FT2.8, audit idx 35) last frame's image is the TAA history: steady, unjittered (as the puddles read it)
		float4 pc = (L != nullptr ? L->prevViewProjNoJitter : f.prevViewProj) * float4(pw, 1.0);
		float2 uvp = pc.xy / pc.w * 0.5 + 0.5;
		if (pc.w > 0.0 && all(uvp > 0.0) && all(uvp < 1.0)) {
			float3 cp = float3(prev.sample(shadeWaterLinear, uvp).rgb) / prevExposure;
			return z > 0.0 ? shadeWaterHazed(cp, pw, o, f, L) : cp; // (FT2.8, idx 34: the sky on screen gets no haze)
		}
#ifdef SHADE_WATER_EDGE_REFL
		// FT1.2: where last frame did not see the point (the side the camera turns toward; SSR's edge-column hits past a side)
		// this frame's opaque copy, hazed like the hits read from last frame (both are taken before the final pass's haze).
		// Unhazed, the far shore and the render distance's fog band mirrored darker and clearer there: a hard slanted seam
		// on the water that swept along while turning (recording rf1-base)
		return shadeWaterHazed(shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, uv * size / tex).rgb, exposure), pw, o, f, L);
#endif
	}
	return shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, uv * size / tex).rgb, exposure);
}

// Use the resolved clouds in-frame and blend into the directional dome at the edges.
// Both maps store unexposed scattered light and transmittance, so their blend is linear.
static float4 shadeWaterClouds(float3 dir, constant ShadeLook &L, texture2d<half> dome, texture2d<half> screen) {
	if (L.clouds0.w < 0.5 || L.clouds1.x < 0.5) return float4(0.0, 0.0, 0.0, 1.0);
	float4 clip = L.viewProjNoJitter * float4(dir, 0.0);
	if (clip.w <= 1e-4) return shadeCloudsDome(dir, L, dome);
	float2 uv = clip.xy / clip.w * 0.5 + 0.5;
	float2 edge = saturate(min(uv, 1.0 - uv) * 10.0);
	float weight = edge.x * edge.y;
	if (weight <= 0.0) return shadeCloudsDome(dir, L, dome);
	float4 live = float4(screen.sample(shadeCloudSampler, uv, level(0.0)));
	if (weight >= 0.999) return live;
	return mix(shadeCloudsDome(dir, L, dome), live, weight);
}

// The sky in the reflected direction r: the atmosphere LUT, or (prevExposure > 0) the rendered sky where r points on
// screen and nothing was drawn there (depth copy = sky): with M2 that is the sky pass, the sun disc and aureole, stars and
// Milky Way, clouds, rain and Distant Horizons' LODs (which the depth copy doesn't hold), so open water mirrors the
// clouds at sunset and the far mountains. Faded into the LUT toward the screen edges. rs: the direction for the rendered
// sky (callers pass the calmer SSR direction: mirrored clouds stay readable instead of shredding into blotches).
static float3 shadeWaterSkyRefl(float3 r, float3 rs, float3 o, float prevExposure, constant ShadeFrame &f, constant ShadeLook *L, texture2d<half> cloudDome,
                                texture2d<half> cloudScreen, texture2d<half> lut, sampler lutS, depth2d<float> depth, texture2d<half> prev) {
	float3 sky = shadeSkyLookup(r, lut, lutS, f);
	// M3: the volumetric clouds in that direction from their reflection dome (off-screen directions; on screen the rendered
	// sky below holds them, already with their aerial perspective)
	bool volumetricClouds = L != nullptr && L->clouds0.w > 0.5;
#ifdef SHADE_WATER_EDGE_REFL
	// FT1.2: the dome along the rendered sky's (calm) direction rs: a cloud keeps its shape where the mirrored sky fades from
	// the screen into the dome below (along r the ripples shredded it into blotches there)
	bool domeSides = volumetricClouds && L->clouds1.x > 0.5;
	float3 rd = rs;
#else
	float3 rd = r;
#endif
	if (volumetricClouds) {
		float4 cd = shadeWaterClouds(rd, *L, cloudDome, cloudScreen);
		sky = sky * cd.a + cd.rgb;
	}
	if (prevExposure > 0.0) {
		float4 c = f.viewProj * float4(rs, 0.0); // a direction: the point at infinity
		if (c.w > 1e-4) {
			float2 uv = c.xy / c.w * 0.5 + 0.5;
#ifdef SHADE_SSR_EDGE
			// M2.1: off a side the edge column stands in for the sky there (it changes slowly sideways): no side fade, the
			// weight halves by NDC +-2 (uv -0.5 / 1.5)
			float wgt = saturate(min(uv.y, 1.0 - uv.y) * 12.0) * (1.0 - 0.5 * smoothstep(0.0, 0.5, abs(uv.x - 0.5) - 0.5));
#ifdef SHADE_WATER_EDGE_REFL
			// FT1.2: with the clouds' reflection dome (the sky and its clouds by direction) the edge column smeared the clouds
			// sideways, and where the mirrored direction left the screen a hard slanted seam crossed the water (clouds appeared
			// and vanished on it while turning): the rendered sky fades into the dome over the last 1/8 of the screen instead,
			// at the sides as at the top. (SSR's terrain hits past a side still use the edge column: M2.1's shores.)
			if (domeSides) wgt = saturate(min(uv.x, 1.0 - uv.x) * 8.0) * saturate(min(uv.y, 1.0 - uv.y) * 8.0);
#endif
			uv.x = saturate(uv.x);
#else
			float2 edge = saturate(min(uv, 1.0 - uv) * 12.0);
			float wgt = edge.x * edge.y;
#endif
			if (wgt > 0.0) {
				// what is on screen in that direction counts where it is the sky, a cloud, or terrain at the edge of the
				// render distance (all of which mirror like the sky); anything nearer isn't what the water sees in that
				// direction (a tree on a hill would ghost into the reflection where SSR missed the hill): the LUT there
				float2 size = shadeWaterRenderSize(f, float2(depth.get_width(), depth.get_height()));
				float z = depth.read(uint2(clamp(uv * size, float2(0.0), size - 1.0)));
				float3 pw = float3(0.0);
				if (z > 0.0) {
					float4 h = f.invViewProj * float4(uv * 2.0 - 1.0, z, 1.0);
					pw = h.xyz / h.w;
					bool cloud = !volumetricClouds && pw.y + f.cameraBlock.y + f.cameraFract.y > 150.0; // vanilla's cloud layer (nothing else stands that high)
					if (!cloud) wgt *= smoothstep(160.0, 320.0, shadeLinearW(z, f));
				}
				if (wgt > 0.0) {
					float4 pc = (L != nullptr ? L->prevViewProjNoJitter : f.prevViewProj) * float4(rs, 0.0); // (FT2.8, idx 35)
					float2 uvp = pc.xy / max(pc.w, 1e-4) * 0.5 + 0.5;
					float3 s = float3(prev.sample(shadeWaterLinear, saturate(uvp)).rgb) / prevExposure;
					if (z > 0.0) {
						s = shadeWaterHazed(s, pw, o, f, L);
					} else if (rs.y > 0.02 && !volumetricClouds) {
						// nothing in the opaque depth copy, but clouds (drawn after it) may be in last frame's image: where it
						// differs from the plain sky in that direction, haze it as far as the cloud layer (on screen the final
						// pass hazes clouds from the main depth; unhazed they mirror as dark slabs)
						float3 plain = shadeSkyLookup(rs, lut, lutS, f);
						float ls = shadeLuma(plain);
						float cloudy = saturate(abs(shadeLuma(s) - ls) / max(ls, 1e-5) * 4.0);
						if (cloudy > 0.0) {
							float tc = min((192.5 - f.cameraBlock.y - f.cameraFract.y) / rs.y, 640.0);
							if (tc > 2.0) s = mix(s, shadeWaterHazed(s, rs * tc, float3(0.0), f, L), cloudy);
						}
					}
					sky = mix(sky, s, wgt);
				}
			}
		}
	}
	return sky;
}

// Radiance and weight at the first geometric intersection. The trace is deterministic
// and uses this frame's opaque copy; no temporal history or panorama is required.
static float4 shadeSsrWithDistance(float3 p0, float3 r, float maxDist, float exposure, float prevExposure, constant ShadeFrame &f,
                       constant ShadeLook *L, texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<float> pyr, bool track, thread float &distance) {
	float3 s0, ds;
	bool screenEnd;
	if (!shadeSsrSegment(p0, r, maxDist, f, s0, ds, screenEnd)) return 0.0;
	float yFloor = r.y > 0.0 ? p0.y - 0.3 : -1e30;
	float4 hit = shadeSsrTrace(s0, ds, screenEnd, yFloor, f, depth, pyr);
	if (hit.w < 0.0) return 0.0;
	if (track) {
		float2 size = float2(depth.get_width(), depth.get_height());
		uint2 pixel = uint2(clamp(hit.xy * size, float2(0.0), size - 1.0));
		float z = depth.read(pixel);
		float4 point = f.invViewProj * float4(hit.xy * 2.0 - 1.0, z, 1.0);
		if (z > 0.0 && abs(point.w) > 1e-6) distance = length(point.xyz / point.w - p0);
	}
	return float4(shadeWaterHitColor(hit.xy, p0, exposure, prevExposure, f, L, scene, depth, prev), hit.z);
}

static float4 shadeSsr(float3 p0, float3 r, float maxDist, float exposure, float prevExposure, constant ShadeFrame &f,
                       constant ShadeLook *L, texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<float> pyr) {
    float distance = -1.0;
    return shadeSsrWithDistance(p0, r, maxDist, exposure, prevExposure, f, L, scene, depth, prev, pyr, false, distance);
}

// Water reflection history and directional panorama from mcopt-shade at dd32304.
// Matrices in ShadeFrame use Metal's y-down clip-space convention.
struct WaterReflectionParams {
	float4 mode; // reflection-history weight, previous valid, tag, clamp box
	float4 panorama; // camera minus panorama anchor, panorama blend strength
	float4 move; // previous camera minus old panorama anchor, reset flag
	float4 tuning; // panorama update blend, previous world valid, RTR strength, reserved
};

static inline float2 shadePanoUv(float3 d) {
	float az = atan2(d.z, d.x) * 0.15915494;
	float sy = d.y >= 0.0 ? sqrt(d.y) : -sqrt(-d.y);
	return float2(az < 0.0 ? az + 1.0 : az, saturate((sy + 0.5) * (1.0 / 1.5)));
}
static inline float3 shadePanoDir(float2 uv) {
	float sy = uv.y * 1.5 - 0.5;
	float y = sy * abs(sy);
	float rh = sqrt(max(1.0 - y * y, 0.0));
	float az = uv.x * 6.2831853;
	return float3(cos(az) * rh, y, sin(az) * rh);
}

#define SHADE_PANO_SCALE 8.0

static inline float4 shadeWaterPano(float3 p0, float3 r, float t0, float yFloor, float3 anchorDelta, constant ShadeFrame &f,
                                   constant ShadeLook *L, texture2d<half> pano, thread float &distance) {
	constexpr sampler wrapU(filter::linear, s_address::repeat, t_address::clamp_to_edge);
	float3 eye = shadeEye(f.invViewProj);
	float3 o = p0 - eye + anchorDelta;
	float tp = t0 * 0.6, t = t0;
	for (int i = 0; i < 6; i++) {
		float3 q = o + r * t;
		float dq = length(q);
		float a = float(pano.sample(wrapU, shadePanoUv(q / max(dq, 1e-6)), level(0.0)).a);
		if (a > 0.5 && a < dq) { // behind what was seen there: where between the last step and this one
			float lo = tp, hi = t;
			for (int j = 0; j < 2; j++) {
				float m = 0.5 * (lo + hi);
				float3 qm = o + r * m;
				float dm = length(qm);
				float am = float(pano.sample(wrapU, shadePanoUv(qm / max(dm, 1e-6)), level(0.0)).a);
				if (am > 0.5 && am < dm) hi = m; else lo = m;
			}
			float3 qh = o + r * hi;
			float dh = length(qh);
			float3 dirH = qh / max(dh, 1e-6);
			half4 c = pano.sample(wrapU, shadePanoUv(dirH), level(0.0));
			float ca = float(c.a);
			if (ca > 0.5 && ca < 50000.0 && dh - ca < 2.0 + 0.1 * dh && (eye.y - anchorDelta.y + dirH.y * ca) >= yFloor) {
				distance = hi;
				float3 rgb = float3(c.rgb) * (1.0 / SHADE_PANO_SCALE);
				return float4(shadeWaterHazed(rgb, p0 + r * hi, p0, f, L), 1.0);
			}
		}
		tp = t;
		t *= 2.0;
		if (tp > 600.0) break;
	}
	return float4(0.0);
}
// Whether the march above is worth making for the mirrored ray p0 + r t, and from where: x how far its vanishing point is past a
// SIDE of the screen (0: inside, the screen march saw all of the ray; 1: outside), y the distance at which the ray leaves the
// screen. Only the sides: most rays that leave the screen go out through the top into the sky (looking down at a lake nearly all
// of them do, and testing those cost 0.3 ms, price-1 2026-11-09), and it is at the sides that Gael saw the reflections cut off.
static inline float2 shadeWaterPanoWanted(float3 p0, float3 r, constant ShadeFrame &f) {
	float4 dc = f.viewProj * float4(r, 0.0);
	float outside = dc.w <= 1e-4 ? 1.0 : smoothstep(1.0, 1.1, abs(dc.x) / dc.w);
	if (outside <= 0.0) return float2(0.0);
	// where x / w = +-1 or y / w = 1 along c0 + dc t: the first one ahead
	float4 c0 = f.viewProj * float4(p0, 1.0);
	float3 den = float3(dc.x - dc.w, dc.x + dc.w, dc.y + dc.w);
	float3 te = float3(c0.w - c0.x, -c0.w - c0.x, -c0.w - c0.y) / select(den, float3(1e-6), abs(den) < 1e-6);
	te = select(te, float3(1e6), te <= 0.0);
	return float2(outside, clamp(min(te.x, min(te.y, te.z)), 1.0, 400.0));
}

// ---- optics -------------------------------------------------------------------------------------------------------------------
// Schlick's Fresnel for water (n = 1.333, f0 = 0.0204), cosine on the air side.
static inline float shadeWaterFresnel(float cosT) {
	float m = 1.0 - saturate(cosT);
	float m2 = m * m;
	return 0.0204 + 0.9796 * m2 * m2 * m;
}

// GGX (Trowbridge-Reitz) specular of the sun or moon off a surface with normal n, viewed along v (camera to point),
// light from unit l; alpha = roughness^2. Radiance per unit sunColor (irradiance / pi), Smith-correlated visibility.
static inline float shadeGgxSpec(float3 n, float3 v, float3 l, float alpha) {
	float3 h = normalize(l - v);
	float nh = saturate(dot(n, h)), nl = saturate(dot(n, l)), nv = max(dot(n, -v), 1e-3);
	float a2 = alpha * alpha;
	float dd = nh * nh * (a2 - 1.0) + 1.0;
	float D = a2 / (3.14159265 * dd * dd);
	float gv = nl * sqrt(nv * nv * (1.0 - a2) + a2), gl = nv * sqrt(nl * nl * (1.0 - a2) + a2);
	float vis = 0.5 / max(gv + gl, 1e-5);
	return 3.14159265 * D * vis * nl * shadeWaterFresnel(dot(h, -v));
}

// Absorption (1/block) from the biome's water colour (the vertex tint, linear): pure water's red-first absorption plus the
// tint's own darkness per channel (vanilla's default blue gives clear teal shallows and deep blue; swamp water turns green
// and murky; warm oceans stay clear cyan).
static inline float3 shadeWaterSigmaALin(float3 tintLinear) {
	float3 t = max(tintLinear, float3(0.004));
	return float3(0.26, 0.07, 0.035) + 0.09 * -log(t);
}
static inline float3 shadeWaterSigmaA(half3 tint) {
	return shadeWaterSigmaALin(float3(shadeToLinear(tint)));
}
#define SHADE_WATER_SIGMA_S 0.022 // scattering (1/block), grey: the blue of deep water comes from absorbing red and green

// A 2D value noise in [0, 1] (smooth, cheap: four hashed lattice corners), for the foam's patches.
static inline float shadeWaterHash2(float2 c) {
	uint2 i = uint2(int2(c) + int2(32768));
	uint h = i.x * 0x8da6b343u ^ i.y * 0xd8163841u;
	h = (h ^ (h >> 15)) * 0x2c1b3c6du;
	h ^= h >> 12;
	return float(h & 0xffffu) * (1.0 / 65535.0);
}
static inline float shadeWaterValueNoise(float2 x) {
	float2 i = floor(x), fr = x - i;
	float2 u = fr * fr * (3.0 - 2.0 * fr);
	float a = shadeWaterHash2(i), b = shadeWaterHash2(i + float2(1, 0)), c = shadeWaterHash2(i + float2(0, 1)), d = shadeWaterHash2(i + float2(1, 1));
	return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}
// Camera-relative position of the depth copy's pixel q (over the rendered rect of size `size`).
static inline float3 shadeWaterViewPoint(depth2d<float> depth, uint2 q, float2 size, constant ShadeFrame &f) {
	float z = depth.read(q);
	float4 h = f.invViewProj * float4((float2(q) + 0.5) / size * 2.0 - 1.0, max(z, 1e-7), 1.0);
	return h.xyz / h.w;
}

#ifdef SHADE_WATER_DETAIL
#define SHADE_WATER_DETAIL_SCALE 3.3  // the fine ripples: the baked field this many times smaller
#define SHADE_WATER_DETAIL_AMP 0.30   // their height scale (slopes: x SHADE_WATER_DETAIL_SCALE)
#define SHADE_WATER_LONG 0.6          // the long waves' scale
#define SHADE_WATER_PIXEL 0.7         // how far the near ripples' sample point is pulled to its 1/16-block cell's centre
// The detail sample's rotation R (53 degrees) and its transpose; the detail field's coordinates for absolute xz x.
static inline float2 shadeWaterRot(float2 v) { return float2(0.6 * v.x - 0.8 * v.y, 0.8 * v.x + 0.6 * v.y); }
static inline float2 shadeWaterRotT(float2 v) { return float2(0.6 * v.x + 0.8 * v.y, -0.8 * v.x + 0.6 * v.y); }
// (no drift of its own: its layer, texture(22), is baked SHADE_WATER_DETAIL_SPEED times faster)
#ifndef SHADE_WATER_PATTERN_FAR
#define SHADE_WATER_PATTERN_FAR 0.075 // the pixel pattern ends at this footprint (blocks/pixel), faded from 0.6x of it
#endif
#ifndef SHADE_WATER_DETAIL_FAR
#define SHADE_WATER_DETAIL_FAR 96.0  // no detail sample beyond this (faded out from 0.6x of it; the wave strength is ~0.35 there, the mips
                                     // have averaged most ripples away, and the bay view costs ~0.06 ms less than at 140)
#endif
static inline float2 shadeWaterDetailXZ(float2 x) {
	return shadeWaterRot(x) * SHADE_WATER_DETAIL_SCALE + float2(23.7, 41.3);
}
#endif

// (FT2.11, mcopt.shade.water.falls = ShadeWaterIn.cave.w, Gael 2026-10-11: water "cayendo o en cascada se ve muy lisa por afuera y muy
// cuadrada") Moving water, after Photon (MIT snapshot 26c2906e: flowing water's waves run along the current and are ~2-5x stronger
// than still water's) and Complementary / BSL (their waves are laid on every face of the water, the sides too; technique only):
// All of it only in the translucent terrain's variant drawn while moving water is within ~96 blocks (WaterFlowScan; SHADE_LEAN_NOFALLS
// = none near: FT2.10's code exactly, the water shader being bound by registers), faded out from SHADE_WATER_FALL_RANGE x 2/3 to
// SHADE_WATER_FALL_RANGE blocks (inside the scanned box: the switch of variant never shows).
//  - a current (flowing water's top faces, which already carry their waves downstream) roughens them by 1 + SHADE_WATER_FLOW_ROUGH k
//    (the calm of a lake isn't a stream's). (Drawing them out along the flow into streaks was tried and dropped: +0.11 ms on every
//    water pixel, the water shader being bound by registers; Photon doesn't either: its current only aims and speeds its waves.)
//  - falling water's sides get the wave field too, finer and drawn out downward, sliding down, and white water (shadeWaterFallNormal,
//    shadeWaterFallFoam: by the terrain fragment around shadeWaterSurface).
// k: ShadeWaterIn.cave.w (1 = this look, 0 = FT2.10's).
#define SHADE_WATER_FLOW_ROUGH 1.4
#define SHADE_WATER_FALL_RANGE 96.0
// The look's strength at camera-relative p: k, faded out toward SHADE_WATER_FALL_RANGE.
static inline float shadeWaterMoving(float k, float3 p) {
	return k * (1.0 - smoothstep(SHADE_WATER_FALL_RANGE * (2.0 / 3.0), SHADE_WATER_FALL_RANGE, length(p)));
}

// ---- the surface ------------------------------------------------------------------------------------------------------------
struct ShadeWaterIn {
	float3 p;        // camera-relative position of the surface fragment
	float3 nFace;    // geometric face normal, turned toward the camera ((FT2.11) on falling water's sides tilted by their ripples: shadeWaterFallNormal)
	float footprint; // blocks per pixel on the surface (wave LOD)
	float2 flowDir;  // world xz direction of the current (flowing water's top faces), 0 for still water
	float2 pixel;    // fragment position (pixels, = memory row order of the copies)
	float depth;     // the fragment's depth (reversed-Z)
	half3 tint;      // vertex colour: biome water colour x vanilla AO
	half sky;        // sky light 0..1
	half shadow;     // sun/moon visibility at the surface (shadow map)
	half4 cave;      // (FT2.10) water the sky doesn't light (shadeWaterAbove): x the torch light's caustics weight, y the ripples' share in its
	                 // reflections, z its surroundings' share in them (the sky's shape in the place's light), w (FT2.11) moving water's look
	                 // (mcopt.shade.water.falls, ShadeLook.bloom.w; 0 = FT2.10): ripples on falling water's sides, rougher streaky currents
	float3 lit;      // light on an upward white surface (shadeLit(1, up, ...)): sun, sky and block light, radiance
	float4 dxz;      // screen derivatives of the position's xz (dfdx(p).xz, dfdy(p).xz): the baked waves' mip/anisotropy
	float exposure;  // the exposure this frame is drawn with (M1: sf.time.z; M2 HDR: ShadeGpu.exposure.x)
	float prevExposure; // M2 HDR: the exposure `prev` was drawn with (ShadeGpu.exposure.z); 0 = no prev (M1, first frame)
	constant ShadeLook *look; // M2 HDR: the art layer (haze for what is read from `prev`); nullptr otherwise
	float3 fog;      // the game's fog colour as radiance before exposure (the water seen from below, the TIR fallback)
	float4 detail;   // (SHADE_WATER_DETAIL, top faces) shadeWaterDetailIn: xy fine-ripple slope (world, before the strength),
	                 // z their height, w the pixel pattern; 0 where not computed
};

#ifdef SHADE_WATER_DETAIL
// M2.1's fine ripples on a top face (and, with the camera under water, the surface seen from below): the detail octave's slope (world units, before the wave strength), its height and the
// pixel pattern, for ShadeWaterIn.detail. The long swell alone read as smooth, blobby "clay" (and bent the bottom like
// jelly): calmer long waves plus a sample of the detail layer (the same wave set baked SHADE_WATER_DETAIL_SPEED times faster,
// shade_water_bake_detail_fs), SHADE_WATER_DETAIL_SCALE times smaller and turned 53 degrees, gives fine ripples (with their
// own mips: no shimmer far away; faded out by SHADE_WATER_DETAIL_FAR, where the waves are calm anyway). The slope of h(s R x) is s R^T grad h.
// Near the camera the sample point is pulled toward the centre of its 1/16-block cell (the block texture's pixel grid), so
// the ripples read like the pixel-art water texture, but each cell's value changes smoothly with time (no 10 fps texture
// animation steps); the snap ends before a cell gets smaller than a pixel (it would alias). Pattern: the crest-ness out to
// a footprint of SHADE_WATER_PATTERN_FAR blocks/pixel (0 farther): minus the field's Laplacian, which the shortest waves
// dominate (cell-sized features, not the swell), in standard deviations (sd 0.19). It must end with the cell snap: past
// it the unsnapped Laplacian of the two shortest (regular, plane) waves reads as a diamond lattice on mid-distance water
// (seen from a hill; out to 0.12 it did).
// Called by the terrain fragment before shadeWaterSurface: written inside shadeWaterNormal (inlined into the surface from
// above and from below, SSR, caustics), any version of it made the Metal compiler service crash building the HDR translucent
// pipeline (XPC_ERROR_CONNECTION_INTERRUPTED, macOS 26.6, M4), and as a noinline call it cost ~0.2 ms more in the bay
// view (WATER_M21.md, wp3 vs wp4).
// (no anisotropy: the long-wave sample carries it; the detail matters near the camera, where the footprint is round)
constexpr sampler shadeWaveDetailSampler(filter::linear, mip_filter::linear, address::repeat);
static inline float4 shadeWaterDetailIn(ShadeWaterIn w, constant ShadeFrame &f, texture2d<half> waves) {
	const float s = SHADE_WATER_DETAIL_SCALE;
	float far = 1.0 - smoothstep(0.6 * SHADE_WATER_DETAIL_FAR, SHADE_WATER_DETAIL_FAR, length(w.p));
	if (far <= 0.0) return float4(0.0);
	float t = shadeWaterTime(f);
	float2 xa = shadeWaterXZ(w.p.xz, f);
	float2 x = xa - w.flowDir * (t * SHADE_WATER_FLOW_SPEED); // as shadeWaterNormal: flowing water carries its waves downstream
	float2 cell = (floor(xa * 16.0) + 0.5) * (1.0 / 16.0) - w.flowDir * (t * SHADE_WATER_FLOW_SPEED);
#ifdef SHADE_WATER_SMOOTH
	// FT1.3 (style photon): no 1/16-block cells and no crest pattern: each cell tilted the reflection on its own, and mirrored
	// clouds and shores broke into small rectangles (Gael: "reflejos pixeleados")
	float q = 0.0, nearP = 0.0;
#else
	float near = 1.0 - smoothstep(0.03, 0.065, w.footprint);
	float q = near * SHADE_WATER_PIXEL;
	float nearP = 1.0 - smoothstep(0.6 * SHADE_WATER_PATTERN_FAR, SHADE_WATER_PATTERN_FAR, w.footprint);
#endif
	float g = (1.0 - q) * (s / SHADE_WAVE_TILE); // a snapped coordinate changes slower across the pixel
	half4 d = waves.sample(shadeWaveDetailSampler, shadeWaterDetailXZ(mix(x, cell, q)) * (1.0 / SHADE_WAVE_TILE),
	                       gradient2d(shadeWaterRot(w.dxz.xy) * g, shadeWaterRot(w.dxz.zw) * g));
	return float4(shadeWaterRotT(float2(d.xy)) * (s * far), float(d.z) * far, -float(d.w) * (nearP / 0.19));
}
#endif

#ifdef SHADE_WATER_SMOOTH
#ifndef SHADE_WATER_CALM
#define SHADE_WATER_CALM 0.55 // the waves' slopes in clear weather (x the M2.1 set); rain brings them back to 1 (and on, x 2.6)
#endif
// FT1.3 (style photon, after Photon's calm, mirror-like water: technique only, our own code): how much of the wave slopes the
// surface shows at camera-relative p. Calmer in clear weather; patches of calmer and rougher water ~200 blocks across that
// drift slowly (wind gusts, so a still lake isn't one repeated tile); flatter at grazing view angles, where the far surface
// mirrors the sky and shores like a calm lake does (and the waves would only alias into noise).
// x: the long swell's factor; y: the fine ripples' (they make the texture: they break the mirrored images into streaks and
// the sun into sparkles, as on real water, while the calm swell keeps far shores and clouds readable).
#ifndef SHADE_WATER_RIPPLE
#define SHADE_WATER_RIPPLE 2.0 // the fine ripples' slopes in clear weather (x the M2.1 detail layer)
#endif
static inline float2 shadeWaterCalm(float3 p, constant ShadeFrame &f, constant ShadeWaterParams &wp) {
	float t = shadeWaterTime(f);
	float2 x = shadeWaterXZ(p.xz, f);
	float patch = shadeWaterValueNoise(x * (1.0 / 190.0) + float2(t * 0.011, t * 0.007));
	float3 v = normalize(p - shadeEye(f.invViewProj));
	float graze = 0.55 + 0.45 * smoothstep(0.0, 0.1, abs(v.y));
	float rain = saturate(wp.state.z);
	return float2(mix(SHADE_WATER_CALM, 1.0, rain) * (0.6 + 0.8 * patch), mix(SHADE_WATER_RIPPLE, 1.3, rain) * (0.75 + 0.5 * patch)) * graze;
}
#endif

// The wave normal at camera-relative p (+y up), and the height there. detail: the weight of M2.1's fine ripples
// (SHADE_WATER_DETAIL, w.detail; 0 = M2's long waves at full strength).
static float3 shadeWaterNormal(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> waves, thread float &height,
                               thread float &pattern, float detail = 1.0) {
	pattern = 0.0;
	float t = shadeWaterTime(f);
	float2 x = shadeWaterXZ(w.p.xz, f) - w.flowDir * (t * SHADE_WATER_FLOW_SPEED); // flowing water carries its waves downstream
#ifdef SHADE_LEAN_NOFALLS
	const float mv = 0.0;
#else
	float mv = shadeWaterMoving(float(w.cave.w), w.p); // (FT2.11) a current roughens them (mcopt.shade.water.falls)
#endif
#ifdef SHADE_WATER_SMOOTH
	const float fade = 1.0 / 170.0; // FT1.3: the ripples' texture carries farther (Gael's references: textured to the horizon)
#else
	const float fade = 1.0 / 90.0;
#endif
	float strength = wp.tune.x * (1.0 + 1.6 * wp.state.z) * (1.0 + (0.6 + SHADE_WATER_FLOW_ROUGH * mv) * length(w.flowDir)) * exp(-length(w.p) * fade);
#ifdef SHADE_WAVE_BAKE
	if (wp.state.w > 0.5) { // this frame's bake exists
		half4 b = waves.sample(shadeWaveSampler, x * (1.0 / SHADE_WAVE_TILE), gradient2d(w.dxz.xy * (1.0 / SHADE_WAVE_TILE), w.dxz.zw * (1.0 / SHADE_WAVE_TILE)));
		height = float(b.z) * strength;
		float2 gb = float2(b.xy) * strength;
#ifdef SHADE_WATER_DETAIL
		if (detail > 0.0) { // M2.1's fine ripples (shadeWaterDetailIn, computed by the caller)
			pattern = w.detail.w;
#ifdef SHADE_WATER_SMOOTH
			float2 calm = shadeWaterCalm(w.p, f, wp); // FT1.3: the swell calm, the ripples a little stronger (texture)
			height = (float(b.z) * (SHADE_WATER_LONG * calm.x) + w.detail.z * (SHADE_WATER_DETAIL_AMP * detail * calm.y)) * strength;
			gb = (float2(b.xy) * (SHADE_WATER_LONG * calm.x) + w.detail.xy * (SHADE_WATER_DETAIL_AMP * detail * calm.y)) * strength;
#else
			height = (float(b.z) * SHADE_WATER_LONG + w.detail.z * (SHADE_WATER_DETAIL_AMP * detail)) * strength;
			gb = (float2(b.xy) * SHADE_WATER_LONG + w.detail.xy * (SHADE_WATER_DETAIL_AMP * detail)) * strength;
#endif
		}
#ifdef SHADE_WATER_SMOOTH
		else {
			float c = shadeWaterCalm(w.p, f, wp).x;
			gb *= c;
			height *= c;
		}
#endif
#endif
		return normalize(float3(-gb.x, 1.0, -gb.y));
	}
#endif
	float lap;
	float2 g = shadeWaves(x, t, strength, w.footprint, lap, height);
#if defined(SHADE_WAVE_BAKE) && defined(SHADE_WATER_SMOOTH)
	// (FT2.8, audit idx 37) the frame water comes back after frames without it the bake was skipped: the analytic waves, scaled as
	// the baked path scales its swell (calm; x SHADE_WATER_LONG where the ripples take over), not ~3x steeper for that frame
	{
		float k = shadeWaterCalm(w.p, f, wp).x;
#ifdef SHADE_WATER_DETAIL
		if (detail > 0.0) k *= SHADE_WATER_LONG;
#endif
		g *= k;
		height *= k;
	}
#endif
	return normalize(float3(-g.x, 1.0, -g.y));
}

#ifdef SHADE_WAVE_BAKE
// (FT2.11) Falling water's sides (vertical faces of the water; FT2.10 drew them as flat glass): the baked wave field laid on the face,
// SHADE_WATER_FALL_SCALE times finer, drawn out downward by 1 / SHADE_WATER_FALL_STRETCH and sliding down at SHADE_WATER_FALL_SCROLL
// (streaks running down the fall, as the vanilla flow texture runs down in Complementary and BSL, here as waves: Gael wants the realistic
// water everywhere). Strength k (ShadeWaterIn.cave.w, faded with distance and toward grazing views, where Photon fades its waves on
// such faces too: the ripples would only alias there). White water: thin aerated streaks running down the fall faster than
// the ripples (three octaves of value noise, cells 1/7 block wide and ~3 tall), 0..SHADE_WATER_FALL_FOAM over a faint whitening of
// the whole sheet; where the streaks would shrink below a pixel they average into that sheet's mean (no flicker, no switch to glass).
// Both are done by the terrain fragment AROUND shadeWaterSurface, which stays FT2.10's: the ripples tilt the face normal it is given
// (ShadeWaterIn.nFace, used as the surface's normal on side faces), the white water is laid over its result. The water shader is bound by
// registers: this code cost every water pixel 0.1-0.3 ms in the lake spin even where it never ran, inside the function or around it
// (FT2.11 prices, LEAN_DEV): hence the variant (SHADE_LEAN_NOFALLS) when no moving water is near.
#define SHADE_WATER_FALL_SCALE 3.0
#define SHADE_WATER_FALL_STRETCH 0.3
#define SHADE_WATER_FALL_SLOPE 0.9         // the slopes' scale at k = 1 (x the finer field's own: ~8x a calm lake's ripples; t1 at 0.45 hardly showed)
#define SHADE_WATER_FALL_SCROLL (192.0 / SHADE_WATER_CLOCK_WRAP) // tiles per second down (a whole number of tiles per clock wrap: no jump)
#define SHADE_WATER_FALL_FOAM 0.32
#define SHADE_WATER_FALL_SHEET 0.07 // the whole falling sheet a little white (aerated)
#define SHADE_WATER_FOAM_SCROLL (8960.0 / SHADE_WATER_CLOCK_WRAP) // noise cells per second down (2.19; whole cells per wrap: no jump)
// Whether a water face of geometric normal ny (y component) is a falling water's side with this look on (mv = ShadeLook.bloom.w) and
// this frame's bake there.
static inline bool shadeWaterIsFall(float ny, float mv, constant ShadeWaterParams &wp, float vertexAlpha) {
	// The mesher tags actual falling water as alpha 254; source-block sides remain ordinary water.
	return int(round(vertexAlpha * 255.0)) == 254 && mv > 0.0 && abs(ny) < 0.5 && wp.state.w > 0.5;
}
// The face normal of a falling water's side tilted by its ripples (w: the surface as filled in for shadeWaterSurface, nFace still the
// geometric one).
static float3 shadeWaterFallNormal(ShadeWaterIn w, constant ShadeFrame &f, texture2d<half> waves) {
	float3 nf = w.nFace;
	float3 v = normalize(w.p - shadeEye(f.invViewProj));
	float3 tu = normalize(float3(-nf.z, 0.0, nf.x)); // across the fall (horizontal, in the face)
	float2 xa = shadeWaterXZ(w.p.xz, f);
	float ya = w.p.y + f.cameraFract.y + fmod(f.cameraBlock.y, 2048.0);
	float2 c = float2(dot(xa, tu.xz), ya * SHADE_WATER_FALL_STRETCH) * (SHADE_WATER_FALL_SCALE / SHADE_WAVE_TILE);
	c.y += shadeWaterTime(f) * SHADE_WATER_FALL_SCROLL;
	// the field's texels per pixel across the fall (the finer axis): its mip
	float lod = max(log2(max(w.footprint * (SHADE_WATER_FALL_SCALE * float(SHADE_WAVE_BAKE_SIZE) / SHADE_WAVE_TILE), 1e-4)), 0.0);
	half4 b = waves.sample(shadeWaveSampler, c, level(lod));
	float k = shadeWaterMoving(float(w.cave.w), w.p) * SHADE_WATER_FALL_SLOPE * exp(-length(w.p) * (1.0 / 120.0)) * smoothstep(0.0, 0.3, abs(dot(nf, v)));
	float2 s = float2(b.xy) * (float2(SHADE_WATER_FALL_SCALE, SHADE_WATER_FALL_SCALE * SHADE_WATER_FALL_STRETCH) * k);
	return normalize(nf - s.x * tu - s.y * float3(0.0, 1.0, 0.0));
}
// The white water's share at camera-relative p on a falling water's side of geometric normal nf, footprint blocks per pixel, mv the
// look's strength.
static float shadeWaterFallFoam(float3 p, float3 nf, float footprint, float mv, constant ShadeFrame &f) {
	float3 tu = normalize(float3(-nf.z, 0.0, nf.x));
	float2 xa = shadeWaterXZ(p.xz, f);
	float ya = p.y + f.cameraFract.y + fmod(f.cameraBlock.y, 2048.0);
	float2 q = float2(dot(xa, tu.xz) * 7.0, ya * 0.35 + shadeWaterTime(f) * SHADE_WATER_FOAM_SCROLL);
	float nz = 0.5 * shadeWaterValueNoise(q) + 0.3 * shadeWaterValueNoise(q * 2.0 + float2(17.3, 5.1)) + 0.2 * shadeWaterValueNoise(q * 4.0 + float2(3.7, 41.9));
	float near = 1.0 - smoothstep(0.03, 0.08, footprint); // cells of 1/7 block: below ~2 pixels across they'd alias
	return (SHADE_WATER_FALL_SHEET + SHADE_WATER_FALL_FOAM * mix(0.3, smoothstep(0.45, 0.8, nz), near)) * (min(shadeWaterMoving(mv, p), 1.5) * exp(-length(p) * (1.0 / 120.0)));
}
#endif

// Caustic focusing (1 = none) on a bottom at camera-relative pf, depth dy under the surface. The sun's rays that reach pf
// crossed the surface up-sun of it; there the waves' curvature bends them together or apart, and the light per area is the
// inverse Jacobian of the refraction mapping x -> x + dy (1 - 1/n) grad h: 1 / |det(I + k Hessian(h))|. Where the
// determinant crosses zero (focal curves) the light bunches into the bright cell network of real caustics. Evaluated on
// a set of short waves of their own (well spread directions, so cells and not a lattice), each warping the next.
#define SHADE_CAUSTIC_COUNT 6
constant float4 SHADE_CAUSTIC_WAVES[SHADE_CAUSTIC_COUNT] = {
	//   dir x,  dir z, wavelength, amplitude
	float4( 0.940,  0.342, 2.60, 0.018),
	float4(-0.276,  0.961, 2.10, 0.015),
	float4( 0.454, -0.891, 1.70, 0.012),
	float4(-0.866, -0.500, 1.37, 0.0095),
	float4( 0.643,  0.766, 1.11, 0.0075),
	float4(-0.985,  0.174, 0.89, 0.006),
};

static float shadeWaterCaustics(float3 pf, float dy, constant ShadeFrame &f, constant ShadeWaterParams &wp, float3 l) {
	float2 x = shadeWaterXZ(pf.xz + l.xz / max(l.y, 0.25) * dy, f);
	float t = shadeWaterTime(f);
	float3 hs = 0.0; // Hessian: xx, zz, xz
	for (int i = 0; i < SHADE_CAUSTIC_COUNT; i++) {
		float4 w = SHADE_CAUSTIC_WAVES[i];
		float k = 6.2831853 / w.z;
		float th = k * dot(w.xy, x) + shadeWaterOmega(sqrt(9.81 * k) * 0.55) * t + float(i) * 1.9;
		float c;
		float s = sincos(th, c);
		float e = exp(s - 1.0);
		float q = w.w * k * k * (c * c - s) * e;
		hs += q * float3(w.x * w.x, w.y * w.y, w.x * w.y);
		x -= w.xy * (c * e * w.w * 14.0); // strong mutual warping: irregular cells
	}
	float kk = min(dy, 5.0) * 0.25 * 3.2 * wp.tune.x * (1.0 + 0.8 * wp.state.z);
	float det = (1.0 + kk * hs.x) * (1.0 + kk * hs.y) - kk * kk * hs.z * hs.z;
	return min(1.0 / max(abs(det), 0.18), 4.0);
}

// Water seen from above (or a side face): reflection (SSR over the sky, sun glint), refraction of the bottom, absorption and
// in-scattering along the path through the water, caustics on the bottom, shoreline foam. Composites what is behind the
// water itself (draw with alpha 1). Radiance before exposure, without air fog between the camera and the surface.
static float3 shadeWaterAbove(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> lut, sampler lutS,
                              texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<half> waves, texture2d<float> hz, texture2d<half> cloudDome, texture2d<half> cloudScreen,
                              constant WaterReflectionParams &history, texture2d<half> panorama, texture2d<half> historyPrev,
                              texture2d<half, access::write> historyOut, texture2d<half> previousWorld) {
	float3 pe = w.p - shadeEye(f.invViewProj); // from the eye: view bobbing moves it (shade_common.metal)
	float dist = length(pe);
	float3 v = pe / max(dist, 1e-4);
	bool top = w.nFace.y > 0.5;
	float height = 0.0, pattern = 0.0;
	float3 n = w.nFace;
	if (top) {
		n = shadeWaterNormal(w, f, wp, waves, height, pattern);
#if defined(SHADE_WEATHER) && defined(SHADE_RIPPLES)
		// M3 weather: raindrop rings on water under open sky (weather_surface.metal), faded out where they would alias
		if (wp.state.z > 0.02 && w.sky > 0.95h) {
			float rf = 1.0 - smoothstep(0.03, 0.06, w.footprint);
			if (rf > 0.0) {
				float2 rs = shadeWxRipples(shadeWxXZ(w.p.xz, f), f.sunPath.w, min(wp.state.z * 1.1, 1.0), w.footprint) * (rf * 1.4);
				n = normalize(n + float3(-rs.x, 0.0, -rs.y));
			}
		}
#endif
		// grazing angles: normals average out across a pixel and the far water calms into a mirror
		float graze = 1.0 - saturate(-v.y);
		n = normalize(mix(n, float3(0.0, 1.0, 0.0), 0.8 * graze * graze * graze * graze));
	}
	float cosV = max(dot(-v, n), 0.02);
	float fres = shadeWaterFresnel(cosV) * wp.tune.z;
#ifdef SHADE_LEAN_ABOVE
	// reflected images stay readable: SSR and the rendered sky follow a calmer normal than the shading (ripples wobble,
	// don't shred). (FT2.10, w.cave.y) Where no sky lights the water the reflected walls and torches are all its surface shows:
	// they follow the ripples like the sky's reflection on a lake shows its waves
	float3 rr = reflect(v, normalize(mix(n, w.nFace, 0.55 - 0.4 * float(w.cave.y))));
	rr = normalize(float3(rr.x, max(rr.y, 0.01), rr.z));
#endif
#if defined(SHADE_SSR) && defined(SHADE_LEAN_ABOVE)
	// looking steeply down (within ~45 degrees of straight down) the surface reflects 2% and what it would mirror is mostly
	// behind the camera: no march there, faded in up to ~50 degrees (quad-uniform: SSR's lanes work together). Marched
	// first, before the refraction and the body (2026-10-08, price5: -0.08 ms over the lake, the same image): fewer of their
	// values are live across the march (the water shader is bound by registers)
	float4 ssrHit = float4(0.0);
	float ssrW = 0.0;
	float fq = shadeQuadMax(shadeWaterFresnel(cosV));
	if (fq > 0.022 && wp.tune.y > 0.0 && !SHADE_WDEV_IS(f, SHADE_WDEV_NO_SSR)) { // (1.1) tune.y 0: the player turned screen reflections off
		ssrHit = shadeSsr(w.p + n * 0.02, rr, wp.tune.y, w.exposure, w.prevExposure, f, w.look, scene, depth, prev, hz);
		ssrW = ssrHit.a * smoothstep(0.022, 0.03, fq);
	}
#endif

	// --- what is behind the surface: refraction, absorption, in-scattering, caustics
	float2 tex = float2(scene.get_width(), scene.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float2 uv = w.pixel / size; // over the rendered rect
	float wSurf = shadeLinearW(w.depth, f);
	float w0 = shadeWaterSceneW(depth, uint2(min(w.pixel, size - 1.0)), f);
	float dw0 = w0 < SHADE_WATER_SKY_W ? w0 - wSurf : 64.0;
	// only the waves' tilt shifts the bottom (a flat surface doesn't), more for deeper water, in view space
	float3 tilt = (f.view * float4(n - w.nFace, 0.0)).xyz;
#ifdef SHADE_WATER_DETAIL
	float2 shift = tilt.xy * (0.16 * min(max(dw0, 0.0), 4.0)); // M2.1: a small shift (M2's bent underwater blocks like jelly)
#else
	float2 shift = tilt.xy * (0.4 * min(max(dw0, 0.0), 6.0));
#endif
	if (w.look != nullptr) shift *= w.look->user1.w; // (1.1) user1.w: the player's refraction
	float2 uvR = uv + float2(f.proj[0][0] * shift.x, f.proj[1][1] * shift.y) * (0.5 / max(wSurf, 0.5));
	uvR = clamp(uvR, 0.5 / size, 1.0 - 0.5 / size);
	float wR = shadeWaterSceneW(depth, uint2(uvR * size), f);
	if (wR < wSurf) { // the shifted sample is in front of the water: no refraction there
		uvR = uv;
		wR = w0;
	}
	bool hasFloor = wR < SHADE_WATER_SKY_W; // something behind the water (else the sky: deep water to the horizon)
	float lView = hasFloor ? max(wR - wSurf, 0.0) * dist / max(wSurf, 1e-3) : 1e4;
	float dy = top ? lView * saturate(-v.y) : lView * 0.5;
	float3 sigmaA = shadeWaterSigmaA(w.tint);
	if (w.look != nullptr) {
		// (1.1) the player's water colour and clarity (ShadeSettings): ShadeLook.vl = the colour as a biome water colour would be
		// (linear) and its weight (0 = the biome's own); grade0.w divides the absorption (1 = as released)
		float4 uw = w.look->vl;
		// Only Clear supplies an opaque white override. The biome model
		// absorbs red even with a white tint. Use neutral extinction here.
		if (all(uw == float4(1.0))) sigmaA = float3(0.012);
		else if (uw.w > 0.0) sigmaA = mix(sigmaA, shadeWaterSigmaALin(uw.rgb), uw.w);
		float clarity = w.look->grade0.w;
		if (clarity > 0.0) sigmaA /= clarity;
	}
	float3 sigmaT = sigmaA + SHADE_WATER_SIGMA_S;
	float3 tBottom = exp(-sigmaT * (lView + dy)); // light's way down to the bottom and back to the camera
	float3 bottom = 0.0;
	if (any(tBottom > 0.0)) bottom = shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, uvR * size / tex).rgb, w.exposure);
#ifdef SHADE_CAUSTICS
	if (top && wp.tune.w > 0.0 && dy > 0.05 && dy < 18.0) {
		float sunL = f.lightDirWorld.w > 0.5 ? smoothstep(0.1, 0.8, float(w.shadow)) * saturate(f.lightDirWorld.y * 4.0) * smoothstep(0.55, 0.9, float(w.sky)) : 0.0;
		// (FT2.10, w.cave.x) torchlight is bent by the ripples too: where it lights the bottom (block light; caves, a strip of water in
		// a base, a pool at night) its caustics play there like the sun's in a lake, the waves' texture under water the sky can't
		// show it by (Gael 2026-10-10: a strip of water in his base looked like flat glass next to the lakes)
		float torchL = float(w.cave.x) * (1.0 - sunL);
		float light = sunL + torchL;
		float fade = light * exp(-dy * 0.2) * saturate(dy * 3.0) * (1.0 - smoothstep(0.04, 0.12, w.footprint)); // fine lines alias far away
		if (fade > 0.02) { // deep, shaded or far bottoms: not worth the waves
			// (the torch's light comes from above and around: its focus straight down)
			float3 cl = sunL >= torchL ? f.lightDirWorld.xyz : float3(0.0, 1.0, 0.0);
			float c = shadeWaterCaustics(w.p + v * lView, dy, f, wp, cl);
			bottom *= mix(1.0, c * 0.8, min(0.75 * fade * wp.tune.w, 1.0)); // ~energy neutral: the focus averages a bit over 1 ((1.1) tune.w: user.caustics)
		}
	}
#endif
	float3 tView = exp(-sigmaT * min(lView, 512.0));
	// light scattered toward the eye inside the water: what reaches a mean depth of ~2 blocks, single-scattering albedo
	float3 inScatter = w.lit * exp(-sigmaT * 2.0) * (SHADE_WATER_SIGMA_S / sigmaT) * 0.8;
	float3 body = bottom * tBottom + inScatter * (1.0 - tView);
#ifdef SHADE_WATER_DETAIL
	// M2.1: the surface's own pixel texture near the camera (1/16-block cells following the ripples, see shadeWaterDetailIn):
	// crests a little lighter, troughs a little darker, the sharpest crests as light specks (in the water's own hue), like
	// the block texture's light pixels but moving smoothly
	body *= 1.0 + 0.13 * clamp(pattern, -1.5, 2.5) + 0.35 * smoothstep(0.9, 2.0, pattern);
#endif

	// --- reflection: the sky (only as open as the sky light says), SSR over it, the sun's glint
	float open = float(shadeSkyCurve(w.sky));
	float3 r = reflect(v, n);
	float3 rs = float3(r.x, abs(r.y), r.z);
#ifndef SHADE_LEAN_ABOVE
	// reflected images stay readable: SSR and the rendered sky follow a calmer normal than the shading (ripples wobble,
	// don't shred); FT2.10: more of the ripples where no sky lights the water (w.cave.y, as above)
	float3 rr = reflect(v, normalize(mix(n, w.nFace, 0.55 - 0.4 * float(w.cave.y))));
	rr = normalize(float3(rr.x, max(rr.y, 0.01), rr.z));
#endif
	// the LUT sky follows a calmer direction too: the rippled one smeared the low sun's aureole over the near water as a
	// milky veil (the glint below is what carries the sun's sparkle)
	float3 rl = normalize(mix(rs, rr, 0.6));
	float3 refl = shadeWaterSkyRefl(rl, rr, w.p, w.prevExposure, f, w.look, cloudDome, cloudScreen, lut, lutS, depth, prev) * open;
	// (FT2.10, w.cave.z) where no sky lights the water, what it mirrors beyond SSR (off screen, behind the camera) was black: the
	// waves had nothing to show by, and a strip of water in a cave read as flat dark glass next to a lake's rippled sky (Gael
	// 2026-10-10: "debería de verse así con la textura realista siempre, aunque solo sea una fila"). Its surroundings instead: the
	// clear sky's shape (bright toward the horizon, dimmer above, as walls lit around and a darker ceiling) in the light and colour
	// of the place (the surface's own light, torches), as lit walls of albedo ~0.5. The same ripples then show as on a lake
	if (w.cave.z > 0.0h) {
		float sk = shadeLuma(shadeSkyLookup(float3(rl.x, max(rl.y, 0.0), rl.z), lut, lutS, f));
		float3 env = w.lit * (0.5 * sk / max(shadeLuma(f.ambientSky.rgb), 1e-6));
		refl = mix(refl, env, float(w.cave.z));
	}
	float hitWeight = 0.0;
	float tHit = -1.0;
#ifdef SHADE_SSR
#ifdef SHADE_LEAN_ABOVE
	hitWeight = ssrW;
	refl = mix(refl, ssrHit.rgb, hitWeight);
#else
	// looking steeply down (within ~45 degrees of straight down) the surface reflects 2% and what it would mirror is mostly
	// behind the camera: no march there, faded in up to ~50 degrees (quad-uniform: SSR's lanes work together)
	float fq = shadeQuadMax(shadeWaterFresnel(cosV));
	if (fq > 0.022 && wp.tune.y > 0.0 && !SHADE_WDEV_IS(f, SHADE_WDEV_NO_SSR)) { // (1.1) tune.y 0: the player turned screen reflections off
		float3 origin = w.p + n * 0.02;
		float4 hit = shadeSsrWithDistance(origin, rr, wp.tune.y, w.exposure, w.prevExposure, f, w.look, scene, depth, prev, hz,
			history.mode.x > 0.0 || history.tuning.z > 0.0, tHit);
		if (top && history.panorama.w > 0.0 && hit.a < 0.999) {
			float2 want = shadeWaterPanoWanted(origin, rr, f);
			if (want.x > 0.0) {
				float yFloor = rr.y > 0.0 ? origin.y - 0.3 : -1e30;
				float panoramaDistance = -1.0;
				float4 side = shadeWaterPano(origin, rr, want.y, yFloor, history.panorama.xyz, f, w.look, panorama, panoramaDistance);
				float share = side.a * want.x * history.panorama.w * (1.0 - hit.a);
				if (share > 0.0) {
					if (share > hit.a) tHit = panoramaDistance;
					hit.rgb = (hit.rgb * hit.a + side.rgb * share) / (hit.a + share);
					hit.a += share;
				}
			}
		}
		hitWeight = hit.a * smoothstep(0.022, 0.03, fq);
		refl = mix(refl, hit.rgb, hitWeight);
	}
#endif
#endif
	// Reproject the virtual point behind the mirror, or its direction at infinity.
	bool hitVirtual = hitWeight > 0.5 && tHit > 0.0;
	float4 virtualClip = 0.0;
	float2 previousUv = 0.0;
	if (history.mode.y > 0.5 || (history.tuning.y > 0.5 && history.tuning.z > 0.0)) {
		virtualClip = f.prevViewProj * (hitVirtual ? float4(w.p + v * tHit, 1.0) : float4(v, 0.0));
		previousUv = (virtualClip.xy / max(virtualClip.w, 1e-6) + f.jitter.zw) * 0.5 + 0.5;
	}
	if (history.mode.x > 0.0) {
		float3 lo = float3(shadeQuadMin(refl.r), shadeQuadMin(refl.g), shadeQuadMin(refl.b));
		float3 hi = float3(shadeQuadMax(refl.r), shadeQuadMax(refl.g), shadeQuadMax(refl.b));
		uint2 pixel = uint2(w.pixel);
		bool front = top && wSurf <= w0 * 1.0005 + 0.01;
		if (front && all(pixel < uint2(historyOut.get_width(), historyOut.get_height()))) {
			float virtualDistance = hitVirtual ? min(dist + tHit, 50000.0) : 60000.0;
			if (history.mode.y > 0.5 && virtualClip.w > 1e-4) {
				float2 historySize = float2(historyPrev.get_width(), historyPrev.get_height());
				float2 texel = previousUv * historySize - 0.5;
				int2 corner = int2(floor(texel));
				float2 fpart = fract(texel);
				float3 sum = 0.0;
				float total = 0.0;
				for (int k = 0; k < 4; k++) {
					int2 bit = int2(k & 1, k >> 1);
					int2 at = corner + bit;
					if (any(at < 0) || any(float2(at) >= historySize)) continue;
					float4 sample = float4(historyPrev.read(uint2(at)));
					float tagged = -history.mode.z * sample.a;
					if (tagged <= 0.0 || abs(tagged - virtualDistance) >= 0.2 * virtualDistance + 1.0) continue;
					float2 weights = select(1.0 - fpart, fpart, bit != 0);
					float weight = weights.x * weights.y;
					sum += sample.rgb * weight;
					total += weight;
				}
				if (total > 0.3) {
					float3 pad = ((hi - lo) * 0.5 + hi * 0.05) * history.mode.w;
					refl = mix(refl, clamp(sum / total, lo - pad, hi + pad), history.mode.x * saturate(total * 2.0 - 0.6));
				}
			}
			historyOut.write(half4(half3(clamp(refl, 0.0, 60000.0)), half(virtualDistance * history.mode.z)), pixel);
		}
	}
	// the sun's (or moon's) glint: rougher with distance (normals average out: long glitter roads) and in rain; it carries
	// its own Fresnel, hidden where SSR found something in front of the sky
#ifdef SHADE_WATER_GLINT_GRAZE
	// M3 (mcopt.shade.waterGlintGraze): the widening only at grazing views, where a pixel's footprint stretches along the
	// view over many waves (low over the sea: the glitter road as before). Seen from high up the waves are resolved: the
	// widened lobe lit the near water from a low sun as a broad glow, which the terrain's long sunset shadows cut into
	// bright rectangles (Gael's sunset report, 2026-10-07)
	float far = saturate(dist / 110.0) * (1.0 - smoothstep(0.1, 0.4, -v.y));
#else
	float far = saturate(dist / 110.0);
#endif
	float alpha = 0.035 + 0.10 * far + 0.06 * wp.state.z;
	float soft = smoothstep(0.15, 0.85, float(w.shadow));
	float phase = f.moonDirWorld.w;
	float disc = f.lightDirWorld.w > 0.5 ? 1.0 : phase / (0.35 + 0.65 * phase);
	float glintMask = soft * open * (1.0 - hitWeight) * disc;
	if (glintMask > 0.0 && w.look != nullptr) {
		glintMask *= shadeCloudsDome(f.lightDirWorld.xyz, *w.look, cloudDome).a;
	}
	float3 glint = glintMask > 0.0 ? f.sunColor.rgb * min(shadeGgxSpec(n, v, f.lightDirWorld.xyz, alpha), 60.0) * glintMask : float3(0.0);

	float3 color = mix(body, refl, fres) + glint * (wp.tune.z * (w.look != nullptr ? w.look->user2.x : 1.0)); // (1.1) user2.x: the glint
	if (history.tuning.y > 0.5 && history.tuning.z > 0.0) {
		float3 lo = float3(shadeQuadMin(color.r), shadeQuadMin(color.g), shadeQuadMin(color.b));
		float3 hi = float3(shadeQuadMax(color.r), shadeQuadMax(color.g), shadeQuadMax(color.b));
		float weight = history.tuning.z * fres;
		if (top && weight >= 0.04 && virtualClip.w > 0.0 && all(previousUv > 0.0) && all(previousUv < 1.0)) {
			constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
			float oldDepth = float(previousWorld.sample(nearest, previousUv).a);
			if (oldDepth < 60000.0 && abs(oldDepth - wSurf) < 0.3 * wSurf + 1.0) {
				float3 oldColor = float3(previousWorld.sample(shadeWaterLinear, previousUv).rgb);
				float3 pad = (hi - lo) * 0.25 + hi * 0.02;
				color = mix(color, clamp(oldColor, lo - pad, hi + pad), weight);
			}
		}
	}

	if (f.flags.w == 5) return float3(hitWeight, fres, 0.0) / max(w.exposure, 1e-3);                               // debug: SSR hits, Fresnel
	if (f.flags.w == 6) return float3(saturate(lView / 16.0), saturate(dy / 8.0), hasFloor ? 0.0 : 1.0) / max(w.exposure, 1e-3); // debug: path, depth

#ifdef SHADE_FOAM
	if (top && hasFloor && dist < 28.0) {
		// where the bottom comes up to the surface: sparse, broken patches that drift with the water (a scrolling two-octave
		// value noise and the wave crests), only over a floor that faces up (a submerged wall is no beach), fading out with
		// distance (no thin bright contour lines along every shore)
		float shore = min(dy, lView * 0.7);
		float edge = 0.10 + 0.16 * saturate(height * 9.0);
		float foam = (1.0 - smoothstep(0.0, edge, shore)) * smoothstep(0.0, 0.03, shore + 0.02);
		if (foam > 0.01) {
			float2 x = shadeWaterXZ(w.p.xz, f);
			float t = shadeWaterTime(f);
			float nz = 0.65 * shadeWaterValueNoise(x * 1.7 + float2(t * 0.11, t * 0.07)) + 0.35 * shadeWaterValueNoise(x * 4.3 - float2(t * 0.17, -t * 0.13));
			foam *= smoothstep(0.42, 0.72, nz) * saturate(height * 12.0 + 0.3);
			// the floor's facing from the depth copy (two neighbours): walls and steep drops get none
			uint2 q = uint2(min(uvR * size, size - 2.0));
			float3 f0 = shadeWaterViewPoint(depth, q, size, f), fx = shadeWaterViewPoint(depth, q + uint2(1, 0), size, f),
			       fz = shadeWaterViewPoint(depth, q + uint2(0, 1), size, f);
			float3 fn = cross(fx - f0, fz - f0);
			float upness = abs(fn.y) / max(length(fn), 1e-6);
			foam *= smoothstep(0.55, 0.85, upness) * (1.0 - smoothstep(16.0, 28.0, dist));
			color = mix(color, w.lit * 0.5, foam * (w.look != nullptr ? 0.3 * w.look->user1.z : 0.3)); // (1.1) user1.z: foam
		}
	}
#endif
	return color;
}

// The surface seen from below (the camera under water): inside Snell's window (48.6 degrees around the normal) the world
// above, refracted (the scene copy, or the sky where the copy has none); outside it total internal reflection mirrors the
// water below (SSR into the underwater scene, else the water's own colour). The vanilla underwater fog then applies
// between the camera and the surface (shadeFinish).
static float3 shadeWaterBelow(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> lut, sampler lutS,
                              texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<half> waves, texture2d<float> hz, texture2d<half> cloudDome, texture2d<half> cloudScreen) {
	float3 pe = w.p - shadeEye(f.invViewProj); // from the eye: view bobbing moves it (shade_common.metal)
	float dist = length(pe);
	float3 v = pe / max(dist, 1e-4);
	float height;
	float pattern;
	// (M2.1: the fine ripples from below too, a bit calmer: the long swell alone made blobby clay edges at Snell's window)
	float3 up = shadeWaterNormal(w, f, wp, waves, height, pattern, 0.6);
	up = normalize(float3(up.x * 1.8, up.y, up.z * 1.8)); // from below the ripples bend the light more visibly
	float3 n = -up; // toward the camera
	float3 t = refract(v, n, 1.333);
	bool tir = dot(t, t) < 1e-6;
	float fres = tir ? 1.0 : shadeWaterFresnel(dot(t, up));
	float2 tex = float2(scene.get_width(), scene.get_height());
	float2 size = shadeWaterRenderSize(f, tex);
	float2 uv = w.pixel / size;
	// the world above through the window: the copy behind the surface, shifted by the waves' tilt
	float3 above = 0.0;
	if (!tir) {
		float3 tilt = (f.view * float4(up - float3(0.0, 1.0, 0.0), 0.0)).xyz;
		float wSurf = shadeLinearW(w.depth, f);
		float2 uvR = clamp(uv + float2(f.proj[0][0] * tilt.x, f.proj[1][1] * tilt.y) * (1.2 / max(wSurf, 0.5)), 0.5 / size, 1.0 - 0.5 / size);
		float wR = shadeWaterSceneW(depth, uint2(uvR * size), f);
		if (wR < SHADE_WATER_SKY_W) {
			above = shadeWaterSceneRadiance(scene.sample(shadeWaterLinear, uvR * size / tex).rgb, w.exposure);
		} else {
			above = shadeSkyLookup(t, lut, lutS, f);
			float cloudT = 1.0;
			if (w.look != nullptr && w.look->clouds0.w > 0.5) {
				float4 cd = shadeWaterClouds(t, *w.look, cloudDome, cloudScreen);
				cloudT = cd.a;
				above = above * cloudT + cd.rgb;
			}
			// The sun's tight core and glare are visible only through an unobstructed Snell window.
			float ct = dot(t, f.lightDirWorld.xyz);
			if (f.lightDirWorld.w > 0.5) above += f.sunColor.rgb * (exp((ct - 1.0) * 6000.0) * 30.0 + exp((ct - 1.0) * 400.0) * 0.35) * float(w.shadow) * cloudT;
		}
		above *= float(shadeSkyCurve(w.sky)) * 0.6 + 0.4;
	}
	// the water below, mirrored
	float3 below = w.fog * (0.65 + 0.5 * saturate(height * 7.0 + 0.3)); // the mirror ripples
#ifdef SHADE_SSR
	if (shadeQuadMax(fres) > 0.05 && wp.tune.y > 0.0) { // quad-uniform (SSR's lanes work together)
		float4 hit = shadeSsr(w.p + n * 0.02, reflect(v, n), min(wp.tune.y, 48.0), w.exposure, 0.0, f, w.look, scene, depth, prev, hz);
		below = mix(below, hit.rgb, hit.a);
	}
#endif
	return mix(above, below, fres);
}

// Entry point for the translucent terrain fragment: picks the side the camera is on.
static float3 shadeWaterSurface(ShadeWaterIn w, constant ShadeFrame &f, constant ShadeWaterParams &wp, texture2d<half> lut, sampler lutS,
                                texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<half> waves, texture2d<float> hz, texture2d<half> cloudDome, texture2d<half> cloudScreen,
                                constant WaterReflectionParams &history, texture2d<half> panorama, texture2d<half> historyPrev,
                                texture2d<half, access::write> historyOut, texture2d<half> previousWorld) {
	if (SHADE_CAMERA_UNDERWATER(f) && w.nFace.y < -0.5) return shadeWaterBelow(w, f, wp, lut, lutS, scene, depth, prev, waves, hz, cloudDome, cloudScreen);
	return shadeWaterAbove(w, f, wp, lut, lutS, scene, depth, prev, waves, hz, cloudDome, cloudScreen,
		history, panorama, historyPrev, historyOut, previousWorld);
}

// ---- glossy translucents (bible E15 basics) ------------------------------------------------------------------------------
// Stained glass, ice, slime, honey: smooth dielectric faces (n = 1.5, f0 = 0.04) get a mirror reflection on top of their
// own lit, alpha-blended colour: the sky (as open as the sky light says), SSR where the ray finds something on screen, and
// the sun's highlight. The surface's transmittance (1 - alpha) is kept and the reflected light is added in front of it
// (out alpha = alpha + (1 - alpha) F, colour = what makes src alpha blending give lit alpha (1 - F) + reflection F + glint),
// so clear panes turn mirror-like at grazing angles like real windows. radiance/alpha: the face's lit colour and alpha.
static float4 shadeGlossy(float3 radiance, float alpha, float3 p, float3 n, float2 pixel, half sky, half shadow, float exposure,
                          float prevExposure, constant ShadeFrame &f, constant ShadeLook *L, constant ShadeWaterParams &wp,
                          texture2d<half> lut, sampler lutS, texture2d<half> scene, depth2d<float> depth, texture2d<half> prev, texture2d<float> hz, texture2d<half> cloudDome, texture2d<half> cloudScreen) {
	float3 pe = p - shadeEye(f.invViewProj); // from the eye: view bobbing moves it (shade_common.metal)
	float dist = length(pe);
	float3 v = pe / max(dist, 1e-4);
	float cosV = saturate(dot(-v, n));
	float m = 1.0 - cosV;
	float m2 = m * m;
	float fres = (0.04 + 0.96 * m2 * m2 * m) * wp.tune.z;
	float open = float(shadeSkyCurve(sky));
	float3 r = reflect(v, n);
	float3 refl = shadeWaterSkyRefl(float3(r.x, abs(r.y), r.z), float3(r.x, abs(r.y), r.z), p, prevExposure, f, L, cloudDome, cloudScreen, lut, lutS, depth, prev) * open;
	float hitWeight = 0.0;
#ifdef SHADE_SSR
	if (wp.state.x > 0.5 && wp.tune.y > 0.0 && shadeQuadMax(fres) > 0.03) { // quad-uniform (SSR's lanes work together)
		float4 hit = shadeSsr(p + n * 0.02, r, min(wp.tune.y, 128.0), exposure, prevExposure, f, L, scene, depth, prev, hz);
		hitWeight = hit.a;
		refl = mix(refl, hit.rgb, hit.a);
	}
#endif
	float3 glint = f.sunColor.rgb * min(shadeGgxSpec(n, v, f.lightDirWorld.xyz, 0.03), 40.0) * smoothstep(0.15, 0.85, float(shadow)) * open
		* (1.0 - hitWeight) * (f.lightDirWorld.w > 0.5 ? 1.0 :
			0.3 * f.moonDirWorld.w / (0.35 + 0.65 * f.moonDirWorld.w));
	// shadeGgxSpec carries water's Fresnel (f0 0.02): glass reflects about twice as much at normal incidence
	float3 front = radiance * alpha * (1.0 - fres) + refl * fres + glint * 2.0 * wp.tune.z;
	float outA = alpha + (1.0 - alpha) * fres;
	return float4(front / max(outA, 1e-3), outA);
}

// World xz direction in which the atlas v coordinate grows across this face (the flowing water sprite is laid along the
// current), from the screen derivatives of position and uv; 0 where it isn't defined.
static inline float2 shadeWaterFlowDir(float3 dpx, float3 dpy, float2 duvx, float2 duvy) {
	float2 a = dpx.xz, b = dpy.xz;
	float det = a.x * b.y - a.y * b.x;
	if (abs(det) < 1e-12) return 0.0;
	float2 g = float2(duvx.y * b.y - duvy.y * a.y, -duvx.y * b.x + duvy.y * a.x) / det;
	float l = length(g);
	return l > 1e-6 ? g / l : float2(0.0);
}

#endif
