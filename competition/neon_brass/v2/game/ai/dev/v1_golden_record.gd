extends SceneTree
## Records res://ai/tests/golden/v1_golden.json (see ai/tests/v1_golden_lib.gd): real-sim v1 observations as inputs,
## and every v1 prompt / schema / validation / bot output on them and on the fixtures.
##   godot --headless --path game -s res://ai/dev/v1_golden_record.gd
## Only re-record for an intended v1 change; the point of the file is that v2 work leaves it untouched.

const Lib = preload("res://ai/tests/v1_golden_lib.gd")
const Bot = preload("res://ai/scripted_bot.gd")
const Driver = preload("res://ai/dev/match_driver.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")

const CAPTURE_TICKS := [400, 3000, 4800]


func _initialize() -> void:
	_main.call_deferred()


func _main() -> void:
	var Sim: Variant = load("res://sim/sim.gd")
	var cfg := {"seed": 7, "map": "res://data/maps/district_one.json", "max_ticks": 9000,
		"players": [{"faction": "hackers", "controller": {"type": "scripted", "level": "hard"}},
			{"faction": "suits", "controller": {"type": "scripted", "level": "normal"}}]}
	var world: Object = Sim.new(cfg)
	var cs := [Bot.new(0, {"type": "scripted", "level": "hard"}, "hackers"), Bot.new(1, {"type": "scripted", "level": "normal"}, "suits")]
	var captured := {}
	var on_dec := func(p: int, obs: Dictionary, _d: Dictionary) -> void:
		for ct in CAPTURE_TICKS:
			var key := "sim_p%d_t%d" % [p, ct]
			if int(obs.tick) >= ct and not captured.has(key):
				captured[key] = obs.duplicate(true)
	await Driver.run(world, cs, 9000, on_dec)
	var inputs := {}
	for k in captured:
		# Round-trip through JSON like the test does when it loads the file.
		inputs[k] = Fixtures._intify(JSON.parse_string(JSON.stringify(captured[k])))
	var obs_all := Lib.fixture_observations()
	obs_all.merge(inputs)
	var out := {"_doc": "AI-lane v1 lock (ai/tests/v1_golden_lib.gd). Recorded before ruleset v2 work; must never change for v1.",
		"inputs": inputs, "outputs": Lib.build(obs_all)}
	DirAccess.make_dir_recursive_absolute(ProjectSettings.globalize_path("res://ai/tests/golden"))
	var f := FileAccess.open(Lib.PATH, FileAccess.WRITE)
	f.store_string(JSON.stringify(out, " ", false) + "\n")
	f.close()
	print("wrote %s: %d inputs, %d outputs" % [Lib.PATH, inputs.size(), out.outputs.size()])
	quit(0)
