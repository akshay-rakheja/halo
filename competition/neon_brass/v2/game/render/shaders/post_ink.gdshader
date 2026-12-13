shader_type spatial;
// Full-screen look pass (#49): depth-edge ink outlines and low height mist. One alpha-blended
// triangle pair drawn before every other transparent surface, reading only the depth buffer
// (no screen copy), so effects and the HUD stay on top of it.
// The approach (ink where depth jumps between neighbouring pixels, mist as an exponential
// layer under a height, lit by the world light map) follows Hollowcore's post shader (MIT,
// (c) 2026 Kevin Ngo; see ASSETS.md "Third-party code").
render_mode unshaded, depth_test_disabled, depth_draw_never, cull_disabled, fog_disabled, shadows_disabled, skip_vertex_transform;

uniform sampler2D depth_tex : hint_depth_texture, filter_nearest, repeat_disable;
uniform sampler2D light_tex : filter_linear, repeat_disable;   // LightMap: rgb light, a openness
uniform sampler2D fog_tex : filter_linear;                      // fog of war
uniform vec2 map_size = vec2(64.0, 64.0);
uniform float fog_enabled = 0.0;
uniform float ink = 0.8;            // 0 = no outlines
uniform float ink_px = 1.25;         // line offset in 900p pixels
uniform vec3 ink_color = vec3(0.004, 0.006, 0.012);
uniform float mist = 0.0;           // 0 = no mist
uniform float mist_top = 0.9;
uniform vec3 mist_color = vec3(0.30, 0.36, 0.42);
uniform vec3 mist_ambient = vec3(0.10, 0.13, 0.17);
uniform float time_scale = 1.0;

uniform sampler2D noise_tex : filter_linear, repeat_enable;    // seamless value noise (LookPost)

void vertex() {
	POSITION = vec4(VERTEX.xy, 1.0, 1.0);
}

// view-space distance from a depth-buffer value (reverse-Z perspective)
float lin(float d, mat4 inv) {
	return 1.0 / max(d * inv[2][3] + inv[3][3], 1e-6);
}

void fragment() {
	vec2 uv = SCREEN_UV;
	float d = texture(depth_tex, uv).r;
	float ia = 0.0;
	float ma = 0.0;
	vec3 mcol = vec3(0.0);
	if (d > 1e-6) {
		vec4 v = INV_PROJECTION_MATRIX * vec4(uv * 2.0 - 1.0, d, 1.0);
		v.xyz /= v.w;
		vec3 world = (INV_VIEW_MATRIX * vec4(v.xyz, 1.0)).xyz;
		vec2 muv = world.xz / map_size;
		float fow = mix(1.0, texture(fog_tex, muv).r, fog_enabled);
		float expl = smoothstep(0.15, 0.45, fow);
		if (ink > 0.0) {
			vec2 px = ink_px * (VIEWPORT_SIZE.y / 900.0) / VIEWPORT_SIZE;
			float z0 = lin(d, INV_PROJECTION_MATRIX);
			float zl = lin(texture(depth_tex, uv - vec2(px.x, 0.0)).r, INV_PROJECTION_MATRIX);
			float zr = lin(texture(depth_tex, uv + vec2(px.x, 0.0)).r, INV_PROJECTION_MATRIX);
			float zu = lin(texture(depth_tex, uv + vec2(0.0, px.y)).r, INV_PROJECTION_MATRIX);
			float zd = lin(texture(depth_tex, uv - vec2(0.0, px.y)).r, INV_PROJECTION_MATRIX);
			// second difference: zero on any flat surface whatever its slope, large at a
			// silhouette, small but non-zero at a crease
			float e = max(abs(zl + zr - 2.0 * z0), abs(zu + zd - 2.0 * z0)) / z0;
			float sil = smoothstep(0.0025, 0.007, e);
			float crease = smoothstep(0.0004, 0.0012, e) * 0.35;
			ia = ink * max(sil, crease) * mix(0.35, 1.0, expl);
		}
		if (mist > 0.0 && world.y < mist_top) {
			vec3 cam = INV_VIEW_MATRIX[3].xyz;
			vec3 ray = world - cam;
			float in_layer = (mist_top - world.y) / max(-ray.y / length(ray), 0.15);
			vec2 q = world.xz * 0.02 + TIME * time_scale * vec2(0.0044, 0.0025);
			float n = texture(noise_tex, q).r * 0.6 + texture(noise_tex, q * 2.7 + TIME * time_scale * vec2(-0.004, 0.005)).r * 0.4;
			float dens = mist * (0.06 + 0.55 * smoothstep(0.42, 0.8, n));
			ma = clamp(1.0 - exp(-dens * in_layer), 0.0, 0.32) * expl;
			vec4 lm = texture(light_tex, muv);
			mcol = (lm.rgb * 0.55 + mist_ambient) * mist_color;
		}
	}
	float a = 1.0 - (1.0 - ma) * (1.0 - ia);
	ALBEDO = mix(mcol, ink_color, ia / max(a, 1e-4));
	ALPHA = a;
}
