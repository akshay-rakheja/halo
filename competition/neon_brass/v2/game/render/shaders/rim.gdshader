shader_type spatial;
// Team-coloured fresnel rim drawn as a material_overlay on unit meshes: reads as a
// glowing outline so Hackers (cyan) and Suits (magenta) separate from the street.
render_mode blend_add, unshaded, cull_back, depth_draw_never, shadows_disabled;

uniform vec4 color : source_color = vec4(0.15, 0.95, 1.0, 1.0);
uniform float intensity = 2.2;
uniform float power = 3.4;
uniform float base = 0.0;

void fragment() {
	float rim = pow(1.0 - clamp(dot(NORMAL, VIEW), 0.0, 1.0), power);
	ALBEDO = color.rgb * intensity * (rim + base);
}
