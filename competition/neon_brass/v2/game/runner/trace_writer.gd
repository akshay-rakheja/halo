class_name TraceWriter
extends RefCounted
# JSONL trace writer (spec §11) with reward shaping.
#
# Decision lines are written when the *next* decision of the same player starts (or at match
# end), because the step reward is the shaping delta over the decision interval [T, T_next).
# Reward (spec §11):
#   step = 0.001*Δbrass_gathered + 0.01*(Δenemy_value_destroyed − Δown_value_lost)/100
#          − 0.0002*cost_ticks
#   terminal = +1 win / −1 loss / 0 draw (added to the player's last decision and to returns).

const U := preload("res://runner/rutil.gd")
const V := 1

const W_BRASS := 0.001
const W_VALUE := 0.01 / 100.0
const W_THINK := -0.0002

var path: String = ""
var match_id: String = ""
var enabled: bool = false
var _f: FileAccess
var _open: Array = [null, null]          # per player: {"rec": Dictionary, "snap": Dictionary}
var returns: Array = [0.0, 0.0]
var lines_written: int = 0
## Match config "trace_lean": decisions that recorded no prompt are written without their observation
## (the scripted opponents of a data league); results, rewards and recorded seats stay whole.
var lean: bool = false


func open(p: String, mid: String) -> bool:
	match_id = mid
	path = p
	if p == "":
		enabled = false
		return true
	U.ensure_dir_for(p)
	_f = FileAccess.open(p, FileAccess.WRITE)
	if _f == null:
		push_error("trace: cannot open %s" % p)
		return false
	enabled = true
	return true


func _write(obj: Dictionary) -> void:
	if not enabled:
		return
	var line := {"v": V, "match_id": match_id}
	line.merge(obj)
	if lean and line.get("type") == "decision":
		var pm: Variant = line.get("prompt_meta")
		if not (pm is Dictionary and pm.has("system_prompt")):
			line.erase("obs")
	_f.store_line(JSON.stringify(line, "", false))
	lines_written += 1


## `extra` is appended after the standard fields (the runner adds ruleset, map_name and, when a seat is
## omniscient, the omniscient flags).
func write_start(config: Dictionary, controllers: Array, git_sha: String, extra: Dictionary = {}) -> void:
	var factions: Array = []
	for p in config.get("players", []):
		factions.append(str(p.get("faction", "")))
	var line := {
		"type": "match_start", "config": config, "seed": int(config.get("seed", 0)),
		"factions": factions, "controllers": controllers, "git_sha": git_sha,
		"map": str(config.get("map", "")), "time_mode": str(config.get("time_mode", "fast")),
		"tick_ms": U.TICK_MS,
	}
	line.merge(extra)
	_write(line)


## Called when player `p` starts a new decision (snapshot taken at that tick). Closes the
## previous decision of `p`, computing its step reward over the interval, then opens `rec`.
func begin_decision(p: int, rec: Dictionary, snap: Dictionary) -> void:
	_close(p, snap, 0.0, false)
	_open[p] = {"rec": rec, "snap": snap}


## Human commands: logged immediately, no shaping (they are not a policy we train on by default).
func write_human(rec: Dictionary) -> void:
	rec["reward"] = {"step": 0.0, "shaping": {}}
	_write(rec)


func _close(p: int, snap: Dictionary, terminal: float, is_final: bool) -> void:
	var o: Variant = _open[p]
	if o == null:
		return
	var rec: Dictionary = o["rec"]
	var s0: Dictionary = o["snap"]
	var d_brass: float = float(snap.get("brass_gathered", 0) - s0.get("brass_gathered", 0))
	var d_destroyed: float = float(snap.get("enemy_value_destroyed", 0) - s0.get("enemy_value_destroyed", 0))
	var d_lost: float = float(snap.get("own_value_lost", 0) - s0.get("own_value_lost", 0))
	var cost: int = int(rec.get("cost_ticks", 0))
	var shaping := {
		"brass": W_BRASS * d_brass,
		"value": W_VALUE * (d_destroyed - d_lost),
		"think": W_THINK * cost,
		"d_brass_gathered": int(d_brass), "d_enemy_value_destroyed": int(d_destroyed),
		"d_own_value_lost": int(d_lost), "interval_ticks": int(snap.get("tick", 0)) - int(s0.get("tick", 0)),
	}
	var step: float = shaping["brass"] + shaping["value"] + shaping["think"]
	var reward := {"step": step, "shaping": shaping}
	if is_final:
		reward["terminal"] = terminal
		reward["final"] = true
	rec["reward"] = reward
	returns[p] += step + (terminal if is_final else 0.0)
	_write(rec)
	_open[p] = null


func write_end(winner: int, ticks: int, stats: Dictionary, wall_ms: int, final_snaps: Array, extra: Dictionary) -> void:
	for p in range(2):
		var term := 0.0
		if winner == p:
			term = 1.0
		elif winner == 1 - p:
			term = -1.0
		if _open[p] != null:
			_close(p, final_snaps[p], term, true)
		else:
			returns[p] += term
	var line := {"type": "match_end", "winner": winner, "ticks": ticks, "stats": stats, "returns": returns, "wall_ms": wall_ms}
	line.merge(extra)
	_write(line)


func close() -> void:
	if _f != null:
		_f.flush()
		_f.close()
		_f = null
