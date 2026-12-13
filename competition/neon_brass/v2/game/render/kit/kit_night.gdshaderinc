// Night look for the Kenney City Kit buildings (#16): the pack's colormap darkened to a wet
// night city, its modelled window panes lit (warm / cyan / pink, some dark) and fog-of-war
// aware like tower.gdshaderinc. Shared by kit_night.gdshader (opaque) and
// kit_night_fade.gdshader (see-through twin swapped in by WorldView when a block hides units).

uniform sampler2D colormap : source_color, filter_linear_mipmap, hint_default_white;
uniform sampler2D fog_tex : filter_linear;
uniform vec2 map_size = vec2(64.0, 64.0);
uniform float fog_enabled = 1.0;
// Look-dev pass (#49): LightMap (rgb light, a openness) + darker, grounded walls. 0 = old look.
uniform sampler2D light_tex : filter_linear, repeat_disable;
uniform float look = 0.0;
uniform float seed = 0.0;
uniform float wall_k = 0.6;             // colormap brightness kept on walls (linear albedo)
uniform vec3 wall_tint = vec3(0.95, 0.88, 0.82);   // warm grey: the night light is already blue
uniform float window_density = 0.7;     // share of modelled panes lit
uniform float wall_windows = 0.4;       // share of procedural lit windows on plain wall
uniform float window_energy = 1.4;
// rgb = window colour, a = how much it replaces the warm/cyan/pink mix (0 = city windows)
uniform vec4 tint = vec4(0.0);
#ifdef FADE
uniform float fade = 0.22;
#endif

varying vec3 wpos;
varying vec3 wnorm;

float hash(vec3 p) { return fract(sin(dot(p, vec3(127.1, 311.7, 74.7)) + seed * 17.13) * 43758.5453); }

void vertex() {
	wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	wnorm = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
}

void fragment() {
	vec3 c = texture(colormap, UV).rgb;
	// window panes use the pack's blue / light-blue glass swatches (walls are grey or lavender)
	float glass = smoothstep(0.1, 0.2, c.b - c.r) * smoothstep(0.04, 0.09, c.g - c.r);
	float wall_side = 1.0 - step(0.6, abs(wnorm.y));
	float lum = dot(c, vec3(0.3, 0.55, 0.15));
	vec3 col = mix(vec3(lum), c, 0.35) * wall_tint * wall_k;
	// one random draw per ~pane-sized world cell: lit or dark, and its colour
	float r = hash(floor(wpos * vec3(2.2, 2.6, 2.2)));
	float lit = step(1.0 - window_density, r) * glass * wall_side;
	// plain wall (mid-grey swatch, not glass, not dark trim): sparse procedural office windows
	// on a world grid, so the low-poly blocks read as a lit night city from the RTS camera
	// (colormap is sampled as linear colour; dark trim and frames stay unlit)
	float plain = wall_side * (1.0 - glass) * step(0.12, lum);
	float along = abs(wnorm.x) > 0.5 ? wpos.z : wpos.x;
	vec2 cell = vec2(along * 2.6, wpos.y * 2.3);
	vec2 f = fract(cell);
	vec2 cw = fwidth(cell);
	float pane = smoothstep(0.22 - cw.x, 0.22 + cw.x, f.x) * (1.0 - smoothstep(0.78 - cw.x, 0.78 + cw.x, f.x))
		* smoothstep(0.3 - cw.y, 0.3 + cw.y, f.y) * (1.0 - smoothstep(0.75 - cw.y, 0.75 + cw.y, f.y));
	float r2 = hash(vec3(floor(cell), floor(wpos.x * 0.3) + floor(wpos.z * 0.3) * 7.0));
	float wlit = plain * pane * step(1.0 - wall_windows, r2) * step(0.7, wpos.y);
	lit = max(lit, wlit);
	r = mix(r, r2, step(0.5, wlit));
	vec3 wc = r > 0.95 ? vec3(0.3, 0.9, 1.0) : (r > 0.9 ? vec3(1.0, 0.35, 0.7) : vec3(1.0, 0.72, 0.38));
	// look: city windows are warm amber (neon carries the other hues)
	wc = mix(wc, mix(vec3(1.0, 0.58, 0.24), vec3(1.0, 0.80, 0.50), fract(r * 13.0)), look);
	wc = mix(wc, tint.rgb * (0.75 + 0.5 * fract(r * 7.0)), tint.a);
	col = mix(col, vec3(0.02, 0.025, 0.04), glass * 0.85);
	vec3 emit = wc * lit * window_energy;
	vec2 uv = wpos.xz / map_size;
	float fog = mix(1.0, texture(fog_tex, uv).r, fog_enabled);
	float expl = smoothstep(0.15, 0.45, fog);
	float vis = smoothstep(0.6, 0.95, fog);
	float k = mix(0.05, mix(0.4, 1.0, vis), expl);
	// look: walls darken toward the street and pick up the light pools in front of them;
	// roofs sit back so the street and the neon read first
	vec3 pool_emit = vec3(0.0);
	if (look > 0.5) {
		float side_k = 1.0 - step(0.6, abs(wnorm.y));
		vec3 pool = texture(light_tex, (wpos.xz + wnorm.xz * 0.75) / map_size).rgb;
		col *= mix(0.75, mix(0.5, 1.0, smoothstep(0.0, 1.8, wpos.y)), side_k);
		pool_emit = col * pool * side_k * exp(-wpos.y * 0.9) * 3.4;
	}
	ALBEDO = col * k;
	ROUGHNESS = mix(0.75, 0.15, glass);
	METALLIC = 0.1;
	EMISSION = (emit + pool_emit) * mix(0.0, mix(0.5, 1.0, vis), expl);
#ifdef FADE
	float fk = smoothstep(0.5, 1.1, wpos.y);
	ALPHA = mix(1.0, fade, fk);
	EMISSION *= mix(1.0, 0.35, fk);
#endif
}
