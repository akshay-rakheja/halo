shader_type canvas_item;
// Vignette + film grain over the 3D view, under the HUD (#49). Alpha-blended, no screen read.
// Vignette shape and grain hash follow Hollowcore's post shader (MIT, (c) 2026 Kevin Ngo);
// the hash is "Hash without Sine" by David Hoskins (MIT). See ASSETS.md "Third-party code".
uniform float vignette = 0.42;
uniform float grain = 0.035;

float hash12(vec2 p) {
	vec3 p3 = fract(vec3(p.xyx) * 0.1031);
	p3 += dot(p3, p3.yzx + 33.33);
	return fract((p3.x + p3.y) * p3.z);
}

void fragment() {
	vec2 c = UV - 0.5;
	float r2 = dot(c, c);
	float v = vignette * smoothstep(0.14, 0.8, r2 * 1.6);
	float g = (hash12(FRAGCOORD.xy + fract(TIME * 0.618) * 100.0) - 0.5) * grain;
	// out = scene * (1 - v) + g  as one alpha blend: light grain adds white, dark grain black
	float a = clamp(v + abs(g), 0.0, 1.0);
	COLOR = vec4(vec3(max(g, 0.0) / max(a, 1e-4)), a);
}
