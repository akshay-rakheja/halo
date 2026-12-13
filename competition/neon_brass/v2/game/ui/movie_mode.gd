class_name MovieMode
extends Node
## Video capture driver (spec §7 --movie, §13 replays). Attach to a GameScreen showing a
## replay (or a live spectated match). Timeline, measured in rendered seconds (with Godot's
## --write-movie / --fixed-fps every frame is exactly 1/fps, so the output is deterministic):
##   intro card (match is held) -> gameplay at `speed` for `duration` s (or until the match
##   ends) under the Director camera -> outro card (winner or standings) -> quit.
## Options (from main.gd flags, all optional):
##   cam       follow | overview | x,y[,dist]          (default follow)
##   speed     game speed multiplier                   (default 4)
##   duration  gameplay seconds, 0 = until match end   (default 0)
##   start     auto | finale | <tick>   auto = ~8 s of game time before the first fight;
##             finale = so the match ends ~2.5 s before the clip does (replays)
##   intro / outro   card seconds (0 = none)           (default 3 / 3)
##   title     extra line on the intro card
##   hud       cinematic | full | none                 (default cinematic)

signal finished

var g: GameScreen
var director: Director
var opts := {}
var phase := "intro"
var _t := 0.0
var _play_t := 0.0
var _intro := 3.0
var _outro := 3.0
var _duration := 0.0
var _speed := 4.0
var _layer: CanvasLayer
var _card: Control
var _start_tick := 0
var _linger := 0.0

func setup(game: GameScreen, o: Dictionary) -> void:
	g = game
	opts = o
	if g.sim == null:
		printerr("movie: match/replay failed to start: " + str(g.driver.error if g.driver else "?"))
		get_tree().quit(1)
		return
	_intro = float(o.get("intro", 3.0))
	_outro = float(o.get("outro", 3.0))
	_duration = float(o.get("duration", 0.0))
	_speed = float(o.get("speed", 4.0))
	var hud_mode := str(o.get("hud", "cinematic"))
	if hud_mode != "full":
		g.hud.set_cinematic(true)
	if hud_mode == "none":
		g.hud.visible = false
	g.set_auto_cam(false, false)   # MovieMode runs its own Director
	g.show_cam_label = false
	g.set_process_unhandled_input(false)
	g.set_process_input(false)
	g.world.cam.edge_scroll = false
	g.world.cam.keys_enabled = false
	director = Director.new()
	add_child(director)
	var cam := str(o.get("cam", "follow"))
	if cam in ["follow", "overview"]:
		director.setup(g.world, cam)
	else:
		var p := cam.split(",")
		director.setup(g.world, "fixed")
		director.fixed_focus = Vector2(float(p[0]), float(p[1]) if p.size() > 1 else float(p[0]))
		director.fixed_dist = float(p[2]) if p.size() > 2 else 26.0
	if hud_mode == "none":
		director.free_center = Vector2(800, 450)
		director.free_rect = Rect2(20, 20, 1560, 860)
	g.driver.events.connect(func(evs): director.on_events(evs, int(g.sim.tick)))
	# start point (replays)
	var st := str(o.get("start", "auto" if g.driver.replay_mode else "0"))
	if g.driver.replay_mode:
		if st == "auto":
			var fc := g.driver.first_combat_tick()
			_start_tick = maxi(0, fc - 160) if fc >= 0 else 0
		elif st == "finale":
			# end the clip ~2.5 s after the match does
			var ticks := int(g.driver.replay_info.get("ticks", 0))
			var span := int(((_duration if _duration > 0.0 else 30.0) - 2.5) * _speed * 20.0)
			_start_tick = maxi(0, ticks - span)
		else:
			_start_tick = int(st)
		if _start_tick > 0:
			g.driver.seek(_start_tick)
			g._refresh_view()
	g.driver.set_speed(_speed)
	g.driver.paused = _intro > 0.0
	_layer = CanvasLayer.new()
	_layer.layer = 50
	add_child(_layer)
	if _intro > 0.0:
		_show_card(_intro_card())
	else:
		phase = "play"
	print(JSON.stringify({"movie": {"start_tick": _start_tick, "speed": _speed, "duration": _duration, "cam": cam, "intro": _intro, "outro": _outro}}))

func _process(delta: float) -> void:
	if g == null or g.sim == null:
		return
	_t += delta
	director.update(delta, int(g.sim.tick))
	match phase:
		"intro":
			_fade(_t, _intro)
			if _t >= _intro:
				_clear_card()
				phase = "play"
				g.driver.paused = false
				g.driver.set_speed(_speed)
		"play":
			_play_t += delta
			if g._ended:
				_linger += delta   # let the final explosion play out before the card
				g.hud.hide_end()
			if _linger >= 2.0 or (_duration > 0.0 and _play_t >= _duration):
				if not g._ended:
					g.driver.paused = true
				phase = "outro"
				_t = 0.0
				g.hud.hide_end()
				if _outro > 0.0:
					_show_card(_outro_card())
		"outro":
			g.hud.hide_end()
			_fade(_t, _outro)
			if _t >= _outro:
				phase = "done"
				print(JSON.stringify({"movie_done": {"end_tick": int(g.sim.tick), "winner": int(g.sim.winner()), "seconds": _intro + _play_t + _outro}}))
				finished.emit()
				get_tree().quit()

# ------------------------------------------------------------------ cards
func _fade(t: float, total: float) -> void:
	if _card == null:
		return
	var a := clampf(t / 0.45, 0.0, 1.0) * clampf((total - t) / 0.5, 0.0, 1.0)
	_card.modulate.a = a

func _clear_card() -> void:
	if _card:
		_card.queue_free()
		_card = null

func _show_card(c: Control) -> void:
	_clear_card()
	_card = c
	_card.modulate.a = 0.0
	_layer.add_child(_card)

func _backdrop() -> Control:
	var root := Control.new()
	root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	var bg := ColorRect.new()
	bg.color = Color(0.015, 0.015, 0.04, 0.84)
	bg.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	root.add_child(bg)
	for y in [300.0, 610.0]:
		var line := ColorRect.new()
		line.color = Color(Art.MAGENTA.r, Art.MAGENTA.g, Art.MAGENTA.b, 0.7) if y < 400 else Color(Art.CYAN.r, Art.CYAN.g, Art.CYAN.b, 0.7)
		line.position = Vector2(260, y)
		line.size = Vector2(1080, 2)
		root.add_child(line)
	return root

func _centered(parent: Control) -> VBoxContainer:
	var v := VBoxContainer.new()
	v.position = Vector2(0, 0)
	v.size = Vector2(1600, 900)
	v.alignment = BoxContainer.ALIGNMENT_CENTER
	v.add_theme_constant_override("separation", 14)
	parent.add_child(v)
	return v

func _lab(t: String, size: int, col: Color, neon := false) -> Label:
	var l := UiTheme.neon_label(t, size, col) if neon else UiTheme.label(t, size, col)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	return l

func _ctl_desc(p: int) -> String:
	var players: Array = g.config.get("players", [])
	var c: Dictionary = players[p].get("controller", {}) if p < players.size() else {}
	var t := str(c.get("type", "scripted"))
	match t:
		"scripted": return "scripted bot · %s" % str(c.get("level", "normal"))
		"llm": return "%s · %s" % [str(c.get("model", "local LLM")), str(c.get("backend", ""))]
		"remote_api": return "%s (API)" % str(c.get("model", "remote"))
		"human": return "human"
	return t

func _intro_card() -> Control:
	var root := _backdrop()
	var v := _centered(root)
	v.add_child(_lab("NEON BRASS", 76, Art.MAGENTA, true))
	v.add_child(_lab("HACKERS  vs  CORPORATE SUITS", 20, Art.TEXT_DIM))
	var gap := Control.new()
	gap.custom_minimum_size = Vector2(0, 40)
	v.add_child(gap)
	var row := HBoxContainer.new()
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.add_theme_constant_override("separation", 60)
	v.add_child(row)
	for p in 2:
		var col := VBoxContainer.new()
		col.custom_minimum_size = Vector2(420, 0)
		col.add_child(_lab("P%d  %s" % [p + 1, str(g.factions[p]).to_upper()], 34, Art.team_color(p), true))
		col.add_child(_lab(_ctl_desc(p), 17, Art.TEXT))
		row.add_child(col)
		if p == 0:
			row.add_child(_lab("VS", 40, Art.AMBER, true))
	var gap2 := Control.new()
	gap2.custom_minimum_size = Vector2(0, 40)
	v.add_child(gap2)
	var map_name := str(g.world.map.get("name", "map")).replace("_", " ").capitalize()
	var src := "replay" if g.driver.replay_mode else "live"
	var foot := "%s  ·  seed %d  ·  %s  ·  %sx speed" % [map_name, int(g.config.get("seed", 0)), src, Hud._fmt_speed(_speed).trim_suffix("x")]
	if _start_tick > 0:
		foot += "  ·  from %s" % g._clock(_start_tick)
	v.add_child(_lab(foot, 15, Art.TEXT_DIM))
	if str(opts.get("title", "")) != "":
		v.add_child(_lab(str(opts.title), 22, Art.CYAN))
	return root

func _outro_card() -> Control:
	var root := _backdrop()
	var v := _centered(root)
	var w := int(g.sim.winner())
	if g._ended and (w == 0 or w == 1):
		v.add_child(_lab("P%d %s WINS" % [w + 1, str(g.factions[w]).to_upper()], 64, Art.team_color(w), true))
	elif g._ended:
		v.add_child(_lab("DRAW", 64, Art.AMBER, true))
	else:
		v.add_child(_lab("STANDINGS  @  %s" % g._clock(int(g.sim.tick)), 48, Art.AMBER, true))
	var stats: Dictionary = g.sim.stats()
	var gap := Control.new()
	gap.custom_minimum_size = Vector2(0, 24)
	v.add_child(gap)
	for p in 2:
		var s: Dictionary = stats.get(str(p), stats.get(p, {}))
		var o: Dictionary = g.driver.obs_cache[p]
		v.add_child(_lab("P%d %s  —  brass %d  ·  units built %d  ·  kills %d  ·  lost %d  ·  HQ %d hp" % [p + 1, str(g.factions[p]).capitalize(),
			int(s.get("resources_gathered", 0)), int(s.get("units_built", 0)), int(s.get("kills", 0)), int(s.get("units_lost", 0)),
			int(s.get("hq_hp", o.get("own", {}).get("hq", {}).get("hp", 0)))], 19, Art.team_color(p)))
	var gap2 := Control.new()
	gap2.custom_minimum_size = Vector2(0, 30)
	v.add_child(gap2)
	v.add_child(_lab("NEON BRASS  ·  match length %s" % g._clock(int(g.sim.tick)), 15, Art.TEXT_DIM))
	return root
