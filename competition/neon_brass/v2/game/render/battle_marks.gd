class_name BattleMarks
extends Node3D
## Persistent battle marks (#49): scorch / crack decals and a debris pool that stay where
## units and buildings die, so a fight leaves a record on the street. Two MultiMeshes (one
## draw call each), both capped ring buffers: the oldest mark or chunk is reused first.
## Presentation only: fed from the same events as the VFX, never read by the simulation.

const MARK_SHADER := preload("res://render/shaders/marks.gdshader")
const MAX_MARKS := 160
const MAX_DEBRIS := 480

var _marks: MultiMesh
var _mark_mat: ShaderMaterial
var _mark_i := 0
var _debris: MultiMesh
var _debris_i := 0
var _now := 0.0
var _rng := RandomNumberGenerator.new()   # visual only; never the sim's RNG

func _ready() -> void:
	if Look.on("marks"):
		_marks = MultiMesh.new()
		_marks.transform_format = MultiMesh.TRANSFORM_3D
		_marks.use_custom_data = true
		var pm := PlaneMesh.new()
		pm.size = Vector2(1, 1)
		_marks.mesh = pm
		_marks.instance_count = MAX_MARKS
		_marks.visible_instance_count = 0
		_mark_mat = ShaderMaterial.new()
		_mark_mat.shader = MARK_SHADER
		_mark_mat.render_priority = -120   # under unit bases and the ink / mist pass
		_add(_marks, _mark_mat)
	if Look.on("debris"):
		_debris = MultiMesh.new()
		_debris.transform_format = MultiMesh.TRANSFORM_3D
		_debris.use_colors = true
		var bm := BoxMesh.new()
		bm.size = Vector3(0.14, 0.05, 0.09)
		_debris.mesh = bm
		_debris.instance_count = MAX_DEBRIS
		_debris.visible_instance_count = 0
		var m := StandardMaterial3D.new()
		m.vertex_color_use_as_albedo = true
		m.roughness = 0.5
		m.metallic = 0.5 * (Mats.RD_METALLIC if Mats.rd else 1.0)
		_add(_debris, m)

func _add(mm: MultiMesh, mat: Material) -> void:
	var mi := MultiMeshInstance3D.new()
	mi.multimesh = mm
	mi.material_override = mat
	mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	mi.custom_aabb = AABB(Vector3(-64, -1, -64), Vector3(384, 4, 384))   # instances move; never cull
	add_child(mi)

func _process(delta: float) -> void:
	_now += delta
	if _mark_mat:
		_mark_mat.set_shader_parameter("now", _now)

## A scorch of `size` tiles across at `pos`; cracks 0..1 adds broken paving (big blasts).
func scorch(pos: Vector3, size: float, cracks: float = 0.0, strength: float = 1.0) -> void:
	if _marks == null:
		return
	var i := _mark_i % MAX_MARKS
	_mark_i += 1
	_marks.visible_instance_count = mini(_mark_i, MAX_MARKS)
	var b := Basis(Vector3.UP, _rng.randf() * TAU).scaled(Vector3(size, 1.0, size))
	# later marks sit a hair higher so overlapping ones do not z-fight
	_marks.set_instance_transform(i, Transform3D(b, Vector3(pos.x, 0.012 + 0.00002 * i, pos.z)))
	_marks.set_instance_custom_data(i, Color(_rng.randf(), cracks, _now, strength))

## `count` chunks thrown around `pos` within `radius`: dark iron, brass and a few in `team`.
func debris(pos: Vector3, count: int, radius: float, team: Color) -> void:
	if _debris == null:
		return
	for n in count:
		var i := _debris_i % MAX_DEBRIS
		_debris_i += 1
		var a := _rng.randf() * TAU
		var d := radius * (0.15 + 0.85 * sqrt(_rng.randf()))
		var s := _rng.randf_range(0.6, 1.7)
		var b := Basis.from_euler(Vector3(_rng.randf_range(-0.25, 0.25), _rng.randf() * TAU, _rng.randf_range(-0.25, 0.25))).scaled(Vector3(s, s * _rng.randf_range(0.6, 1.6), s))
		_debris.set_instance_transform(i, Transform3D(b, Vector3(pos.x + cos(a) * d, 0.03 * s, pos.z + sin(a) * d)))
		var pick := _rng.randf()
		var c := Color(0.07, 0.07, 0.08)
		if pick > 0.85:
			c = Color(team.r, team.g, team.b) * 0.55
		elif pick > 0.55:
			c = Art.BRASS_DARK
		_debris.set_instance_color(i, Mats.col(c))
	_debris.visible_instance_count = mini(_debris_i, MAX_DEBRIS)
