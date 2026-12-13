shader_type spatial;
// Wet night asphalt with puddles, lane marks, sidewalks and fog-of-war.
// map_tex: R = blocked, G = decoration, B = sidewalk (curb next to blocks). 1 texel per tile.
// fog_tex: R = 1 visible, 0.5 explored, 0 unexplored.

uniform sampler2D map_tex : filter_nearest;
uniform sampler2D fog_tex : filter_linear;
uniform vec2 map_size = vec2(64.0, 64.0);
uniform float fog_enabled = 1.0;
uniform float time_scale = 1.0;
uniform vec3 asphalt = vec3(0.15, 0.155, 0.185);
uniform vec3 sidewalk = vec3(0.30, 0.285, 0.28);
uniform vec3 mark = vec3(0.95, 0.78, 0.32);
uniform vec3 curb = vec3(1.0, 0.62, 0.22);
uniform vec3 dead_zone = vec3(0.05, 0.25, 0.4);
// CC0 ambientCG surfaces (assets/terrain/ambientcg), sampled in world space (#33)
uniform sampler2D asphalt_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable, hint_default_white;
uniform sampler2D asphalt_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D asphalt_rough : hint_roughness_r, filter_linear_mipmap_anisotropic, repeat_enable;
uniform sampler2D sidewalk_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable, hint_default_white;
uniform sampler2D sidewalk_normal : hint_normal, filter_linear_mipmap_anisotropic, repeat_enable;
// tiling paintings cut from the concept art (assets/terrain/neon_brass_concept, #49)
uniform sampler2D cobble_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable, hint_default_white;
uniform sampler2D road_albedo : source_color, filter_linear_mipmap_anisotropic, repeat_enable, hint_default_white;
uniform float detail = 1.0;          // 0 = the old flat procedural look
uniform float d_albedo = 1.0;
uniform float d_normal = 1.0;
uniform float d_rough = 1.0;
// Look-dev pass (#49), see render/look.gd. All 0 = the old look.
uniform sampler2D light_tex : filter_linear, repeat_disable;   // LightMap: rgb light, a openness
uniform float look = 0.0;          // "value": dark neutral street
uniform float look_detail = 0.0;   // macro variation, light-catching puddles, manholes
uniform float light_k = 1.0;

varying vec3 wpos;

float hash(vec2 p) { return fract(sin(dot(p, vec2(127.1, 311.7))) * 43758.5453); }
float vnoise(vec2 p) {
	vec2 i = floor(p); vec2 f = fract(p);
	vec2 u = f * f * (3.0 - 2.0 * f);
	return mix(mix(hash(i), hash(i + vec2(1, 0)), u.x), mix(hash(i + vec2(0, 1)), hash(i + vec2(1, 1)), u.x), u.y);
}
float fbm(vec2 p) {
	float v = 0.0; float a = 0.5;
	for (int i = 0; i < 4; i++) { v += a * vnoise(p); p *= 2.03; a *= 0.5; }
	return v;
}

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
}

void fragment() {
	vec2 t = wpos.xz;
	vec2 uv = t / map_size;
	vec4 m = texture(map_tex, uv);
	vec2 f = fract(t);
	float n = fbm(t * 0.35);
	float grit = vnoise(t * 3.0) * 0.6 + vnoise(t * 7.0) * 0.4;

	vec3 base = mix(asphalt, vec3(0.165, 0.166, 0.172), look);
	vec4 lm = vec4(0.0, 0.0, 0.0, 1.0);
	if (look > 0.5) lm = texture(light_tex, uv);
	// macro variation: slow value drift and darker oily patches (breaks the tiling). The
	// noise comes from the asphalt roughness map read at two very low frequencies.
	float macro = 0.5;
	float oil = 0.0;
	if (look_detail > 0.5) {
		float avg = textureLod(asphalt_rough, vec2(0.5), 12.0).r;
		macro = clamp(0.5 + (textureLod(asphalt_rough, t * 0.021 + 0.37, 4.0).r - avg) * 5.0 + (textureLod(asphalt_rough, t * 0.0057, 5.0).r - avg) * 6.0, 0.0, 1.0);
		oil = smoothstep(0.6, 0.9, 0.5 + (textureLod(asphalt_rough, t.yx * 0.017 + 0.11, 4.0).r - avg) * 7.0);
		base *= (0.8 + 0.4 * macro) * (1.0 - 0.3 * oil);
	}
	vec3 col = base * (0.8 + 0.4 * grit);
	if (look_detail > 0.5) {
		// painted wet asphalt: streaks and cracks. Two orientations, swapped by the macro
		// noise, so the 5-tile repeat never lines up across a street.
		vec3 ra = detail_mul(road_albedo, t * 0.2);
		vec3 rb = detail_mul(road_albedo, t.yx * vec2(0.2, -0.2) + vec2(0.37, 0.61));
		col *= mix(vec3(1.0), mix(ra, rb, smoothstep(0.42, 0.58, macro)) * 0.92, 0.85);
	}
	float rough = 0.55 + 0.25 * grit;
	float spec = 0.5;
	vec2 auv = t * 0.3;
	col *= mix(vec3(1.0), detail_mul(asphalt_albedo, auv), 0.7 * detail * d_albedo);
	rough = mix(rough, texture(asphalt_rough, auv).r, 0.6 * detail * d_rough);
	vec3 nmap = mix(vec3(0.5, 0.5, 1.0), texture(asphalt_normal, auv).rgb, detail * d_normal);

	// cobbled street sections: whole 6x6 street cells (the lane grid) paved with setts
	if (look_detail > 0.5) {
		vec2 sc = floor((t + 3.0) / 6.0);
		float cob = step(0.78, hash(sc * 1.7 + 41.0));
		vec2 e6 = abs(fract((t + 3.0) / 6.0) - 0.5) * 6.0;
		cob *= 1.0 - smoothstep(2.75, 2.95, max(e6.x, e6.y) + (grit - 0.5) * 0.3);
		if (cob > 0.0) {
			// painted setts, about 5 to a tile (the map holds 7x7). An old hand-laid street,
			// not a repeated tile: the rows bow and drift (low-frequency warp of the lookup),
			// each sett has its own value / hue, patches are worn flat into grime, a few are
			// missing down to the road bed, some lie damp, and the grout (which is what draws
			// a dot grid) is eased once setts get small on screen.
			vec2 warp = vec2(vnoise(t * 0.45 + 3.1) + 0.5 * vnoise(t * 1.3 + 8.0), vnoise(t.yx * 0.45 + 9.7) + 0.5 * vnoise(t.yx * 1.3 + 2.0)) - 0.75;
			vec2 cuv = (t + warp * 0.22) / 1.4;
			vec2 cw = fwidth(t / 1.4) * 7.0;                // setts per pixel (unwarped: stable)
			float cwm = max(cw.x, cw.y);
			float near = 1.0 - smoothstep(0.12, 0.3, cwm);  // far: fade to the mean, no shimmer
			float mid = smoothstep(0.035, 0.085, cwm);      // default zoom: ease the grout
			float wear = smoothstep(0.42, 0.72, vnoise(t * 0.55 + 31.0) * 0.65 + vnoise(t * 1.7 + 5.0) * 0.35);
			float gone = smoothstep(0.70, 0.78, vnoise(t * 0.8 + 57.0) * 0.7 + grit * 0.3);
			float damp = smoothstep(0.5, 0.8, vnoise(t * 0.3 + 71.0));
			float drift = vnoise(t * 0.22 + 13.0);          // 2..6 tile value / hue drift
			vec3 cb = detail_mul(cobble_albedo, cuv);
			float cl = clamp(dot(cb, vec3(0.333)), 0.0, 2.0);
			cb = mix(vec3(cl), cb, 0.5);
			cb = mix(cb, max(cb, vec3(0.9)), max(mid * 0.55, wear * 0.75));   // shallower grout
			cb = mix(vec3(1.0), cb, near * (1.0 - 0.45 * wear));
			vec2 sid = floor(cuv * 7.0);
			float sv = hash(sid + 17.0);
			float shue = hash(sid * 1.3 + 5.0) - 0.5;
			vec3 tint = (0.80 + 0.40 * sv) * vec3(1.0 + 0.12 * shue, 1.0, 1.0 - 0.14 * shue);
			tint = mix(vec3(1.0), tint, near * (1.0 - 0.6 * wear));
			vec3 field = (0.82 + 0.36 * drift) * mix(vec3(1.05, 1.0, 0.93), vec3(0.95, 1.0, 1.07), drift) * (1.0 - 0.28 * damp);
			vec3 sett = mix(base * (0.9 + 0.2 * macro), col, 0.45 + 0.3 * wear) * cb * tint * field * 0.86;
			cob *= 1.0 - gone;
			col = mix(col, sett, cob);
			rough = mix(rough, mix(0.9, 0.55, smoothstep(0.8, 1.3, cl) * near) * (1.0 - 0.35 * damp), cob);
			nmap = mix(nmap, vec3(0.5, 0.5, 1.0), cob * 0.7);
		}
	}
	// puddles: big smooth patches, very glossy and darker
	float puddle = smoothstep(0.56, 0.62, n - 0.06 * look_detail);
	col = mix(col, base * mix(0.7, 0.82, look) + vec3(0.0, 0.004, 0.012) * look, puddle);
	rough = mix(rough, 0.04, puddle);
	spec = mix(spec, 0.9, puddle);
	nmap = mix(nmap, vec3(0.5, 0.5, 1.0), puddle * 0.85);   // standing water is flat

	// lane dashes every 8 tiles (streets run on the 12-grid of most maps; keep it subtle)
	vec2 tw = fwidth(t);
	float lane_x = (1.0 - aastep(0.05, abs(fract(t.x / 6.0) - 0.5) * 6.0, tw.x)) * aastep(0.5, fract(t.y * 0.5), tw.y * 0.5);
	float lane_y = (1.0 - aastep(0.05, abs(fract(t.y / 6.0) - 0.5) * 6.0, tw.y)) * aastep(0.5, fract(t.x * 0.5), tw.x * 0.5);
	float lanes = max(lane_x, lane_y) * (1.0 - m.b) * (1.0 - puddle * 0.7);
	// look: worn paint, no self-glow (only neon and light pools carry brightness)
	float worn = 1.0;
	if (look > 0.5) worn = smoothstep(0.25, 0.7, vnoise(t * 5.0) * 0.6 + macro * 0.5);
	lanes *= worn;
	col = mix(col, mark * mix(0.55, 0.30, look), lanes * 0.85);
	vec3 emit = mark * lanes * 0.10 * (1.0 - look);

	// sidewalks: paving slabs with seams
	if (m.b > 0.5 || m.r > 0.5) {
		vec2 g = abs(fract(t * 2.0) - 0.5);
		float seam = smoothstep(0.46, 0.5, max(g.x, g.y));
		col = mix(sidewalk, vec3(0.235, 0.228, 0.222), look) * (0.85 + 0.3 * grit) * (1.0 - seam * 0.5);
		col *= mix(1.0, 0.8 + 0.4 * macro, look_detail);
		vec2 suv = t * 0.5;
		col *= mix(vec3(1.0), detail_mul(sidewalk_albedo, suv), 0.7 * detail * d_albedo);
		nmap = mix(vec3(0.5, 0.5, 1.0), texture(sidewalk_normal, suv).rgb, detail * d_normal * (1.0 - puddle * 0.6));
		rough = mix(0.35, 0.7, grit) * (1.0 - puddle * 0.6);
		// lit curb edge where the sidewalk meets the road
		if (m.r < 0.5) {
			vec2 px = 1.0 / map_size;
			float e = 0.0;
			if (texture(map_tex, uv + vec2(px.x, 0.0)).b < 0.5 && texture(map_tex, uv + vec2(px.x, 0.0)).r < 0.5) e = max(e, smoothstep(0.88, 0.96, f.x));
			if (texture(map_tex, uv - vec2(px.x, 0.0)).b < 0.5 && texture(map_tex, uv - vec2(px.x, 0.0)).r < 0.5) e = max(e, smoothstep(0.12, 0.04, f.x));
			if (texture(map_tex, uv + vec2(0.0, px.y)).b < 0.5 && texture(map_tex, uv + vec2(0.0, px.y)).r < 0.5) e = max(e, smoothstep(0.88, 0.96, f.y));
			if (texture(map_tex, uv - vec2(0.0, px.y)).b < 0.5 && texture(map_tex, uv - vec2(0.0, px.y)).r < 0.5) e = max(e, smoothstep(0.12, 0.04, f.y));
			// look: a dull brass kerb strip instead of a lit orange line
			col = mix(col, mix(curb * 0.5, vec3(0.30, 0.215, 0.10), look), e * 0.6);
			emit += curb * e * 0.35 * (1.0 - look);
			rough = mix(rough, 0.35, e * look);
		}
	}
	// decoration tiles: brass grates
	float metal = 0.0;
	if (m.g > 0.5) {
		vec2 g = abs(fract(t * 4.0) - 0.5);
		float bar = aastep(0.32, g.x, fwidth(t.x) * 4.0);
		col = mix(vec3(0.25, 0.18, 0.08), vec3(0.02), bar);
		rough = 0.3;
		spec = 0.7;
		if (look_detail > 0.5) {
			// framed grate: brass frame, riveted corners, dark slots
			vec2 e = abs(f - 0.5);
			float frame = aastep(0.40, max(e.x, e.y), tw.x);
			float rivet = 1.0 - aastep(0.035, length(e - vec2(0.45)), tw.x);
			col = mix(col, vec3(0.34, 0.24, 0.10), frame);
			col = mix(col, vec3(0.5, 0.38, 0.17), rivet);
			metal = max(frame, 1.0 - bar) * 0.8;
		}
	} else if (look_detail > 0.5 && m.b < 0.5 && m.r < 0.5) {
		// brass manhole covers: one per 6x6 street cell at a hashed spot, only on open road
		vec2 cell = floor(t / 6.0);
		float hsh = hash(cell + 3.7);
		vec2 c = (cell + 0.5) * 6.0 + (vec2(hash(cell), hash(cell + 11.0)) - 0.5) * 3.0;
		vec4 mc = texture(map_tex, c / map_size);
		if (hsh > 0.45 && mc.r < 0.5 && mc.b < 0.5 && mc.g < 0.5) {
			vec2 d = t - c;
			float r = length(d);
			float w = tw.x;
			float disc = 1.0 - aastep(0.42, r, w);
			float ring = disc * aastep(0.34, r, w);
			float ang = atan(d.y, d.x);
			float spokes = (1.0 - aastep(0.30, r, w)) * aastep(0.10, r, w) * aastep(0.55, abs(fract(ang * 8.0 / 6.2832) - 0.5) * 2.0, 0.08 / max(r, 0.05));
			float hub = 1.0 - aastep(0.07, r, w);
			vec3 iron = vec3(0.07, 0.07, 0.078);
			vec3 brass_c = vec3(0.50, 0.36, 0.16) * (0.8 + 0.4 * grit);
			vec3 cover = mix(iron, brass_c, max(ring, max(spokes * 0.8, hub)));
			col = mix(col, cover, disc * (1.0 - puddle * 0.5));
			rough = mix(rough, 0.32, disc);
			spec = mix(spec, 0.8, disc);
			metal = disc * max(ring, max(spokes, hub)) * 0.85;
			nmap = mix(nmap, vec3(0.5, 0.5, 1.0), disc);
			// dark seam around the cover
			col *= 1.0 - 0.6 * (1.0 - aastep(0.035, abs(r - 0.44), w));
		}
	}
	// look: contact darkening from the light map's openness, light pools as emission
	col *= mix(1.0, (0.25 + 0.75 * lm.a) * 0.8, look);
	vec3 pool = lm.rgb * light_k;
	// puddles mirror the light above them: stronger, slightly whiter
	emit += (col * pool * 2.6 + pool * puddle * look_detail * 0.16 * (0.6 + 0.4 * lm.a)) * look;

	// fog of war
	float fog = mix(1.0, texture(fog_tex, uv).r, fog_enabled);
	float vis = smoothstep(0.6, 0.95, fog);
	float expl = smoothstep(0.15, 0.45, fog);
	float k = mix(0.1, mix(0.55, 1.0, vis), expl);
	ALBEDO = col * k;
	ROUGHNESS = mix(1.0, rough, expl);
	SPECULAR = spec * mix(0.0, mix(0.25, 1.0, vis), expl);
	METALLIC = metal;
	NORMAL_MAP = nmap;
	NORMAL_MAP_DEPTH = 1.0;
	// dead-zone grid in unexplored areas
	vec2 gg = abs(fract(t) - 0.5);
	float grid = smoothstep(0.47, 0.5, max(gg.x, gg.y));
	float scan = 0.5 + 0.5 * sin(t.y * 0.8 - TIME * 1.5 * time_scale);
	EMISSION = dead_zone * grid * (1.0 - expl) * (0.12 + 0.08 * scan) * fog_enabled + emit * k;
}
