class_name CameraRig
extends Node3D
## RTS camera: pivot on the ground plane, angled perspective camera.
## Pan: WASD/arrows (when not consumed as hotkeys), screen-edge, middle-drag.
## Zoom: wheel. Screen shake via add_shake().

signal moved
signal zoomed(factor: float)   # wheel zoom by the user (follow-cam scales its framing by it)

@export var pitch_deg := 62.0
@export var min_dist := 9.0
@export var max_dist := 96.0
@export var pan_speed := 22.0
@export var edge_margin := 6
var bounds := Rect2(0, 0, 64, 64)
var dist := 22.0
var edge_scroll := true
var keys_enabled := true
var key_block: Callable           # returns true if a pan key is being used as a hotkey
var camera: Camera3D

## Lens (#33): a narrow FOV with a steeper pitch keeps towers upright and roughly halves the
## ground hidden behind them. `dist` stays the logical zoom (what every framing, pan-speed
## and zoom-limit number is tuned in); the camera sits DIST_K further out so the same
## ground width as the old 42-degree lens fits on screen.
const FOV := 25.0
const DIST_K := 1.7311   # tan(42/2) / tan(25/2)

var _target_dist := 22.0
var _shake := 0.0
var _shake_t := 0.0
var _drag := false
var _drag_last := Vector2.ZERO

func _ready() -> void:
	camera = Camera3D.new()
	camera.fov = FOV
	camera.near = 0.5
	camera.far = 400.0
	add_child(camera)
	_apply()

func focus(tile: Vector2) -> void:
	position = Vector3(tile.x, 0, tile.y)
	_clamp()
	_apply()

func focus_tile() -> Vector2:
	return Vector2(position.x, position.z)

func add_shake(amount: float) -> void:
	_shake = clampf(_shake + amount, 0.0, 1.2)

func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.button_index == MOUSE_BUTTON_WHEEL_UP and mb.pressed:
			_target_dist = clampf(_target_dist * 0.88, min_dist, max_dist)
			zoomed.emit(0.88)
		elif mb.button_index == MOUSE_BUTTON_WHEEL_DOWN and mb.pressed:
			_target_dist = clampf(_target_dist * 1.12, min_dist, max_dist)
			zoomed.emit(1.12)
		elif mb.button_index == MOUSE_BUTTON_MIDDLE:
			_drag = mb.pressed
			_drag_last = mb.position
	elif event is InputEventMouseMotion and _drag:
		var mm := event as InputEventMouseMotion
		var d := mm.position - _drag_last
		_drag_last = mm.position
		var k := dist / 900.0 * 1.6
		position -= Vector3(d.x, 0, d.y) * k
		_clamp()
		_apply()
		moved.emit()

func _process(delta: float) -> void:
	var v := Vector2.ZERO
	if keys_enabled:
		var blocked: bool = key_block.is_valid() and key_block.call()
		if Input.is_key_pressed(KEY_LEFT) or (Input.is_key_pressed(KEY_A) and not blocked):
			v.x -= 1
		if Input.is_key_pressed(KEY_RIGHT) or (Input.is_key_pressed(KEY_D) and not Input.is_key_pressed(KEY_CTRL)):
			v.x += 1
		if Input.is_key_pressed(KEY_UP) or (Input.is_key_pressed(KEY_W) and not Input.is_key_pressed(KEY_CTRL)):
			v.y -= 1
		if Input.is_key_pressed(KEY_DOWN) or (Input.is_key_pressed(KEY_S) and not blocked):
			v.y += 1
	if edge_scroll and DisplayServer.window_is_focused():
		var vp := get_viewport()
		var mp := vp.get_mouse_position()
		var sz := vp.get_visible_rect().size
		if mp.x >= 0 and mp.y >= 0 and mp.x <= sz.x and mp.y <= sz.y:
			if mp.x < edge_margin: v.x -= 1
			elif mp.x > sz.x - edge_margin: v.x += 1
			if mp.y < edge_margin: v.y -= 1
			elif mp.y > sz.y - edge_margin: v.y += 1
	if v != Vector2.ZERO:
		var sp := pan_speed * (dist / 22.0)
		position += Vector3(v.x, 0, v.y).normalized() * sp * delta
		_clamp()
		moved.emit()
	dist = lerpf(dist, _target_dist, minf(1.0, delta * 10.0))
	_shake = maxf(0.0, _shake - delta * 2.2)
	_shake_t += delta
	_apply()

func _clamp() -> void:
	# zoomed far out the pivot may sit past the bottom edge so the whole map fits above the HUD
	var extra := maxf(0.0, dist - 40.0) * 0.6
	position.x = clampf(position.x, bounds.position.x, bounds.end.x)
	position.z = clampf(position.z, bounds.position.y + 2.0, bounds.end.y + 4.0 + extra)

## Smallest distance at which the whole bounds rect, viewed from `center`, projects inside
## `screen_rect` (viewport pixels). Restores the current pose afterwards.
func fit_dist(center: Vector2, screen_rect: Rect2) -> float:
	var saved_pos := position
	var saved_dist := dist
	var corners := [bounds.position, Vector2(bounds.end.x, bounds.position.y), bounds.end, Vector2(bounds.position.x, bounds.end.y)]
	var lo := min_dist
	var hi := max_dist
	position = Vector3(center.x, 0, center.y)
	for i in 18:
		var mid := (lo + hi) * 0.5
		dist = mid
		_apply_pose()
		var ok := true
		for c in corners:
			if not screen_rect.has_point(camera.unproject_position(Vector3(c.x, 0, c.y))):
				ok = false
				break
		if ok:
			hi = mid
		else:
			lo = mid
	position = saved_pos
	dist = saved_dist
	_apply()
	return hi

func _apply_pose() -> void:
	var p := deg_to_rad(pitch_deg)
	camera.position = Vector3(0, sin(p), cos(p)) * dist * DIST_K
	camera.rotation = Vector3(-p, 0, 0)
	camera.force_update_transform()

func _apply() -> void:
	if camera == null:
		return
	var p := deg_to_rad(pitch_deg)
	camera.position = Vector3(0, sin(p), cos(p)) * dist * DIST_K
	camera.rotation = Vector3(-p, 0, 0)
	if _shake > 0.0:
		var s := _shake * _shake * 0.35
		camera.position += Vector3(sin(_shake_t * 53.0), sin(_shake_t * 41.0 + 1.3), cos(_shake_t * 47.0)) * s
		camera.rotation.z = sin(_shake_t * 37.0) * s * 0.03

## Ground-plane hit for a screen point -> tile coords (Vector2), or null.
func screen_to_tile(sp: Vector2) -> Variant:
	var from := camera.project_ray_origin(sp)
	var dir := camera.project_ray_normal(sp)
	if absf(dir.y) < 0.0001:
		return null
	var t := -from.y / dir.y
	if t < 0:
		return null
	var hit := from + dir * t
	return Vector2(hit.x, hit.z)

func tile_to_screen(tile: Vector2, h: float = 0.0) -> Vector2:
	return camera.unproject_position(Vector3(tile.x, h, tile.y))

## Four ground corners of the view (for the minimap frustum)
func view_quad() -> PackedVector2Array:
	var sz := get_viewport().get_visible_rect().size
	var out := PackedVector2Array()
	for c in [Vector2(0, 0), Vector2(sz.x, 0), Vector2(sz.x, sz.y), Vector2(0, sz.y)]:
		var t = screen_to_tile(c)
		if t == null:
			t = focus_tile()
		out.append(t)
	return out
