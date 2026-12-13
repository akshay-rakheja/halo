shader_type spatial;
render_mode unshaded, cull_disabled;
// Glowing neon tube / sign. Flickers slightly; dims under fog.

uniform vec4 color : source_color = vec4(0.15, 0.95, 1.0, 1.0);
uniform float intensity = 2.5;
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
	float t = TIME * 7.0 + seed * 31.0;
	float fl = 1.0 - flicker * step(0.93, fract(sin(floor(t)) * 4375.85)) * 0.8;
	float fog = mix(1.0, texture(fog_tex, wpos.xz / map_size).r, fog_enabled);
	float k = mix(0.0, mix(0.35, 1.0, smoothstep(0.6, 0.95, fog)), smoothstep(0.15, 0.45, fog));
	ALBEDO = color.rgb * intensity * fl * k;
}
