class_name LookInkEffect
extends CompositorEffect
## Ink outlines + low mist as a post-transparent compositor effect (#49). One blended
## full-screen triangle into the resolved colour buffer after the scene pass has ended, so the scene
## pass is not split the way a depth-reading material splits it on the mobile renderer
## (render/shaders/post_ink.gdshader, kept as the fallback: `--look-off=inkfx`).
## Same maths as that shader. It runs after the transparent pass, so ink lands on top of
## additive effects (it cannot read the colour it blends onto). Approach after Hollowcore's post shader (MIT, (c) 2026 Kevin Ngo;
## see ASSETS.md "Third-party code").

const VERT := """
#version 450
layout(location = 0) out vec2 uv;
void main() {
	vec2 v = vec2(float((gl_VertexIndex << 1) & 2), float(gl_VertexIndex & 2));
	uv = v;
	gl_Position = vec4(v * 2.0 - 1.0, 0.0, 1.0);
}
"""

const FRAG := """
#version 450
layout(location = 0) in vec2 uv;
layout(location = 0) out vec4 frag;

#ifdef MS
layout(set = 0, binding = 0) uniform sampler2DMS depth_tex;
#else
layout(set = 0, binding = 0) uniform sampler2D depth_tex;
#endif
layout(set = 0, binding = 1) uniform sampler2D light_tex;
layout(set = 0, binding = 2) uniform sampler2D fog_tex;
layout(set = 0, binding = 3) uniform sampler2D noise_tex;

layout(push_constant, std430) uniform Params {
	vec4 cam_x;        // camera basis columns + origin (world)
	vec4 cam_y;
	vec4 cam_z;
	vec4 cam_o;
	vec2 size;
	vec2 map_size;
	float near;
	float far;
	float tan_half;    // tan(fov_y / 2)
	float ink;
	float ink_px;
	float mist;
	float mist_top;
	float time;
	float fog_enabled;
	float pad0;
	float pad1;
	float pad2;
} p;

const vec3 INK_COLOR = vec3(0.004, 0.006, 0.012);
const vec3 MIST_COLOR = vec3(0.30, 0.36, 0.42);
const vec3 MIST_AMBIENT = vec3(0.04, 0.05, 0.065);

float lin(float d) {
	// reverse-Z perspective depth -> view distance
	return p.near * p.far / (p.near + d * (p.far - p.near));
}
float raw(ivec2 c) {
	return texelFetch(depth_tex, clamp(c, ivec2(0), ivec2(p.size) - 1), 0).r;
}

void main() {
	ivec2 c = ivec2(gl_FragCoord.xy);
	float d = raw(c);
	if (d <= 1e-6) discard;
	float z0 = lin(d);
	vec2 ndc = vec2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
	vec3 view = vec3(ndc.x * p.tan_half * p.size.x / p.size.y, ndc.y * p.tan_half, -1.0) * z0;
	vec3 world = p.cam_o.xyz + p.cam_x.xyz * view.x + p.cam_y.xyz * view.y + p.cam_z.xyz * view.z;
	vec2 muv = world.xz / p.map_size;
	float fow = mix(1.0, textureLod(fog_tex, muv, 0.0).r, p.fog_enabled);
	float expl = smoothstep(0.15, 0.45, fow);
	float ia = 0.0;
	float ma = 0.0;
	vec3 mcol = vec3(0.0);
	if (p.ink > 0.0) {
		int o = max(1, int(round(p.ink_px * p.size.y / 900.0)));
		float zl = lin(raw(c - ivec2(o, 0)));
		float zr = lin(raw(c + ivec2(o, 0)));
		float zu = lin(raw(c - ivec2(0, o)));
		float zd = lin(raw(c + ivec2(0, o)));
		float e = max(abs(zl + zr - 2.0 * z0), abs(zu + zd - 2.0 * z0)) / z0;
		float sil = smoothstep(0.0025, 0.007, e);
		float crease = smoothstep(0.0004, 0.0012, e) * 0.35;
		ia = p.ink * max(sil, crease) * mix(0.35, 1.0, expl);
	}
	if (p.mist > 0.0 && world.y < p.mist_top) {
		vec4 lm = textureLod(light_tex, muv, 0.0);
		// mist only shows where light reaches it; the unlit street stays black
		float lit = clamp(dot(lm.rgb, vec3(0.4)), 0.0, 1.0);
		if (lit > 0.01) {
			vec3 ray = world - p.cam_o.xyz;
			float in_layer = (p.mist_top - world.y) / max(-ray.y / length(ray), 0.15);
			vec2 q = world.xz * 0.02 + p.time * vec2(0.0044, 0.0025);
			float n = textureLod(noise_tex, q, 0.0).r * 0.6 + textureLod(noise_tex, q * 2.7 + p.time * vec2(-0.004, 0.005), 0.0).r * 0.4;
			float dens = p.mist * (0.03 + 0.5 * smoothstep(0.45, 0.8, n)) * lit;
			ma = clamp(1.0 - exp(-dens * in_layer), 0.0, 0.3) * expl;
			mcol = (lm.rgb * 0.6 + MIST_AMBIENT) * MIST_COLOR;
		}
	}
	float a = 1.0 - (1.0 - ma) * (1.0 - ia);
	if (a <= 0.002) discard;
	frag = vec4(mix(mcol, INK_COLOR, ia / a), a);
}
"""

var ink := 0.9
var ink_px := 1.25
var mist := 0.5
var mist_top := 0.9
var map_size := Vector2(64, 64)
var fog_enabled := false
var time_scale := 1.0
var light_tex: Texture2D
var fog_tex: Texture2D
var noise_tex: Texture2D
var camera: Camera3D
## false once the shader failed to build (WorldView then falls back to the quad pass)
var ok := true

var _rd: RenderingDevice
var _shaders := {}     # multisampled depth? -> shader RID (invalid RID when it failed)
var _pipes := {}
var _nearest: RID
var _linear: RID
var _linear_wrap: RID
var _time := 0.0
var _last_ms := 0

func _init() -> void:
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_color = true
	_rd = RenderingServer.get_rendering_device()

func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd:
		for s in _shaders.values():
			if (s as RID).is_valid():
				_rd.free_rid(s)   # frees its pipelines too
		for s in [_nearest, _linear, _linear_wrap]:
			if s.is_valid():
				_rd.free_rid(s)

## Pipeline per (framebuffer format, multisampled depth).
func _pipeline(fb_format: int, ms: bool) -> RID:
	var key := "%d|%s" % [fb_format, ms]
	if not _pipes.has(key):
		_pipes[key] = RID()
		if not _shaders.has(ms):
			_shaders[ms] = RID()
			var src := RDShaderSource.new()
			src.language = RenderingDevice.SHADER_LANGUAGE_GLSL
			src.source_vertex = VERT
			src.source_fragment = FRAG.replace("#version 450", "#version 450\n#define MS") if ms else FRAG
			var spirv := _rd.shader_compile_spirv_from_source(src)
			if spirv.compile_error_vertex == "" and spirv.compile_error_fragment == "":
				_shaders[ms] = _rd.shader_create_from_spirv(spirv)
			else:
				push_warning("LookInkEffect: " + spirv.compile_error_vertex + spirv.compile_error_fragment)
		if (_shaders[ms] as RID).is_valid():
			var blend := RDPipelineColorBlendState.new()
			var att := RDPipelineColorBlendStateAttachment.new()
			att.enable_blend = true
			att.src_color_blend_factor = RenderingDevice.BLEND_FACTOR_SRC_ALPHA
			att.dst_color_blend_factor = RenderingDevice.BLEND_FACTOR_ONE_MINUS_SRC_ALPHA
			att.src_alpha_blend_factor = RenderingDevice.BLEND_FACTOR_ZERO
			att.dst_alpha_blend_factor = RenderingDevice.BLEND_FACTOR_ONE
			blend.attachments = [att]
			_pipes[key] = _rd.render_pipeline_create(_shaders[ms], fb_format, RenderingDevice.INVALID_ID,
				RenderingDevice.RENDER_PRIMITIVE_TRIANGLES, RDPipelineRasterizationState.new(),
				RDPipelineMultisampleState.new(), RDPipelineDepthStencilState.new(), blend)
		if not (_pipes[key] as RID).is_valid():
			ok = false
	return _pipes[key]

func _sampler(filter: int, repeat: int) -> RID:
	var st := RDSamplerState.new()
	st.min_filter = filter
	st.mag_filter = filter
	st.repeat_u = repeat
	st.repeat_v = repeat
	return _rd.sampler_create(st)

func _tex_uniform(binding: int, sampler: RID, tex: RID) -> RDUniform:
	var u := RDUniform.new()
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	u.binding = binding
	u.add_id(sampler)
	u.add_id(tex)
	return u

func _render_callback(type: int, render_data: RenderData) -> void:
	if _rd == null or type != EFFECT_CALLBACK_TYPE_POST_TRANSPARENT or not ok:
		return
	if light_tex == null or fog_tex == null or noise_tex == null or not is_instance_valid(camera):
		return
	var bufs := render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene := render_data.get_render_scene_data()
	if bufs == null or scene == null:
		return
	var size := bufs.get_internal_size()
	if size.x == 0 or size.y == 0:
		return
	var lt := RenderingServer.texture_get_rd_texture(light_tex.get_rid())
	var ft := RenderingServer.texture_get_rd_texture(fog_tex.get_rid())
	var nt := RenderingServer.texture_get_rd_texture(noise_tex.get_rid())
	if not (lt.is_valid() and ft.is_valid() and nt.is_valid()):
		return
	if not _nearest.is_valid():
		_nearest = _sampler(RenderingDevice.SAMPLER_FILTER_NEAREST, RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE)
		_linear = _sampler(RenderingDevice.SAMPLER_FILTER_LINEAR, RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE)
		_linear_wrap = _sampler(RenderingDevice.SAMPLER_FILTER_LINEAR, RenderingDevice.SAMPLER_REPEAT_MODE_REPEAT)
	var now := Time.get_ticks_msec()
	_time += minf((now - _last_ms) / 1000.0, 0.1) * time_scale
	_last_ms = now
	var xf := scene.get_cam_transform()
	var pc := PackedFloat32Array()
	for v in [xf.basis.x, xf.basis.y, xf.basis.z, xf.origin]:
		pc.append_array([v.x, v.y, v.z, 0.0])
	pc.append_array([size.x, size.y, map_size.x, map_size.y,
		camera.near, camera.far, tan(deg_to_rad(camera.fov) * 0.5), ink,
		ink_px, mist, mist_top, _time,
		1.0 if fog_enabled else 0.0, 0.0, 0.0, 0.0])
	var bytes := pc.to_byte_array()
	var ms := bufs.get_msaa_3d() != RenderingServer.VIEWPORT_MSAA_DISABLED
	for view in bufs.get_view_count():
		var color := bufs.get_color_layer(view)
		# the mobile renderer cannot resolve depth for an effect: read sample 0 of the
		# multisampled depth buffer directly
		var depth := bufs.get_depth_layer(view, ms)
		if not (color.is_valid() and depth.is_valid()):
			continue
		var fb := FramebufferCacheRD.get_cache_multipass([color], [], 1)
		if not fb.is_valid():
			ok = false
			return
		var pipe := _pipeline(_rd.framebuffer_get_format(fb), ms)
		if not pipe.is_valid():
			return
		var uset := UniformSetCacheRD.get_cache(_shaders[ms], 0, [
			_tex_uniform(0, _nearest, depth), _tex_uniform(1, _linear, lt),
			_tex_uniform(2, _linear, ft), _tex_uniform(3, _linear_wrap, nt)])
		var dl := _rd.draw_list_begin(fb, RenderingDevice.DRAW_DEFAULT_ALL)
		_rd.draw_list_bind_render_pipeline(dl, pipe)
		_rd.draw_list_bind_uniform_set(dl, uset, 0)
		_rd.draw_list_set_push_constant(dl, bytes, bytes.size())
		_rd.draw_list_draw(dl, false, 1, 3)
		_rd.draw_list_end()
