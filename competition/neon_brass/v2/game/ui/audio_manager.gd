class_name AudioManager
extends Node
## Global audio: Music / SFX / Ambience buses, playlists (menu/battle/victory/defeat),
## spec §4 event -> sfx mapping, UI sounds. Assets come from art_manifest.json
## ("music", "sfx", "ambience" sections); a missing asset is a silent no-op.
## Self-installing singleton (no project.godot autoload needed): call
## AudioManager.install(root) once, then use the static helpers anywhere.

const BUSES := ["Music", "SFX", "Ambience"]
const POOL := 16
## Short aliases -> manifest ids ("%s" = faction of the local player)
const ALIAS := {
	"ui.click": "sfx.ui.click", "ui.error": "sfx.ui.error", "ui.hover": "sfx.ui.hover",
	"ui.open": "sfx.ui.open", "ui.close": "sfx.ui.close", "ui.confirm": "sfx.ui.confirm", "ui.select": "sfx.ui.select",
	"ack.select": "voice.%s.select", "ack.move": "voice.%s.move", "ack.attack": "voice.%s.attack",
	"ack.under_attack": "voice.%s.under_attack", "announce.victory": "voice.announcer.victory",
	"announce.defeat": "voice.announcer.defeat", "announce.draw": "voice.announcer.draw",
}

## Faction of the local player, for voice lines.
static var faction := "hackers"

static var _inst: AudioManager
## install() adds the node deferred, so calls made during startup (menu / --play in the same
## frame) are remembered and applied in _ready instead of being dropped.
static var _pending_music := ""
static var _pending_amb: Array = []

const MAX_PER_ID := 4        # same sound playing at once
const MAX_NEW_PER_FRAME := 6 # new one-shots started per frame

var _music_a: AudioStreamPlayer
var _music_b: AudioStreamPlayer
var _playlist: Array = []
var _playlist_name := ""
var _track := 0
var _pool: Array[AudioStreamPlayer] = []
var _amb: Dictionary = {}
var _last_play: Dictionary = {}
var _rng := RandomNumberGenerator.new()
## Diagnostics (dev/playtest): plays per id, ids that resolved to no file, and the loudest
## output level seen per bus (real mixer peaks, so "it played" means audio left the mixer).
var stats := {"played": {}, "missing": {}, "throttled": 0, "peak_db": {}, "frames_audible": {}}
var meter := false
var _duck := 0.0

static func install(root: Node) -> void:
	if _inst and is_instance_valid(_inst):
		return
	_inst = AudioManager.new()
	_inst.name = "AudioManager"
	root.add_child.call_deferred(_inst)

static func is_live() -> bool:
	return _inst != null and is_instance_valid(_inst) and _inst.is_inside_tree()

## Dev: start sampling bus output levels every frame.
static func start_meter() -> void:
	if is_live():
		_inst.meter = true

## Dev: {played: {id: n}, missing: {id: n}, throttled, peak_db: {bus: dB}, frames_audible: {bus: n}}
static func report() -> Dictionary:
	return _inst.stats.duplicate(true) if is_live() else {}

## Briefly lower the music under a big moment (HQ alarm, big explosion).
static func duck(amount_db: float = 8.0, secs: float = 1.2) -> void:
	if is_live():
		_inst._duck = maxf(_inst._duck, secs)
		_inst._duck_db = amount_db

var _duck_db := 8.0
var _fading := false
var _frame := -1
var _last_ack := -100000
var _new_this_frame := 0

func _process(delta: float) -> void:
	if _duck > 0.0:
		_duck = maxf(0.0, _duck - delta)
	var mi := AudioServer.get_bus_index("Music")
	if mi >= 0:
		# Music bus volume is the user's setting; ducking rides on the players instead
		var target := -_duck_db if _duck > 0.0 else 0.0
		for mp in [_music_a, _music_b]:
			if mp.playing and not _fading:
				mp.volume_db = move_toward(mp.volume_db, target, delta * 30.0)
	if meter:
		for b in ["Master"] + BUSES:
			var i := AudioServer.get_bus_index(b)
			if i < 0:
				continue
			var pk := maxf(AudioServer.get_bus_peak_volume_left_db(i, 0), AudioServer.get_bus_peak_volume_right_db(i, 0))
			stats.peak_db[b] = maxf(float(stats.peak_db.get(b, -200.0)), pk)
			if pk > -60.0:
				stats.frames_audible[b] = int(stats.frames_audible.get(b, 0)) + 1

func _ready() -> void:
	for b in BUSES:
		if AudioServer.get_bus_index(b) == -1:
			AudioServer.add_bus()
			var i := AudioServer.bus_count - 1
			AudioServer.set_bus_name(i, b)
			AudioServer.set_bus_send(i, "Master")
	_music_a = _player("Music")
	_music_b = _player("Music")
	_music_a.finished.connect(_next_track)
	_music_b.finished.connect(_next_track)
	for i in POOL:
		_pool.append(_player("SFX"))
	set_volume("Music", 0.6)
	set_volume("Ambience", 0.2)   # city bed only (#33); sits well under the music
	set_volume("SFX", 0.75)
	# brick-wall limiter on Master: dense fights at 8x stack dozens of one-shots
	var mi := AudioServer.get_bus_index("Master")
	var has_lim := false
	for k in AudioServer.get_bus_effect_count(mi):
		if AudioServer.get_bus_effect(mi, k) is AudioEffectHardLimiter:
			has_lim = true
	if not has_lim:
		var lim := AudioEffectHardLimiter.new()
		lim.ceiling_db = -1.0
		lim.pre_gain_db = 0.0
		AudioServer.add_bus_effect(mi, lim)
	# saved volumes: Settings.apply() at startup ran before these buses existed
	Settings.apply()
	if _pending_music != "":
		_play_list(_pending_music)
	if not _pending_amb.is_empty():
		_set_ambience(_pending_amb)

func _player(bus: String) -> AudioStreamPlayer:
	var p := AudioStreamPlayer.new()
	p.bus = bus
	add_child(p)
	return p

static func _load_stream(path: String) -> AudioStream:
	var r = load(path)
	return r as AudioStream

# ------------------------------------------------------------------ static API
static func music(playlist: String) -> void:
	if is_live():
		_inst._play_list(playlist)
	else:
		_pending_music = playlist

static func stop_music() -> void:
	if is_live():
		_inst._music_a.stop()
		_inst._music_b.stop()
		_inst._playlist_name = ""

static func sfx(id: String, volume_db: float = 0.0, pitch_var: float = 0.08) -> void:
	if is_live():
		var full: String = ALIAS.get(id, id)
		if "%s" in full:
			full = full % faction
		if id.begins_with("ack."):
			# unit acknowledgements: at most one every 0.9 s (clicking around shouldn't chatter)
			var now := Time.get_ticks_msec()
			if now - _inst._last_ack < 900:
				return
			_inst._last_ack = now
		_inst._play_sfx(full, volume_db, pitch_var)

static func ui(id: String) -> void:
	sfx(id, -4.0, 0.0)

static func ambience(ids: Array) -> void:
	if is_live():
		_inst._set_ambience(ids)
	else:
		_pending_amb = ids.duplicate()

static func set_volume(bus: String, linear: float) -> void:
	var i := AudioServer.get_bus_index(bus)
	if i >= 0:
		AudioServer.set_bus_volume_db(i, linear_to_db(maxf(linear, 0.0001)))
		AudioServer.set_bus_mute(i, linear <= 0.001)

static func get_volume(bus: String) -> float:
	var i := AudioServer.get_bus_index(bus)
	return db_to_linear(AudioServer.get_bus_volume_db(i)) if i >= 0 else 1.0

## Map §4 sim events to sounds; quieter with distance from the camera focus.
## factions: per-player faction names (for faction-flavoured weapons).
static func on_events(events: Array, listener: Vector2, factions: Array = [], hear_radius: float = 26.0) -> void:
	if not is_live():
		return
	for ev in events:
		var id := event_sfx(ev, factions)
		if id == "":
			continue
		var t := str(ev.get("type", ""))
		var d := listener.distance_to(Vector2(float(ev.get("x", 0)), float(ev.get("y", 0))))
		if d > hear_radius and t != "hq_destroyed" and t != "alert" and not t in MAP_WIDE_V2:
			continue
		if (t == "gather" or t == "deposit") and d > hear_radius * 0.4:
			continue   # constant economy loop; only audible close to the camera
		var vol := -18.0 * clampf(d / hear_radius, 0.0, 1.0)
		if t in ["gather", "deposit", "hit"]:
			vol -= 8.0
		elif t == "shot":
			vol -= 4.0   # the most frequent sound; keep it under deaths and voices
		if t in MAP_WIDE_V2:
			vol = -4.0   # public map events: heard everywhere, not by distance
		_inst._play_sfx(id, vol, 0.1)
		var ends := t == "hq_destroyed" or t == "mast_victory"
		if ends or (id == "sfx.explosion_big" and d < hear_radius * 0.5):
			duck(9.0 if ends else 5.0, 2.5 if ends else 0.8)

## Ruleset v2 events heard at any distance (mast state is public, spec-v2 §6).
const MAP_WIDE_V2 := ["mast_capture", "mast_victory"]

static func event_sfx(ev: Dictionary, factions: Array) -> String:
	var t := str(ev.get("type", ""))
	var ut := str(ev.get("unit_type", ""))
	var owner := int(ev.get("owner", -1))
	var fac: String = factions[owner] if owner >= 0 and owner < factions.size() else "suits"
	match t:
		"shot":
			match ut:
				"tank": return "sfx.emp" if fac == "hackers" else "sfx.cannon"
				"worker": return ""
				"siege": return "sfx.cannon_heavy"   # v2 types below; v1 never fires them
				"antiarmor": return "sfx.bang"
				_: return "sfx.laser" if fac == "hackers" else "sfx.gunfire"
		# sfx.cannon_hit has 3-5 s tails that pile up in the pool; hit_heavy is ~0.4 s
		"hit": return "sfx.hit_heavy" if ut in ["tank", "siege", "antiarmor"] else "sfx.hit_metal"
		"death":
			if ut in ["hq", "barracks", "factory", "tank", "depot", "lab", "turret", "siege"]:
				return "sfx.explosion_big"
			return "sfx.explosion"
		# ruleset v2 (research_done has no world sound: GameScreen toasts it for its owner)
		"jam": return "sfx.emp"
		"sweep": return "sfx.alert"
		"mast_capture": return "sfx.steam_whistle"
		"mast_victory": return "sfx.alarm"
		"build_start": return "sfx.construction"
		"build_done": return "sfx.build_done"
		"train_done": return "sfx.train_done"
		"gather": return "sfx.gather"
		"deposit": return "sfx.deposit"
		"ability": return "sfx.emp"   # sfx.hijack files are 10-30 ms clicks (inaudible)
		"hq_destroyed": return "sfx.alarm"
		"alert": return "sfx.alert_under_attack"
	return ""

# ------------------------------------------------------------------ internals
func _play_list(name: String) -> void:
	if name == _playlist_name:
		return
	_playlist_name = name
	_playlist = Art.paths("music." + name)
	_track = 0
	if _playlist.is_empty():
		_music_a.stop()
		return
	if name != "victory" and name != "defeat":
		_playlist.shuffle()
	_start_track()

func _start_track() -> void:
	if _playlist.is_empty():
		return
	var s := _load_stream(_playlist[_track % _playlist.size()])
	if s == null:
		return
	_music_a.stream = s
	_music_a.volume_db = -30.0
	_music_a.play()
	stats.played["music." + _playlist_name] = int(stats.played.get("music." + _playlist_name, 0)) + 1
	_fading = true
	var tw := create_tween()
	tw.tween_property(_music_a, "volume_db", 0.0, 1.5)
	tw.tween_callback(func(): _fading = false)

func _next_track() -> void:
	if _playlist.is_empty() or not bool(Art.entry("music." + _playlist_name).get("loop", true)):
		return
	_track += 1
	_start_track()

func _play_sfx(id: String, volume_db: float, pitch_var: float) -> void:
	var paths := Art.paths(id)
	if paths.is_empty():
		stats.missing[id] = int(stats.missing.get(id, 0)) + 1
		return
	var now := Time.get_ticks_msec()
	var lp: Array = _last_play.get(id, [])
	lp = lp.filter(func(t): return now - t < 120)
	if lp.size() >= 3:
		stats.throttled += 1
		return
	lp.append(now)
	_last_play[id] = lp
	var frame := Engine.get_process_frames()
	if frame != _frame:
		_frame = frame
		_new_this_frame = 0
	if _new_this_frame >= MAX_NEW_PER_FRAME and not id.begins_with("voice.") and not id.begins_with("sfx.ui"):
		stats.throttled += 1
		return
	var same := 0
	for p in _pool:
		if p.playing and p.get_meta("id", "") == id:
			same += 1
	if same >= MAX_PER_ID:
		stats.throttled += 1
		return
	var s := _load_stream(paths[_rng.randi() % paths.size()])
	if s == null:
		return
	_new_this_frame += 1
	var best: AudioStreamPlayer = null
	for p in _pool:
		if not p.playing:
			best = p
			break
	if best == null:
		best = _pool[_rng.randi() % _pool.size()]
	best.stream = s
	best.set_meta("id", id)
	best.volume_db = volume_db
	best.pitch_scale = 1.0 + _rng.randf_range(-pitch_var, pitch_var)
	best.play()
	stats.played[id] = int(stats.played.get(id, 0)) + 1

func _set_ambience(ids: Array) -> void:
	for k in _amb.keys():
		if not k in ids:
			_amb[k].queue_free()
			_amb.erase(k)
	for id in ids:
		if _amb.has(id):
			continue
		var paths := Art.paths("ambience." + id)
		if paths.is_empty():
			stats.missing["ambience." + id] = int(stats.missing.get("ambience." + id, 0)) + 1
			continue
		var s := _load_stream(paths[_rng.randi() % paths.size()])
		if s == null:
			continue
		var p := _player("Ambience")
		if "loop" in s:
			s.loop = true   # seamless; finished->play below is the fallback for wav/other
		p.stream = s
		p.play()
		p.finished.connect(p.play)
		_amb[id] = p
		stats.played["ambience." + id] = int(stats.played.get("ambience." + id, 0)) + 1
