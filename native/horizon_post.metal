// Copyright 2026 mcopt-shade contributors
//
// Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the
// License. You may obtain a copy of the License at http://www.apache.org/licenses/LICENSE-2.0. Unless required by applicable
// law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES
// OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and
// limitations under the License.

// Horizon composition and dusk corrections. Keep the upstream display curve intact.
static inline float3 shadeBloomComposite(float3 scene, float3 blurred, float3 nearBloom, float mixAmount, float halation) {
	float3 c = mix(scene, blurred, saturate(mixAmount));
	float fringe = max(nearBloom.r - scene.r, 0.0);
	float hot = smoothstep(0.75, 3.0, shadeLuma(nearBloom));
	float glow = halation * hot * fringe / (1.0 + fringe * 0.25);
	return c + float3(1.0, 0.18, 0.025) * glow;
}

static inline float3 shadeLowLightColour(float3 c, float lum, constant ShadeLook &L) {
	if (lum < 0.04 && L.grade1.w > 0.0) {
		float rods = (1.0 - smoothstep(0.004, 0.04, lum)) * L.grade1.w;
		// The outdoor night tint belongs to sky-lit surroundings. In an enclosed cave retain only
		// a faint neutral loss of chroma, instead of blue shadows against orange torch light.
		float openSky = smoothstep(2.0 / 15.0, 10.0 / 15.0, L.eye.w);
		rods *= mix(0.3, 1.0, openSky);
		float3 tint = mix(float3(1.0), float3(0.72, 0.88, 1.3), openSky);
		c = mix(c, float3(shadeLuma(c)) * tint, rods);
	}
	return c;
}

static inline float3 shadeSunsetHue(float3 sky, float sunY) {
	float transition = (1.0 - smoothstep(0.32, 0.50, sunY)) * smoothstep(-0.16, -0.02, sunY);
	if (transition <= 0.0) return sky;
	float before = shadeLuma(sky);
	sky.g -= max(sky.g - 0.96 * max(sky.r, sky.b), 0.0) * transition;
	return sky * (before / max(shadeLuma(sky), 1e-8));
}

static float3 hzDusk(float3 sky, float sunY, bool art) {
    if (art) sky = shadeSunsetHue(sky, sunY);
    float dusk = smoothstep(-0.22, -0.06, sunY) * (1.0 - smoothstep(0.04, 0.28, sunY));
    float red = (sky.r - sky.g) / max(sky.r, 1e-6);
    float3 peach = float3(1.32, 0.94, 0.73);
    return mix(sky, peach * (shadeLuma(sky) / shadeLuma(peach)), 0.82 * dusk * smoothstep(0.22, 0.72, red));
}
static inline float hzBowBand(float x) {
	return 1.0 - smoothstep(0.0, 1.0, abs(x));
}

static inline float3 hzBowProfile(float t) {
	float red = hzBowBand((t - 0.88) / 0.47);
	float violet = hzBowBand((t - 0.08) / 0.29);
	float green = hzBowBand((t - 0.55) / 0.45);
	float blue = hzBowBand((t - 0.24) / 0.40);
	float crest = hzBowBand((t - 0.92) / 0.20);
	float fade = smoothstep(0.0, 0.18, t) * (1.0 - smoothstep(0.89, 1.0, t));
	return float3(1.12 * red + 0.43 * violet + 0.16 * crest,
	              (0.91 * green + 0.045 * red) * (1.0 - 0.9 * crest), 0.96 * blue) * fade;
}

static float3 hzRainbow(float3 color, float3 direction, float distance, bool sky,
                        float4 bow, constant ShadeFrame &f) {
	float c = dot(direction, bow.xyz);
	if (direction.y <= -0.2 || c < 0.17) return color;
	float nearFade = sky ? 1.0 : smoothstep(96.0, 384.0, distance);
	float reach = bow.w * nearFade * smoothstep(-0.2, -0.03, direction.y);
	if (reach <= 0.0) return color;
	float angle = acos(clamp(c, -1.0, 1.0)) * 57.29578;
	float primary = (angle - 39.6) / 3.2;
	float secondary = (54.6 - angle) / 4.4;
	float3 bands = hzBowProfile(primary) + 0.2 * hzBowProfile(secondary);
	if (sky) {
		float curtain = 0.6 * reach * smoothstep(0.17, 0.574, c)
			* smoothstep(0.02, 0.16, direction.y) * (0.5 / (0.5 + max(direction.y, 0.0)));
		color *= 1.0 - curtain;
		float veil = saturate(1.0 - (39.6 - angle) / 24.0) * (1.0 - smoothstep(39.0, 41.1, angle));
		if (angle >= 15.6) bands += 0.12 * veil * veil;
		// Red scattering over a blue background otherwise appears pink.
		color.b -= max(color.b - color.g, 0.0) * reach * hzBowBand((primary - 0.9) / 0.25);
	}
	return color + f.sunColor.rgb * bands * (0.15 * reach * (sky ? 1.0 : 0.55));
}
