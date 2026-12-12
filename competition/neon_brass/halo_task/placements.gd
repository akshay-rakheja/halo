extends SceneTree
## Valid build tiles of ruleset v2 decision states, straight from the sim. halo_task/placements.py drives it:
##
##   godot --headless --path game -s <repo>/harness/halo_task/placements.gd -- REQUEST.json OUT.jsonl
##
## REQUEST.json: {"jobs": [{"match": "<trace .jsonl | .replay.json>", "decisions": [[tick, player], ...]}]}.
## Each match is re-run once from its config (runner/branch_core.gd: both seats scripted, record_prompt dropped as it
## does not change play, the source replay's hash checkpoints checked on the way) and stopped at every listed tick
## before that tick's decisions: the state both seats observed at that tick (scripted seats' commands apply within
## their own tick). For every listed seat it writes one line:
##   {"match", "match_id", "tick", "player", "w", "h", "types": {building type: class}, "masks": {class: base64},
##    "check": {"brass", "buildings": [own building ids]}}
## types: the building types the seat may build now (faction, requirement, count limit: the sim's own list). class:
## "<w>x<h>", plus ":<type>" for a type with an anchor rule; types of one class share one placement rule. A mask holds
## bit k = ty * w + tx (LSB first in each byte), set iff sim.placement_error(player, type, tx, ty) == "": the whole
## footprint in the map, explored by the seat, free of terrain, buildings and brass nodes, and the anchor rule.
## check: what the Python side compares with the trace's observation at that tick; checkpoints_verified: the source
## replay's hash checkpoints passed so far in this match (0 when it has no replay file). A failed job writes {"match",
## "error"}. Read-only: no trace or replay is written.

const Core := preload("res://runner/branch_core.gd")
const K_BUILDING := 1

var core: Variant


func _initialize() -> void:
	if OS.get_environment("NB_GIT_SHA") == "":
		OS.set_environment("NB_GIT_SHA", "placements")
	core = Core.new()
	_main.call_deferred()


func _main() -> void:
	var args := OS.get_cmdline_user_args()
	if args.size() != 2:
		printerr("usage: godot --headless --path game -s placements.gd -- REQUEST.json OUT.jsonl")
		quit(2)
		return
	var req: Variant = JSON.parse_string(FileAccess.get_file_as_string(args[0]))
	if not (req is Dictionary):
		printerr("placements: %s is not a JSON object" % args[0])
		quit(2)
		return
	var out := FileAccess.open(args[1], FileAccess.WRITE)
	for job in req.get("jobs", []):
		for line in await _job(job):
			out.store_line(JSON.stringify(line, "", false))
		out.flush()
	out.close()
	quit(0)


func _job(job: Dictionary) -> Array:
	var path := str(job.get("match", ""))
	var src: Dictionary = core.load_source(path)
	if src.has("error"):
		return [{"match": path, "error": src.error}]
	var r: Variant = core._new_runner(src)
	if r is String:
		return [{"match": path, "error": r}]
	if not r.sim.v2:
		return [{"match": path, "error": "not a ruleset v2 match"}]
	var by_tick := {}
	for d in job.get("decisions", []):
		var t := int(d[0])
		if not by_tick.has(t):
			by_tick[t] = []
		if not by_tick[t].has(int(d[1])):
			by_tick[t].append(int(d[1]))
	var ticks: Array = by_tick.keys()
	ticks.sort()
	var lines: Array = []
	var verified := 0
	for t in ticks:
		var res: Dictionary = await r.advance_to(t, src.checkpoints)
		if not res.ok:
			return [{"match": path, "error": res.error}]
		verified += res.verified.size()
		for p in by_tick[t]:
			var line := _masks(r.sim, p, path, src.match_id)
			line["checkpoints_verified"] = verified
			lines.append(line)
	return lines


func _masks(sim: Variant, p: int, path: String, match_id: String) -> Dictionary:
	var w: int = sim.W
	var h: int = sim.H
	var types := {}
	var masks := {}
	for bt in sim._can_build_v2(p):
		var bd: Dictionary = sim.bdata[bt]
		var cls := "%dx%d" % [int(bd["w"]), int(bd["h"])]
		if int(bd.get("anchor_radius", 0)) > 0:
			cls += ":" + String(bt)
		types[bt] = cls
		if masks.has(cls):
			continue
		var bits := PackedByteArray()
		bits.resize((w * h + 7) / 8)
		for ty in h:
			for tx in w:
				if sim.placement_error(p, bt, tx, ty) == "":
					var k := ty * w + tx
					bits[k >> 3] |= 1 << (k & 7)
		masks[cls] = Marshalls.raw_to_base64(bits)
	var ids: Array = []
	for e in sim._order:
		if e.alive and e.owner == p and e.kind == K_BUILDING:
			ids.append(e.id)
	ids.sort()
	return {"match": path, "match_id": match_id, "tick": int(sim.tick), "player": p, "w": w, "h": h, "types": types,
		"masks": masks, "check": {"brass": int(sim.players[p].brass), "buildings": ids}}
