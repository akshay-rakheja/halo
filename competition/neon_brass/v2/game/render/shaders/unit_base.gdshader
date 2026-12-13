shader_type spatial;
// Under a unit (#49): a soft contact shadow and a thin team ring on one ground quad. Replaces
// the glowing team disc + torus, so the unit's own silhouette and accents carry the team.
render_mode unshaded, blend_mix, depth_draw_never, cull_back, shadows_disabled, fog_disabled;

uniform vec4 color : source_color = vec4(0.15, 0.95, 1.0, 1.0);
uniform float ring = 0.85;       // ring opacity (0 = shadow only)
uniform float shadow = 0.6;      // contact shadow strength

void fragment() {
	vec2 p = (UV - 0.5) * 2.0;           // -1..1 across the quad
	float r = length(p);
	float w = fwidth(r);
	// ring at 0.62 of the half-size (= 0.42 x footprint on a 1.36 x footprint quad)
	float rg = (1.0 - smoothstep(0.022, 0.022 + w, abs(r - 0.62))) * ring;
	float sh = (1.0 - smoothstep(0.1, 0.72, r)) * shadow;
	float a = 1.0 - (1.0 - rg) * (1.0 - sh);
	ALBEDO = color.rgb * rg / max(a, 1e-4);
	ALPHA = a;
}
