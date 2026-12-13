extends SceneTree
## DEV: static audio audit. Every sound id the game can ask AudioManager for (aliases for both
## factions, every §4 event mapping, playlists, ambience beds used by the menu and match) must
## resolve through art_manifest.json to files that load as AudioStream. Also reports length
## and the manifest loop flag per id.
##   godot --headless --path game -s res://ui/dev/audio_audit.gd
## Prints one JSON line {"audio_audit": "pass"|"fail", ...}; exit 1 on a missing/unloadable id.

const EVENTS := ["shot", "hit", "death", "build_start", "build_done", "train_done", "gather", "deposit", "ability", "hq_destroyed", "alert",
	"jam", "sweep", "mast_capture", "mast_victory", "research_done"]   # last row: ruleset v2
const UNIT_TYPES := ["worker", "infantry", "tank", "hq", "barracks", "factory",
	"antiarmor", "siege", "drone", "depot", "turret", "lab", "sensor"]   # last row: ruleset v2
const PLAYLISTS := ["menu", "battle", "spectate", "victory", "defeat"]
const AMBIENCE := ["city"]   # game_screen + main_menu (rain / neon_buzz beds removed, #33)

func _initialize() -> void:
	var ids := {}
	for alias in AudioManager.ALIAS:
		var full: String = AudioManager.ALIAS[alias]
		for fac in ["hackers", "suits"]:
			ids[full % fac if "%s" in full else full] = "alias " + alias
	for t in EVENTS:
		for ut in UNIT_TYPES:
			for fac in ["hackers", "suits"]:
				var id := AudioManager.event_sfx({"type": t, "unit_type": ut, "owner": 0}, [fac, fac])
				if id != "":
					ids[id] = "event " + t
	for pl in PLAYLISTS:
		ids["music." + pl] = "playlist"
	for a in AMBIENCE:
		ids["ambience." + a] = "ambience"
	var rows := {}
	var bad: Array = []
	for id in ids:
		var paths := Art.paths(id)
		var row := {"use": ids[id], "files": paths.size(), "loop": bool(Art.entry(id).get("loop", false))}
		if paths.is_empty():
			row.error = "no file" if Art.entry(id).is_empty() else "manifest entry but no file on disk"
			bad.append(id)
		else:
			var lens: Array = []
			for p in paths:
				var s = load(p)
				if not (s is AudioStream):
					row.error = "not an AudioStream: " + str(p)
					bad.append(id)
					break
				lens.append(snappedf((s as AudioStream).get_length(), 0.01))
			row.len_s = lens
		rows[id] = row
	var ok := bad.is_empty()
	print(JSON.stringify({"audio_audit": "pass" if ok else "fail", "ids": rows.size(), "bad": bad, "rows": rows}))
	quit(0 if ok else 1)
