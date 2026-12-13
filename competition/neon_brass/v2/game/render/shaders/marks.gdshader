shader_type spatial;
// Persistent battle marks on the street (#49): a procedural scorch with radial soot streaks,
// optional voronoi cracks (big blasts) and embers that cool over the first seconds. Drawn as
// one MultiMesh of ground quads (render/battle_marks.gd). INSTANCE_CUSTOM = (seed, cracks
// 0..1, birth time in seconds, strength).
// voronoi(): "Voronoi - distances" by Inigo Quilez, https://www.shadertoy.com/view/ldl3W8,
// MIT, Copyright (c) 2013 Inigo Quilez. The idea of voronoi cracks under scorch marks is
// from Hollowcore's scars (MIT, (c) 2026 Kevin Ngo). See ASSETS.md "Third-party code".
render_mode unshaded, blend_mix, depth_draw_never, cull_back, shadows_disabled;

uniform float now = 0.0;
varying vec4 cd;

vec2 hash2(vec2 p) {
	return fract(sin(vec2(dot(p, vec2(127.1, 311.7)), dot(p, vec2(269.5, 183.3)))) * 43758.5453);
}
float hash1(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
float vnoise(vec2 p) {
	vec2 i = floor(p); vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash1(i), hash1(i + vec2(1, 0)), u.x), mix(hash1(i + vec2(0, 1)), hash1(i + vec2(1, 1)), u.x), u.y);
}

// distance to the nearest cell border
float voronoi(vec2 x) {
	vec2 n = floor(x);
	vec2 f = fract(x);
	vec2 mg, mr;
	float md = 8.0;
	for (int j = -1; j <= 1; j++)
	for (int i = -1; i <= 1; i++) {
		vec2 g = vec2(float(i), float(j));
		vec2 o = hash2(n + g);
		vec2 r = g + o - f;
		float d = dot(r, r);
		if (d < md) { md = d; mr = r; mg = g; }
	}
	md = 8.0;
	for (int j = -2; j <= 2; j++)
	for (int i = -2; i <= 2; i++) {
		vec2 g = mg + vec2(float(i), float(j));
		vec2 o = hash2(n + g);
		vec2 r = g + o - f;
		if (dot(mr - r, mr - r) > 0.00001)
			md = min(md, dot(0.5 * (mr + r), normalize(r - mr)));
	}
	return md;
}

void vertex() {
	cd = INSTANCE_CUSTOM;
}

void fragment() {
	vec2 p = (UV - 0.5) * 2.0;
	float r = length(p);
	float seed = cd.x;
	float age = max(now - cd.z, 0.0);
	float n = vnoise(p * 3.0 + seed * 17.0) * 0.6 + vnoise(p * 7.0 + seed * 5.0) * 0.4;
	float burn = 1.0 - smoothstep(0.22, 0.8, r + (n - 0.5) * 0.5);
	float ang = atan(p.y, p.x);
	float streak = pow(vnoise(vec2(ang * 4.0 + seed * 9.0, seed)), 3.0) * (1.0 - smoothstep(0.45, 0.98, r)) * smoothstep(0.15, 0.45, r);
	float a = clamp(burn * 0.8 + streak * 0.9, 0.0, 0.88);
	float crack = 0.0;
	if (cd.y > 0.01) {
		float v = voronoi(p * 3.4 + seed * 31.0);
		float reach = 1.0 - smoothstep(0.3, 0.95, r + (n - 0.5) * 0.35);
		crack = (1.0 - smoothstep(0.0, 0.03 + 0.05 * reach, v)) * reach * cd.y;
		a = max(a, crack * 0.95);
	}
	float ember = exp(-age * 0.45) * (burn * burn * smoothstep(0.55, 0.8, vnoise(p * 9.0 + seed)) + crack * 0.6);
	ALBEDO = vec3(0.010, 0.009, 0.010) + vec3(1.0, 0.32, 0.06) * ember * 1.6;
	ALPHA = a * cd.w * (1.0 - smoothstep(0.92, 1.0, r));
}
