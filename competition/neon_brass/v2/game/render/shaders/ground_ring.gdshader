shader_type spatial;
// Flat ring on the street (ruleset v2): a Neon Mast's capture radius with its capture-progress
// arc, a turret's anchor radius while placing, the sweep target preview. One quad, no mesh
// rebuilds: `progress` fills the arc clockwise from north (-z) in `arc` colour over the
// `base` ring. Colours are plain vec4 uniforms (no source_color): the value set is the
// value shown on both renderers (docs/rendering.md, look match).
render_mode unshaded, blend_add, depth_draw_never, cull_disabled, shadows_disabled, fog_disabled;

uniform vec4 base = vec4(0.8, 0.8, 1.0, 0.25);
uniform vec4 arc = vec4(1.0, 1.0, 1.0, 0.9);
uniform float progress = 0.0;      // 0..1 of the circle drawn in `arc`
uniform float width = 0.06;        // ring width as a fraction of the radius
uniform float fill = 0.0;          // faint disc inside the ring (0 = none)
uniform float dashes = 0.0;        // > 0: the base ring is dashed into this many segments

void fragment() {
	vec2 p = (UV - 0.5) * 2.0;
	float r = length(p);
	float w = fwidth(r);
	float ring = 1.0 - smoothstep(width * 0.5, width * 0.5 + w, abs(r - (1.0 - width * 0.5 - w)));
	float a = atan(p.x, -p.y);
	float f = (a < 0.0 ? a + 6.2831853 : a) / 6.2831853;
	vec4 c = f < progress ? arc : base;
	if (dashes > 0.0 && f >= progress && fract(f * dashes) > 0.55) {
		c.a *= 0.15;
	}
	float disc = (1.0 - smoothstep(1.0 - w, 1.0, r)) * fill;
	ALBEDO = c.rgb;
	ALPHA = clamp(c.a * ring + base.a * disc, 0.0, 1.0);
}
