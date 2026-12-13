extends SceneTree
## Dev: render the world with the real Sim (+ a staged fight), run some ticks of scripted combat,
## save a screenshot. godot --path game -s res://ui/dev/render_test.gd -- --out=/tmp/x.png

var world: WorldView
var sim
var frames := 0
var out := "user://render_test.png"
var focus := Vector2(10, 10)
var dist := 22.0
var nofog := false
var shot_frame := 90

func _initialize() -> void:
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--out="):
			out = a.substr(6)
		elif a.begins_with("--focus="):
			var p := a.substr(8).split(",")
			focus = Vector2(float(p[0]), float(p[1]))
		elif a.begins_with("--frame="):
			shot_frame = int(a.substr(8))
		elif a == "--nofog":
			nofog = true
		elif a.begins_with("--dist="):
			dist = float(a.substr(7))
	sim = Sim.new({"seed": 7, "players": [{"faction": "hackers"}, {"faction": "suits"}]})
	# DEV ONLY: spawn armies near the middle for a fight (private sim helpers, not gameplay)
	for i in 6:
		sim._spawn_unit(0, "infantry", 28000 + i * 700, 28000 + (i % 2) * 700)
		sim._spawn_unit(1, "infantry", 34000 + i * 700, 33000 + (i % 2) * 700)
	sim._spawn_unit(0, "tank", 27000, 30500)
	sim._spawn_unit(1, "tank", 36000, 35000)
	sim._spawn_building(0, "barracks", 12, 4, true)
	sim._spawn_building(0, "factory", 4, 12, false)
	var node := -1
	for e in sim.view(-1).entities:
		if e.kind == "resource" and node < 0:
			node = int(e.id)
	for e in sim.view(-1).entities:
		if e.kind == "unit" and e.type != "worker":
			sim.submit(e.owner, {"tool": "attack_move", "units": [e.id], "x": 31.0, "y": 31.0})
		elif e.type == "worker" and e.owner == 0 and node >= 0:
			sim.submit(0, {"tool": "gather", "units": [e.id], "node": node})
	world = WorldView.new()
	root.add_child(world)
	world.setup(sim._map_data, ["hackers", "suits"], 0, not nofog)
	world.cam.dist = dist
	world.cam.focus(focus)

func _process(delta: float) -> bool:
	frames += 1
	for i in 3:
		sim.step()
	world.sync(sim.view(0))
	world.play_events(sim.events_since(sim.tick - 3))
	world.alpha = 1.0
	if frames == shot_frame:
		var img := root.get_viewport().get_texture().get_image()
		img.save_png(out)
		print("saved ", out, " tick=", sim.tick)
		return true
	return false
