extends Node
## DEV: one-shot census of what the 3D world is made of, per entity kind/type: mesh instances,
## sprites, lights, shadow casters, overlay materials. Prints JSON and quits.
##   godot --path game -- --replay=<r> --movie --movie-start=4100 --intro=0 --perf-census

var _t := 0.0

func _process(delta: float) -> void:
	_t += delta
	if _t < 3.0:
		return
	var gs := get_parent().get_children().filter(func(c): return c is GameScreen)
	if gs.is_empty():
		return
	var g: GameScreen = gs[0]
	var by_type := {}
	for v in g.world.visuals.values():
		var key: String = "%s/%s" % [v.kind, v.type]
		if not by_type.has(key):
			by_type[key] = {"n": 0, "meshes": 0, "sprites": 0, "lights": 0, "casters": 0, "overlay": 0}
		var e: Dictionary = by_type[key]
		e.n += 1
		for gi in (v as Node).find_children("*", "GeometryInstance3D", true, false):
			if gi is MeshInstance3D:
				e.meshes += 1
				if (gi as MeshInstance3D).material_overlay:
					e.overlay += 1
			elif gi is SpriteBase3D:
				e.sprites += 1
			if (gi as GeometryInstance3D).cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_OFF and (gi as Node3D).is_visible_in_tree():
				e.casters += 1
		e.lights += (v as Node).find_children("*", "Light3D", true, false).size()
	var all_lights := g.world.find_children("*", "Light3D", true, false)
	var omni_vis := 0
	for l in all_lights:
		if (l as Node3D).is_visible_in_tree() and l is OmniLight3D:
			omni_vis += 1
	var geo := g.world.find_children("*", "GeometryInstance3D", true, false)
	print(JSON.stringify({"census": {"by_type": by_type, "lights_total": all_lights.size(), "omni_visible": omni_vis,
		"geometry_total": geo.size(), "vfx_children": g.world.vfx.get_child_count()}}))
	get_tree().quit()
