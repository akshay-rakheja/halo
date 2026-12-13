shader_type spatial;
// Suits HQ sweep (ruleset v2): a radar circle on the street with a rotating beam and an
// expanding wave front. Driven by Vfx.sweep(): `t` is seconds since the cast, `fade` the
// overall alpha. Plain vec4 colour (no source_color), as ground_ring.gdshader.
render_mode unshaded, blend_add, depth_draw_never, cull_disabled, shadows_disabled, fog_disabled;

uniform vec4 color = vec4(1.0, 0.3, 0.65, 1.0);
uniform float t = 0.0;
uniform float fade = 1.0;

void fragment() {
	vec2 p = (UV - 0.5) * 2.0;
	float r = length(p);
	if (r > 1.0) {
		discard;
	}
	float w = fwidth(r);
	// rim, a faint grid of range rings, the expanding wave (first second) and the beam
	float rim = 1.0 - smoothstep(0.015, 0.015 + w, abs(r - 0.985));
	float grid = 1.0 - smoothstep(0.004, 0.004 + w * 0.25, abs(fract(r * 3.0 + 0.5) - 0.5) / 3.0);
	float wave_r = clamp(t * 1.6, 0.0, 1.2);
	float wave = (1.0 - smoothstep(0.0, 0.12, abs(r - wave_r))) * (1.0 - clamp(t - 0.5, 0.0, 1.0));
	float ang = atan(p.y, p.x);
	float beam_a = mod(t * 2.6, 6.2831853) - 3.14159265;
	float d = mod(beam_a - ang + 6.2831853, 6.2831853);   // how far behind the beam
	float beam = exp(-d * 2.2) * smoothstep(1.0, 0.85, r);
	float a = rim * 0.9 + grid * 0.18 + wave * 0.8 + beam * 0.45;
	ALBEDO = color.rgb;
	ALPHA = clamp(a * fade * color.a, 0.0, 1.0);
}
