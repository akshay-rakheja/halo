class_name ReplayIO
extends RefCounted
# Replay writer + verifier (spec §13).
#
# Replay file: {"v":1, "config":{...}, "actions":[{tick, player, cmd}], "final_hash":int,
#               "final_hash_hex":String, "ticks":n, "checkpoints":{"<tick>": hex}, "map_name":String}
# config carries "ruleset" for v2 (spec-v2 §1), so verify rebuilds a v2 sim; map_name is the map the sim
# resolved (a v2 config may say "pool" or name no map) and is reported back by verify.
# Action semantics: `cmd` was passed to Sim.submit(player, cmd) (apply_tick -1) while
# sim.tick == `tick`, i.e. it is applied by the following step(). Replay re-submits exactly so.
# final_hash is also stored as a hex string because JSON readers (Godot's included) may
# parse 64-bit ints as doubles; verification compares the hex form.
# Thinking sidecar: <replay minus .replay.json>.thinking.jsonl, one {tick, apply_tick, player, thinking}.

const U := preload("res://runner/rutil.gd")
const Factory := preload("res://runner/factory.gd")
const CHECKPOINT_EVERY := 1000

var path: String = ""
var actions: Array = []
var checkpoints: Dictionary = {}
var _think: FileAccess


static func sidecar_path(replay_path: String) -> String:
	if replay_path.ends_with(".replay.json"):
		return replay_path.trim_suffix(".replay.json") + ".thinking.jsonl"
	return replay_path.get_basename() + ".thinking.jsonl"


func open(p: String) -> void:
	path = p
	if p == "":
		return
	U.ensure_dir_for(p)
	_think = FileAccess.open(sidecar_path(p), FileAccess.WRITE)


func record(tick: int, player: int, cmd: Dictionary) -> void:
	actions.append({"tick": tick, "player": player, "cmd": cmd})


func record_thinking(tick: int, apply_tick: int, player: int, thinking: String) -> void:
	if _think != null and thinking != "":
		_think.store_line(JSON.stringify({"tick": tick, "apply_tick": apply_tick, "player": player, "thinking": thinking}, "", false))


func checkpoint(tick: int, h: int) -> void:
	if tick % CHECKPOINT_EVERY == 0:
		checkpoints[str(tick)] = U.hex64(h)


## `extra` is appended to the replay (the runner adds map_name: the map the sim resolved).
func finish(config: Dictionary, final_hash: int, ticks: int, winner: int, extra: Dictionary = {}) -> void:
	if _think != null:
		_think.close()
		_think = null
	if path == "":
		return
	var rep := {
		"v": 1, "config": config, "actions": actions, "final_hash": final_hash,
		"final_hash_hex": U.hex64(final_hash), "ticks": ticks, "winner": winner,
		"checkpoints": checkpoints,
	}
	rep.merge(extra)
	U.write_json(path, rep)


## Rebuild Sim(config), re-apply actions, compare hashes. Returns a JSON-safe result dict:
## {"ok":bool, "expected":hex, "got":hex, "ticks":n, "first_divergence":tick|-1, "winner":w, ...}
static func verify(replay_path: String) -> Dictionary:
	var rp := U.resolve_path(replay_path)
	var rep: Variant = U.read_json(rp)
	if not (rep is Dictionary):
		return {"ok": false, "error": "cannot read replay %s" % rp}
	var config: Dictionary = rep.get("config", {})
	var sim: Variant = Factory.make_sim(config)
	var acts: Array = rep.get("actions", [])
	var ticks := int(rep.get("ticks", 0))
	var cps: Dictionary = rep.get("checkpoints", {})
	var expected := str(rep.get("final_hash_hex", ""))
	if expected == "":
		expected = U.hex64(int(rep.get("final_hash", 0)))
	var i := 0
	var rejected := 0
	var divergence := -1
	var t0 := Time.get_ticks_msec()
	while sim.tick < ticks:
		while i < acts.size() and int(acts[i]["tick"]) <= sim.tick:
			var a: Dictionary = acts[i]
			var r: Dictionary = sim.submit(int(a["player"]), U.canon_cmd(a["cmd"]), -1)
			if not r.get("ok", false):
				rejected += 1
			i += 1
		sim.step()
		var key := str(sim.tick)
		if divergence == -1 and cps.has(key) and cps[key] != U.hex64(sim.state_hash()):
			divergence = sim.tick
	var got := U.hex64(sim.state_hash())
	var res := {
		"ok": got == expected, "expected": expected, "got": got, "ticks": sim.tick,
		"actions": acts.size(), "rejected_on_replay": rejected, "first_divergence": divergence,
		"winner": sim.winner(), "recorded_winner": int(rep.get("winner", -1)),
		"wall_ms": Time.get_ticks_msec() - t0, "replay": rp, "fake_sim": Factory.uses_fake_sim(config),
		"ruleset": U.ruleset_of(config), "map_name": U.sim_map_name(sim),
	}
	if sim.has_method("win_reason"):
		res["end_reason"] = str(sim.win_reason())
	# A "pool" or default map is resolved by the sim; if the pool changed since recording, say so.
	if rep.has("map_name") and str(rep["map_name"]) != res["map_name"]:
		res["recorded_map_name"] = str(rep["map_name"])
	return res
