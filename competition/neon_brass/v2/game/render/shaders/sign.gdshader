shader_type spatial;
render_mode unshaded, cull_disabled;
// Painted street sign on a quad (look-dev #49): alpha cutout, neon tubes glow, the plate
// itself stays dim. Dims under fog of war like neon.gdshader.

uniform sampler2D tex : source_color, filter_linear_mipmap_anisotropic, repeat_disable;
uniform float plate = 0.5;      // brightness of the unlit parts (frame, enamel, paint)
uniform float glow = 2.2;       // extra on bright saturated pixels (the tubes)
uniform float flicker = 0.0;
uniform float seed = 0.0;
uniform sampler2D fog_tex : filter_linear;
uniform vec2 map_size = vec2(64.0, 64.0);
uniform float fog_enabled = 0.0;

varying vec3 wpos;

void vertex() {
	wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
}

void fragment() {
	vec4 c = texture(tex, UV);
	float mx = max(c.r, max(c.g, c.b));
	float tube = smoothstep(0.35, 0.8, mx) * smoothstep(0.15, 0.5, mx - min(c.r, min(c.g, c.b)));
	float t = TIME * 7.0 + seed * 31.0;
	float fl = 1.0 - flicker * step(0.93, fract(sin(floor(t)) * 4375.85)) * 0.8;
	float fog = mix(1.0, texture(fog_tex, wpos.xz / map_size).r, fog_enabled);
	float k = mix(0.0, mix(0.35, 1.0, smoothstep(0.6, 0.95, fog)), smoothstep(0.15, 0.45, fog));
	ALBEDO = c.rgb * (plate + glow * tube * fl) * k;
	ALPHA = c.a;
	ALPHA_SCISSOR_THRESHOLD = 0.5;
}
