// City block towers: grimy walls, procedural lit windows, brass bands, plated roofs; fog aware.
// Shared by tower.gdshader (opaque) and tower_fade.gdshader (see-through when a block hides
// units, #33). Also used for the Suits HQ glass with `tint` set (team-coloured windows).

uniform sampler2D fog_tex : filter_linear;
uniform vec2 map_size = vec2(64.0, 64.0);
uniform float fog_enabled = 1.0;
// Look-dev pass (#49): LightMap (rgb light, a openness) + darker, grounded walls. 0 = old look.
uniform sampler2D light_tex : filter_linear, repeat_disable;
uniform float look = 0.0;
uniform vec3 wall = vec3(0.12, 0.11, 0.125);
uniform vec3 trim = vec3(0.45, 0.32, 0.14);
uniform float seed = 0.0;
uniform float window_density = 0.35;
uniform float window_energy = 0.9;
// rgb = window colour, a = how much it replaces the warm/cyan/pink mix (0 = city windows)
uniform vec4 tint = vec4(0.0);
// CC0 ambientCG surfaces (assets/terrain/ambientcg), sampled in world space
uniform sampler2D wall_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable, hint_default_white;
uniform sampler2D wall_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D roof_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable, hint_default_white;
uniform sampler2D roof_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform float detail = 1.0;   // 0 = flat colours (no texture detail)
uniform float d_albedo = 1.0;
uniform float d_normal = 1.0;
uniform float roof_metal = 0.15;
#ifdef FADE
uniform float fade = 0.22;
#endif

varying vec3 wpos;
varying vec3 wnorm;
varying vec3 opos;
varying vec3 msize;

float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7)) + seed * 17.13) * 43758.5453); }

// Anti-aliased step for procedural lines (MSAA only smooths geometry edges). `w` is the
// screen-space footprint of x, taken from the continuous coordinate (fwidth of a fract()
// spikes at the wrap and would draw seams).
float aastep(float edge, float x, float w) {
	w = max(w, 1e-4) * 0.75;
	return smoothstep(edge - w, edge + w, x);
}

// Texture as a multiplier around 1.0: divide by its 1x1 mip (the average colour), so the
// procedural base colour keeps its brightness whatever the texture's exposure or encoding.
vec3 detail_mul(sampler2D t, vec2 uv) {
	return texture(t, uv).rgb / max(textureLod(t, vec2(0.5), 12.0).rgb, vec3(0.02));
}

void vertex() {
	wpos = (MODEL_MATRIX * vec4(VERTEX, 1.0)).xyz;
	wnorm = normalize((MODEL_MATRIX * vec4(NORMAL, 0.0)).xyz);
	opos = VERTEX;
	msize = vec3(length(MODEL_MATRIX[0].xyz), length(MODEL_MATRIX[1].xyz), length(MODEL_MATRIX[2].xyz));
}

void fragment() {
	vec3 col = wall;
	vec3 emit = vec3(0.0);
	float rough = 0.8;
	float metal = 0.0;
	vec3 nmap = vec3(0.5, 0.5, 1.0);
	if (abs(wnorm.y) < 0.5) {
		float along = abs(wnorm.x) > 0.5 ? wpos.z : wpos.x;
		vec2 cell = vec2(along * 3.0, wpos.y * 2.6);
		vec2 id = floor(cell);
		vec2 f = fract(cell);
		vec2 cw = fwidth(cell);
		float win = aastep(0.2, f.x, cw.x) * (1.0 - aastep(0.8, f.x, cw.x)) * aastep(0.25, f.y, cw.y) * (1.0 - aastep(0.75, f.y, cw.y));
		float r = hash(id + floor(wpos.xz * 0.1) * 13.0);
		float lit = step(1.0 - window_density, r) * win * step(0.8, wpos.y);
		vec3 wc = r > 0.93 ? vec3(0.3, 0.9, 1.0) : (r > 0.86 ? vec3(1.0, 0.35, 0.7) : vec3(1.0, 0.7, 0.35));
		wc = mix(wc, mix(vec3(1.0, 0.58, 0.24), vec3(1.0, 0.80, 0.50), fract(r * 13.0)), look);
		wc = mix(wc, tint.rgb * (0.75 + 0.5 * fract(r * 7.0)), tint.a);
		emit = wc * lit * window_energy;
		vec2 tuv = vec2(along, wpos.y) * 0.35;
				col *= mix(vec3(1.0), detail_mul(wall_albedo, tuv), 0.55 * detail * d_albedo * (1.0 - win));
		nmap = mix(vec3(0.5, 0.5, 1.0), texture(wall_normal, tuv).rgb, detail * d_normal * (1.0 - win));
		col = mix(col, vec3(0.02, 0.025, 0.04), win);
		rough = mix(rough, 0.15, win);
		// horizontal brass bands every 3 units
		float band = 1.0 - aastep(0.05, fract(wpos.y / 3.0), fwidth(wpos.y) / 3.0);
		col = mix(col, trim, band);
		metal = band * 0.8;
		rough = mix(rough, 0.35, band);
	} else {
		col = wall * 0.85;
		// roof: diamond plate with vents
		vec2 g = abs(fract(wpos.xz * 0.5) - 0.5);
		col *= 0.8 + 0.4 * step(0.4, max(g.x, g.y));
		vec2 tuv = wpos.xz * 0.5;
		col *= mix(vec3(1.0), detail_mul(roof_albedo, tuv), 0.7 * detail * d_albedo);
		nmap = mix(vec3(0.5, 0.5, 1.0), texture(roof_normal, tuv).rgb, detail * d_normal);
		metal = roof_metal * detail;
		rough = mix(0.8, 0.45, detail);
		// brass parapet around the roof edge: the steeper camera mostly sees roofs (#33)
		vec2 edge = (0.5 - abs(opos.xz)) * msize.xz;
		float rim = 1.0 - aastep(0.11, min(edge.x, edge.y), length(fwidth(wpos.xz)));
		col = mix(col, trim * 0.8, rim);
		metal = mix(metal, 0.8, rim);
		rough = mix(rough, 0.35, rim);
		nmap = mix(nmap, vec3(0.5, 0.5, 1.0), rim);
	}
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
	ROUGHNESS = rough;
	METALLIC = metal;
	NORMAL_MAP = nmap;
	NORMAL_MAP_DEPTH = 0.8;
	EMISSION = (emit + pool_emit) * mix(0.0, mix(0.5, 1.0, vis), expl);
#ifdef FADE
	// keep the bottom half-unit solid so the footprint still reads as a wall
	float fk = smoothstep(0.5, 1.1, wpos.y);
	ALPHA = mix(1.0, fade, fk);
	EMISSION *= mix(1.0, 0.35, fk);
#endif
}
