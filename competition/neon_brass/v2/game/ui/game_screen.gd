class_name GameScreen
extends Node
## One rendered match: Sim + MatchDriver + WorldView + Hud + RTS input.
## Every human action becomes exactly one §5 tool command via MatchDriver.submit_human.

signal exit_requested(to_menu: bool)
signal rematch_requested(config: Dictionary)

const SPEEDS := [0.25, 0.5, 1.0, 2.0, 4.0, 8.0, 16.0]
const ERR_TEXT := {
	"cant_afford": "Not enough brass", "pop_cap": "Population cap reached", "bad_placement": "Can't build there",
	"requires_building": "Requires a barracks", "queue_full": "Queue is full", "no_ability": "No ability",
	"on_cooldown": "Ability on cooldown", "not_visible": "Target not visible", "dead": "Unit is gone",
	"not_owner": "Not yours", "no_such_entity": "Target gone", "bad_args": "Invalid order", "bad_tool": "Unknown order",
	"requires_tech": "Requires research", "limit_reached": "Limit reached",   # ruleset v2 codes
}

var config: Dictionary
var sim: Object
var driver: MatchDriver
var world: WorldView
var hud: Hud
var local_player := 0          # -1 = spectate
var spectate := false
var vision := -1               # spectate: -1 all, 0, 1
## Player orders (docs/orders.md): coached seats. With one, spectate vision is locked to its fog so the coach
## cannot pass on what the model cannot see; with two on one screen, F2 cycles P1/P2 only (never "all").
var coached: Array = []
var factions: Array = ["hackers", "suits"]
var selection: Array = []
var groups: Dictionary = {}
var mode := ""                 # "" | attack_move | build | rally | hijack
var build_type := ""

var _view_tick := -1
var _hud_t := 0.0
var _drag_start := Vector2.ZERO
var _mouse_down := false
var _dragging := false
var _last_click := 0
var _last_click_id := -1
var _rally_set := {}            # building id -> true once the human set a rally (don't override)
var _last_group := {"slot": -1, "t": 0}
var _last_alert_pos: Variant = null
var _cmd_sig := ""
var _ended := false
## Spectate: auto-follow action camera (Director); C toggles, manual panning switches to free.
var director: Director
## #33 item 5: per-player goal chips, economy/intent overlay, match-start objective card.
var goal_strip: GoalStrip
var intent: IntentOverlay
var auto_cam := false
var show_cam_label := true     # MovieMode turns it off (it runs its own camera)
## Hotseat (#20): both players human on one screen. F4 passes the seat: the match pauses
## behind an opaque handover screen, then view, fog, selection, groups and camera switch.
var hotseat := false
var _seat_cam := {}            # player -> [cam position, target dist]
var _seat_groups := {}         # player -> control groups
var _handover: CanvasLayer
var _handover_was_paused := false

func start(p_config: Dictionary, run_args: PackedStringArray = PackedStringArray(["--ui"])) -> void:
	driver = MatchDriver.new()
	add_child(driver)
	if not driver.start(p_config, run_args):
		_fail(driver.error)
		return
	_begin()

## Rendered replay playback (spec §13): spectate UI, thinking from the sidecar.
func start_replay(path: String) -> void:
	driver = MatchDriver.new()
	add_child(driver)
	if not driver.start_replay(path):
		_fail(driver.error)
		return
	_begin()
	hud.set_engine_note("REPLAY · " + path.get_file())

## Setup failed (bad config, missing replay): tell the user, then return to the menu.
func _fail(msg: String) -> void:
	var layer := CanvasLayer.new()
	add_child(layer)
	var p := UiTheme.panel(Color(1, 0.3, 0.3))
	var pc := PanelContainer.new()
	pc.add_theme_stylebox_override("panel", p)
	pc.set_anchors_preset(Control.PRESET_CENTER)
	pc.position = Vector2(500, 380)
	pc.custom_minimum_size = Vector2(600, 0)
	layer.add_child(pc)
	var v := VBoxContainer.new()
	pc.add_child(v)
	v.add_child(UiTheme.neon_label("CAN'T START MATCH", UiTheme.FS_HEADING, Color(1, 0.35, 0.35)))
	var l := UiTheme.label(msg, UiTheme.FS_BODY, Art.TEXT)
	l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	v.add_child(l)
	v.add_child(UiTheme.button("Main menu", func(): exit_requested.emit(true)))

func _begin() -> void:
	config = driver.config
	sim = driver.sim
	# ruleset first: WorldView, Hud and GameData lookups below depend on it (a v1 match after a
	# v2 one switches back). The sim's own value wins over the config when it has one.
	var rs: Variant = sim.get("ruleset") if sim != null and "ruleset" in sim else null
	GameData.set_ruleset(str(rs) if rs is String and rs != "" else str(config.get("ruleset", "v1")))
	var players: Array = config.get("players", [])
	factions = []
	local_player = -1
	for p in 2:
		var pc: Dictionary = players[p] if p < players.size() else {}
		factions.append(str(pc.get("faction", "hackers" if p == 0 else "suits")))
		if local_player == -1 and driver.is_human(p):
			local_player = p
	spectate = local_player == -1
	hotseat = not spectate and driver.is_human(0) and driver.is_human(1)
	var map := SimFactory.load_map(config, sim)
	world = WorldView.new()
	add_child(world)
	world.setup(map, factions, local_player, not spectate)
	hud = Hud.new()
	add_child(hud)
	hud.build(world, spectate)
	hud.action.connect(_on_hud_action)
	intent = IntentOverlay.new()
	hud.root.add_child(intent)
	hud.root.move_child(intent, hud.overlay.get_index() + 1)
	intent.setup(world, self)
	goal_strip = GoalStrip.new()
	hud.root.add_child(goal_strip)
	hud.root.move_child(goal_strip, intent.get_index() + 1)
	hud.minimap.jump.connect(_minimap_jump)
	hud.minimap.right_clicked.connect(func(t): _right_click_tile(t))
	world.cam.moved.connect(_on_manual_cam)
	world.cam.zoomed.connect(_on_user_zoom)
	world.cam.key_block = func(): return _has_own_units_selected()
	driver.events.connect(_on_events)
	driver.decision.connect(func(p, r): hud.thinking.push(p, r))
	driver.thinking_started.connect(func(p, t): hud.thinking.begin(p, t))
	driver.thinking_partial.connect(func(p, text): hud.thinking.partial(p, text))
	driver.human_result.connect(_on_human_result)
	driver.game_over.connect(_on_game_over)
	coached = []
	for p in 2:
		if driver.replay_mode or not driver.is_human(p):
			var cc: Dictionary = players[p].get("controller", {}) if p < players.size() else {}
			var sub := str(cc.get("type", "scripted"))
			if cc.has("model"):
				sub += " · " + str(cc.model)
			elif cc.has("level"):
				sub += " · " + str(cc.level)
			var om := driver.orders_mode(p)
			if driver.replay_mode:
				om = AiOrders.mode_of(cc)
			if om != "benchmark":
				sub += " · " + om
			if om == "coached" and not driver.replay_mode:
				coached.append(p)
			# A replay shows the recorded strategy but takes no orders ("strategy" card: no order box).
			hud.thinking.add_player(p, "P%d %s" % [p + 1, factions[p].capitalize()], sub, {"mode": "strategy" if driver.replay_mode and om == "coached" else om,
				"ruleset": GameData.ruleset, "strategy": AiOrders.strategy_text(cc.get("strategy", ""), factions[p], GameData.ruleset)})
	hud.thinking.order.connect(func(p: int, text: String) -> void:
		var r := driver.submit_order(p, text)
		hud.thinking.order_result(p, text, r)
		if bool(r.get("ok", false)):
			AudioManager.ui("ui.click"))
	if hud.thinking.cards.is_empty():
		hud.toggle_thinking()
	if spectate and not coached.is_empty():
		_set_vision(coached[0])
	var starts: Array = map.get("starts", [])
	var focus_p := local_player if local_player >= 0 else 0
	if focus_p < starts.size():
		# own base, centred in the part of the screen the HUD leaves free
		world.cam.dist = 21.0
		world.cam._target_dist = 21.0
		var hq := Vector2(float(starts[focus_p].x), float(starts[focus_p].y))
		look_at_tile(hq, false)
	if spectate:
		director = Director.new()
		add_child(director)
		director.setup(world, "follow")
		director.free_center = Vector2(590, 350)
		director.free_rect = Rect2(20, 50, 1150, 600)
		driver.events.connect(func(evs): director.on_events(evs, int(sim.tick)))
		set_auto_cam(true, false)
	hud.set_engine_note("")
	if local_player >= 0:
		AudioManager.faction = factions[local_player]
	_refresh_view()
	_update_selection_hud()
	AudioManager.music("spectate" if spectate else "battle")
	AudioManager.ambience(["city"])   # rain + neon_buzz beds removed (#33): too loud, masked gameplay sfx
	if not driver.replay_mode:
		var card := ObjectiveCard.new()
		hud.root.add_child(card)
		card.setup(hud, spectate)
	if not spectate:
		for p in ([0, 1] if hotseat else [local_player]):
			_start_economy(p)
	if hotseat:
		hud.alert("Hotseat: P1 starts. F4 passes the seat to the other player.", Art.CYAN, 5.0)

## Human player: starting workers go to the nearest brass and the HQ rallies new workers
## there too (two ordinary §5 commands, so they are traced and replayed like any click).
func _start_economy(p: int) -> void:
	# from the player's own view (in hotseat the other seat's base is under fog here)
	var ents: Array = sim.view(p).get("entities", [])
	var hq := {}
	var workers: Array = []
	for e in ents:
		if int(e.get("owner", -1)) == p and str(e.get("type", "")) == "hq":
			hq = e
		elif int(e.get("owner", -1)) == p and str(e.get("type", "")) == "worker":
			workers.append(int(e.id))
	if hq.is_empty():
		return
	var hp := Vector2(float(hq.x), float(hq.y))
	var node := {}
	var bd := 1e9
	for e in ents:
		if str(e.get("kind", "")) == "resource" and Vector2(float(e.x), float(e.y)).distance_to(hp) < bd:
			bd = Vector2(float(e.x), float(e.y)).distance_to(hp)
			node = e
	if node.is_empty():
		return
	if not workers.is_empty():
		driver.submit_human(p, {"tool": "gather", "units": workers, "node": int(node.id)})
	driver.submit_human(p, {"tool": "set_rally", "building": int(hq.id), "x": snappedf(float(node.x), 0.1), "y": snappedf(float(node.y), 0.1), "node": int(node.id)})

# ------------------------------------------------------------------ frame
func _process(delta: float) -> void:
	if sim == null:
		return
	if int(sim.tick) != _view_tick:
		var pt := Perf.t0()
		_refresh_view()
		Perf.add("view_sync", pt)
	world.alpha = driver.alpha if not driver.paused else 1.0
	hud.overlay.selection = selection
	hud.overlay.show_all_bars = Input.is_key_pressed(KEY_ALT)
	hud.overlay.mode_hint = _mode_hint()
	hud.set_clock(int(sim.tick), driver.speed, driver.paused)
	if auto_cam and director:
		director.update(delta, int(sim.tick))
	var ph := Perf.t0()
	_hud_t += delta
	if _hud_t > 0.2:
		_hud_t = 0.0
		_update_resources()
		_update_selection_hud()
	_update_hover()
	Perf.add("hud_input", ph)
	if hud.debug_visible():
		hud.set_debug("fps %d · tick %d · entities %d · speed %s · %s" % [Engine.get_frames_per_second(), int(sim.tick), world.visuals.size(), Hud._fmt_speed(driver.speed),
			"replay" if driver.replay_mode else "runner"])

func _exit_tree() -> void:
	UiTheme.set_cursor("ui.cursor.default")

func _refresh_view() -> void:
	_view_tick = int(sim.tick)
	var who := local_player if not spectate else vision
	var pv := Perf.t0()
	var vw: Dictionary = sim.view(who)
	Perf.add("sim_view", pv)
	world.sync(vw)
	# drop dead / no-longer-visible ids from selection
	var keep: Array = []
	for id in selection:
		if world.visuals.has(id) and not world.visuals[id].last_known:
			keep.append(id)
	if keep.size() != selection.size():
		selection = keep
		world.set_selected(selection)
		_cmd_sig = ""

func _on_events(evs: Array) -> void:
	var pt := Perf.t0()
	world.play_events(evs, driver.speed)
	Perf.add("events_vfx", pt)
	pt = Perf.t0()
	AudioManager.on_events(_audible(evs) if GameData.is_v2() else evs, world.cam.focus_tile(), factions)
	Perf.add("events_audio", pt)
	if GameData.is_v2():
		_on_events_v2(evs)
	for ev in evs:
		var owner := int(ev.get("owner", -1))
		var pos := Vector2(float(ev.get("x", 0)), float(ev.get("y", 0)))
		match str(ev.type):
			"alert":
				if owner == local_player or spectate:
					if not spectate and hud.alert_is_new("Under attack!"):
						AudioManager.sfx("ack.under_attack", -2.0, 0.0)
					hud.alert(("P%d " % (owner + 1) if spectate else "") + "Under attack!", Color(1, 0.3, 0.3))
					hud.minimap.ping(pos, Color(1, 0.3, 0.3))
					_last_alert_pos = pos
			"build_done":
				if owner == local_player:
					hud.alert("%s complete" % GameData.display_name(str(ev.get("unit_type", "")), factions[owner]), Art.LIME, 2.0)
					hud.minimap.ping(pos, Art.LIME)
				if owner == local_player or (hotseat and owner >= 0):
					_default_rally(int(ev.get("to", -1)), str(ev.get("unit_type", "")), pos, owner)
			"train_done":
				pass
			"death":
				if owner == local_player and str(ev.get("unit_type", "")) in ["hq", "barracks", "factory", "depot", "lab", "turret"]:
					hud.alert("%s destroyed!" % GameData.display_name(str(ev.unit_type), factions[owner]), Color(1, 0.3, 0.3))
			"ability":
				if str(ev.get("unit_type", "hijack")) != "hijack":
					continue   # v2 jam / sweep: _on_events_v2
				if owner == local_player:
					hud.alert("Worker hijacked!", Art.LIME, 2.0)
				elif not spectate:
					hud.alert("A worker was hijacked!", Color(1, 0.3, 0.3))
					hud.minimap.ping(pos, Color(1, 0.3, 0.3))

func _on_human_result(cmd: Dictionary, r: Dictionary) -> void:
	if not bool(r.get("ok", true)):
		var e := str(r.get("error", ""))
		var txt: String = ERR_TEXT.get(e, e)
		if GameData.is_v2() and str(r.get("detail", "")) != "":
			txt = "%s: %s" % [txt, str(r.detail)]   # v2 rejections say why and what would fix it
		hud.alert(txt, Color(1, 0.35, 0.35), 2.6 if GameData.is_v2() else 1.8)
		AudioManager.ui("ui.error")

func _on_game_over(w: int) -> void:
	if _ended:
		return
	_ended = true
	var stats: Dictionary = sim.stats()
	var lines: Array = []
	for p in 2:
		var s: Dictionary = stats.get(str(p), stats.get(p, {}))
		lines.append("P%d %s — gathered %d · built %d · lost %d · kills %d" % [p + 1, factions[p].capitalize(), int(s.get("resources_gathered", 0)), int(s.get("units_built", 0)), int(s.get("units_lost", 0)), int(s.get("kills", 0))])
	lines.append("Match length %s (%d ticks)" % [_clock(int(sim.tick)), int(sim.tick)])
	if GameData.is_v2() and sim.has_method("win_reason"):
		var why := {"hq": "HQ destroyed", "elimination": "Elimination", "mast": "Mast victory: held most Neon Masts for %s" % _clock(int(GameData.mast_rules().get("victory_ticks", 3600))),
			"tick_cap": "Time limit reached"}
		var wr := str(sim.win_reason())
		if why.has(wr):
			lines.append(why[wr])
	var title := "DRAW"
	var col := Art.AMBER
	if w == 0 or w == 1:
		if spectate or hotseat:
			title = "P%d %s WINS" % [w + 1, factions[w].to_upper()]
			col = Art.team_color(w)
		elif w == local_player:
			title = "VICTORY"
			col = Art.LIME
		else:
			title = "DEFEAT"
			col = Color(1, 0.25, 0.3)
	AudioManager.music("victory" if (w == local_player or spectate or hotseat) else "defeat")
	AudioManager.duck(10.0, 3.0)
	if not spectate and not hotseat:
		AudioManager.sfx("announce.victory" if w == local_player else ("announce.draw" if w != 0 and w != 1 else "announce.defeat"), 0.0, 0.0)
	hud.show_end(title, col, lines)

func _clock(t: int) -> String:
	var s := t / 20
	return "%02d:%02d" % [s / 60, s % 60]

# ------------------------------------------------------------------ HUD text
func _update_resources() -> void:
	var parts: PackedStringArray = []
	var who: Array = [local_player] if not spectate else [0, 1]
	for p in who:
		var o: Dictionary = driver.obs_cache[p]
		var r: Dictionary = o.get("resources", {})
		var c := Art.team_color(p).to_html(false)
		var line := "[color=#%s]P%d %s[/color]  [color=#ffc25a]◆ %d[/color] brass   [color=#9fe8ff]● %d/%d[/color]" % [c, p + 1, factions[p].capitalize(), int(r.get("brass", 0)), int(r.get("pop", 0)), int(r.get("pop_cap", 40))]
		if GameData.is_v2():   # v2: the cap grows with depots up to pop_max
			line += " [color=#8c96b8](max %d)[/color]" % int(r.get("pop_max", GameData.rules().get("pop_max", 60)))
		parts.append(line)
	hud.set_resources_text("      ".join(parts))
	goal_strip.refresh(self)
	if spectate:
		hud.set_vision_text(("" if not show_cam_label else ("cam: follow [C]   " if auto_cam else "cam: free [C]   ")) + "vision: " + ("all" if vision < 0 else "P%d" % (vision + 1)) + (" (coach) · Enter: order" if coached.size() == 1 else " [F2] · Enter: order" if coached.size() == 2 else " [F2]"))

## Spectate vision: -1 = all, 0 / 1 = that player's fog.
func _set_vision(v: int) -> void:
	vision = v
	world.local_player = vision
	world.set_fog_enabled(vision >= 0)
	world.fog_enabled = vision >= 0
	hud.overlay.local_player = vision
	_refresh_view()


func _own_building_obs(id: int) -> Dictionary:
	if local_player < 0 and not spectate:
		return {}
	for p in ([local_player] if not spectate else [0, 1]):
		var own: Dictionary = driver.obs_cache[p].get("own", {})
		for b in own.get("buildings", []):
			if int(b.id) == id:
				return b
		var hq: Dictionary = own.get("hq", {})
		if not hq.is_empty() and int(hq.get("id", -1)) == id:
			return hq
	return {}

func _update_selection_hud() -> void:
	var info := {}
	if selection.size() == 1 and world.visuals.has(selection[0]):
		var v: EntityVisual = world.visuals[selection[0]]
		var d := v.data
		var fac: String = factions[v.owner_id] if v.owner_id >= 0 else ""
		info.title = GameData.display_name(v.type, fac) if v.kind != "resource" else "Brass Node"
		info.subtitle = ("P%d %s" % [v.owner_id + 1, fac.capitalize()]) if v.owner_id >= 0 else "neutral"
		info.color = Art.team_color(v.owner_id)
		var lines: Array = []
		if v.kind == "resource":
			lines.append("Brass remaining: %d" % int(d.get("amount", 0)))
		elif v.kind == "mast":   # v2 Neon Mast: no hp, it can't be attacked
			info.color = v.mast_color()
			lines.append_array(_mast_lines(v))
		else:
			info.hp = int(d.get("hp", 0))
			info.max_hp = int(d.get("max_hp", 1))
			var dsc := intent.describe(v)
			if str(dsc.text) != "":
				lines.append(dsc)
			if float(d.get("progress", 1.0)) < 1.0:
				lines.append("Under construction: %d%%" % int(float(d.progress) * 100))
		var bl := GameData.blurb(v.type)
		if bl != "":
			lines.append(bl)
		info.lines = lines
		if v.kind == "building":
			var ob := _own_building_obs(v.id)
			var q: Array = ob.get("queue", d.get("queue", []))
			var qi: Array = []
			for item in q:
				var ut := str(item.get("unit", "")) if item is Dictionary else str(item)
				var e := {"label": GameData.display_name(ut, fac)}
				if qi.is_empty() and d.has("train_progress"):
					e.frac = clampf(float(d.train_progress), 0.0, 1.0)
				elif item is Dictionary and item.has("left_ticks"):
					var tot := float(GameData.train_ticks(ut, fac) if GameData.is_v2() else GameData.FALLBACK_UNITS.get(ut, {}).get("time", 300))
					e.frac = clampf(1.0 - float(item.left_ticks) / tot, 0.0, 1.0)
				qi.append(e)
			if GameData.is_v2():
				qi = _queue_v2(v, ob, qi)
			info.queue = qi
	elif selection.size() > 1:
		var counts := {}
		var owner := -1
		for id in selection:
			var v: EntityVisual = world.visuals.get(id)
			if v:
				counts[v.type] = counts.get(v.type, 0) + 1
				owner = v.owner_id
		var fac: String = factions[owner] if owner >= 0 else ""
		info.title = "%d selected" % selection.size()
		info.subtitle = ("P%d" % (owner + 1)) if owner >= 0 else ""
		info.color = Art.team_color(owner)
		var gs: Array = []
		for t in counts:
			gs.append({"type": t, "label": GameData.display_name(t, fac), "count": counts[t], "color": Art.team_color(owner).lightened(0.3)})
		info.groups = gs
	if info.is_empty() and spectate:
		info = {"title": "Spectating", "subtitle": "nothing selected", "color": Art.TEXT_DIM, "lines": [
			"Click any unit or building to see what it is doing.",
			{"text": "C: follow the action   F2: switch vision   Tab: AI thinking   F1: how it works", "color": Art.TEXT_DIM}]}
	hud.set_selection(info)
	_update_command_card()

func _update_command_card() -> void:
	if GameData.is_v2():
		_update_command_card_v2()
		return
	var cmds: Array = []
	var title := "COMMANDS"
	var mine := _own_selected()
	var res: Dictionary = driver.obs_cache[local_player].get("resources", {}) if local_player >= 0 else {}
	var brass := int(res.get("brass", 0))
	var pop_left := int(res.get("pop_cap", 40)) - int(res.get("pop", 0))   # pop counts queued units too
	var fac: String = factions[local_player] if local_player >= 0 else ""
	if not mine.is_empty():
		var types := {}
		for id in mine:
			types[world.visuals[id].type] = true
		var kinds := {}
		for id in mine:
			kinds[world.visuals[id].kind] = true
		if kinds.has("unit"):
			cmds.append({"id": "attack_move", "label": "Attack-move", "hotkey": "A", "tooltip": "Move, engaging enemies on the way"})
			cmds.append({"id": "stop", "label": "Stop", "hotkey": "S"})
			if types.has("worker"):
				title = "WORKER"
				for b in ["barracks", "factory"]:
					var c := GameData.cost(b, fac)
					var req := GameData.requires(b)
					var ok := brass >= c and (req == "" or _has_own_building(req))
					cmds.append({"id": "build", "arg": b, "label": "%s\n%d◆" % [GameData.display_name(b, fac), c], "hotkey": "B" if b == "barracks" else "F", "enabled": ok,
						"tooltip": GameData.blurb(b) + ("" if req == "" else "  Requires: " + GameData.display_name(req, fac))})
			if types.has("infantry") and fac == "hackers":
				cmds.append({"id": "hijack", "label": "Hijack", "hotkey": "H", "tooltip": "Convert an enemy worker in range (long cooldown)"})
		if kinds.has("building"):
			title = "STRUCTURE"
			var btypes := {}
			for id in mine:
				if world.visuals[id].kind == "building" and float(world.visuals[id].data.get("progress", 1.0)) >= 1.0:
					btypes[world.visuals[id].type] = true
			for bt in btypes:
				for ut in GameData.trains(bt):
					var c := GameData.cost(ut, fac)
					var pop_full := pop_left < int(GameData.FALLBACK_UNITS.get(ut, {}).get("pop", 1))
					cmds.append({"id": "train", "arg": ut, "label": "%s\n%d◆" % [GameData.display_name(ut, fac), c], "hotkey": "Q", "enabled": brass >= c and not pop_full,
						"tooltip": ("Population cap reached" if pop_full else GameData.blurb(ut))})
			cmds.append({"id": "rally", "label": "Set rally", "hotkey": "R", "tooltip": "Right-click also sets rally"})
	var sig := str(cmds)
	if sig != _cmd_sig:
		_cmd_sig = sig
		hud.set_commands(title, cmds)

func _has_own_building(t: String) -> bool:
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.owner_id == local_player and v.type == t and float(v.data.get("progress", 1.0)) >= 1.0:
			return true
	return false

# ------------------------------------------------------------------ selection helpers
func _own_selected() -> Array:
	if local_player < 0:
		return []
	return selection.filter(func(id): return world.visuals.has(id) and world.visuals[id].owner_id == local_player)

func _own_units_selected(type: String = "") -> Array:
	return _own_selected().filter(func(id): return world.visuals[id].kind == "unit" and (type == "" or world.visuals[id].type == type))

func _has_own_units_selected() -> bool:
	return not _own_units_selected().is_empty()

func _set_selection(ids: Array, sound := true) -> void:
	selection = ids
	world.set_selected(ids)
	_cmd_sig = ""
	_update_selection_hud()
	if sound and not ids.is_empty():
		AudioManager.sfx("ack.select", -6.0)

func _select_click(sp: Vector2, additive: bool, double: bool) -> void:
	var id := world.entity_at_screen(sp)
	if id < 0:
		_last_click_id = -1
		if not additive:
			_set_selection([], false)
		return
	var v: EntityVisual = world.visuals[id]
	double = double and id == _last_click_id   # a double-click is two clicks on the same thing
	_last_click_id = id
	if double and v.owner_id == local_player and v.kind != "mast":
		var r := get_viewport().get_visible_rect()
		var same := world.entities_in_rect(r).filter(func(i): return world.visuals[i].type == v.type and world.visuals[i].owner_id == local_player)
		_set_selection(same)
		return
	if additive and v.owner_id == local_player and v.owner_id >= 0 and v.kind != "mast":
		var s := selection.duplicate()
		if id in s:
			s.erase(id)
		else:
			s.append(id)
		_set_selection(s)
	else:
		_set_selection([id])

func _select_box(r: Rect2, additive: bool) -> void:
	var ids := world.entities_in_rect(r.abs())
	var owner := local_player if local_player >= 0 else (vision if vision >= 0 else 0)
	var units := ids.filter(func(i): return world.visuals[i].owner_id == owner and world.visuals[i].kind == "unit")
	if spectate:
		units = ids.filter(func(i): return world.visuals[i].kind == "unit")
	var pick := units
	if pick.is_empty():
		pick = ids.filter(func(i): return world.visuals[i].owner_id == owner and world.visuals[i].kind == "building")
	if additive:
		for i in selection:
			if not i in pick:
				pick.append(i)
	_set_selection(pick)

# ------------------------------------------------------------------ input
func _unhandled_input(event: InputEvent) -> void:
	if sim == null:
		return
	if _handover:
		if event is InputEventKey and event.pressed and not event.echo and (event as InputEventKey).keycode in [KEY_ENTER, KEY_KP_ENTER, KEY_SPACE]:
			_take_seat()
		return
	if event is InputEventMouseButton:
		_mouse_button(event)
	elif event is InputEventMouseMotion:
		if _mouse_down:
			var mm := event as InputEventMouseMotion
			if not _dragging and mm.position.distance_to(_drag_start) > 6.0 and mode == "":
				_dragging = true
			if _dragging:
				hud.overlay.dragging = true
				hud.overlay.drag_rect = Rect2(_drag_start, mm.position - _drag_start)
	elif event is InputEventKey and event.pressed and not event.echo:
		_key(event)

func _mouse_button(mb: InputEventMouseButton) -> void:
	if mb.button_index == MOUSE_BUTTON_LEFT:
		if mb.pressed:
			if mode != "":
				_mode_click(mb.position, mb.shift_pressed)
				return
			_mouse_down = true
			_dragging = false
			_drag_start = mb.position
		else:
			if not _mouse_down:
				return
			_mouse_down = false
			if _dragging:
				_select_box(Rect2(_drag_start, mb.position - _drag_start), mb.shift_pressed)
			else:
				var now := Time.get_ticks_msec()
				_select_click(mb.position, mb.shift_pressed, now - _last_click < 300)
				_last_click = now
			_dragging = false
			hud.overlay.dragging = false
	elif mb.button_index == MOUSE_BUTTON_RIGHT and mb.pressed:
		if mode != "":
			_cancel_mode()
			return
		_right_click(mb.position)

func _key(k: InputEventKey) -> void:
	var kc := k.keycode
	if kc == KEY_ESCAPE:
		if mode != "":
			_cancel_mode()
		elif not hud.close_modals():
			hud.toggle_menu()
		return
	if kc >= KEY_0 and kc <= KEY_9:
		var slot := kc - KEY_0
		if k.ctrl_pressed or k.meta_pressed:
			_set_group(slot)
		else:
			_recall_group(slot)
		return
	if GameData.is_v2() and _key_v2(kc):
		return
	match kc:
		KEY_F1: hud.toggle_help()
		KEY_F3: hud.toggle_debug()
		KEY_F4: pass_seat()
		KEY_F2:
			if spectate and coached.size() == 1:
				hud.alert("Vision is locked to the coached side (P%d)" % (coached[0] + 1), Art.AMBER, 1.6)
			elif spectate and coached.size() == 2:
				_set_vision(1 - maxi(vision, 0))
			elif spectate:
				_set_vision(vision + 1 if vision < 1 else -1)
		KEY_ENTER, KEY_KP_ENTER:
			if spectate and not coached.is_empty():
				hud.thinking.focus_order()
		KEY_TAB: hud.toggle_thinking()
		KEY_C:
			if director:
				set_auto_cam(not auto_cam)
		KEY_P, KEY_PAUSE: _toggle_pause()
		KEY_EQUAL, KEY_PLUS, KEY_KP_ADD: _speed_step(1)
		KEY_MINUS, KEY_KP_SUBTRACT: _speed_step(-1)
		KEY_SPACE:
			if _last_alert_pos != null:
				look_at_tile(_last_alert_pos)
		KEY_HOME, KEY_BACKSPACE: _jump_hq()
		KEY_PERIOD: _idle_worker()
		KEY_A:
			if _has_own_units_selected():
				_enter_mode("attack_move")
		KEY_S:
			if _has_own_units_selected():
				_submit({"tool": "stop", "units": _own_units_selected()})
		KEY_H:
			if not _own_units_selected("infantry").is_empty() and local_player >= 0 and factions[local_player] == "hackers":
				_enter_mode("hijack")
		KEY_B:
			if not _own_units_selected("worker").is_empty():
				_enter_build("barracks")
		KEY_F:
			if not _own_units_selected("worker").is_empty():
				_enter_build("factory")
		KEY_Q: _train_selected()
		KEY_R:
			if _own_selected().any(func(i): return world.visuals[i].kind == "building"):
				_enter_mode("rally")

func _toggle_pause() -> void:
	driver.toggle_pause()

func _speed_step(dir: int) -> void:
	var i := SPEEDS.find(driver.speed)
	if i == -1:
		i = 2
	i = clampi(i + dir, 0, SPEEDS.size() - 1)
	driver.set_speed(SPEEDS[i])
	hud.alert("Speed " + Hud._fmt_speed(SPEEDS[i]), Art.CYAN, 0.8)

func _on_hud_action(name: String, arg: Variant) -> void:
	match name:
		"speed_up": _speed_step(1)
		"speed_down": _speed_step(-1)
		"pause": _toggle_pause()
		"attack_move": _enter_mode("attack_move")
		"stop": _submit({"tool": "stop", "units": _own_units_selected()})
		"hijack": _enter_mode("hijack")
		"build": _enter_build(str(arg))
		"train": _train_selected(str(arg))
		"rally": _enter_mode("rally")
		"research": _research(str(arg))           # v2: arg "<building id>:<tech>"
		"sweep": _enter_mode("sweep")             # v2 Suits HQ
		"jam": _enter_mode("jam")                 # v2 Hackers tank (Overclock)
		"cancel":
			var b := _own_selected().filter(func(i): return world.visuals[i].kind == "building")
			if not b.is_empty():
				_submit({"tool": "cancel", "building": b[0], "index": int(arg)})
		"select_type":
			_set_selection(selection.filter(func(i): return world.visuals.has(i) and world.visuals[i].type == str(arg)))
		"quit_to_menu":
			driver.end_match()
			exit_requested.emit(true)
		"exit":
			driver.end_match()
			exit_requested.emit(false)
		"rematch":
			driver.end_match()
			rematch_requested.emit(config)

# ------------------------------------------------------------------ modes
func _enter_mode(m: String) -> void:
	mode = m
	build_type = ""
	world.hide_ghost()
	_hide_rings()

func _enter_build(t: String) -> void:
	if local_player < 0:
		return
	if GameData.is_v2():
		var why := _build_block_reason(t)
		if why != "":
			hud.alert(why, Color(1, 0.35, 0.35), 2.0)
			AudioManager.ui("ui.error")
			return
	var c := GameData.cost(t, factions[local_player])
	var brass := int(driver.obs_cache[local_player].get("resources", {}).get("brass", 0))
	if brass < c:
		hud.alert("Not enough brass (%d needed)" % c, Color(1, 0.35, 0.35), 1.5)
		AudioManager.ui("ui.error")
		return
	mode = "build"
	build_type = t

func _cancel_mode() -> void:
	mode = ""
	build_type = ""
	world.hide_ghost()
	_hide_rings()

func _mode_hint() -> String:
	match mode:
		"attack_move": return "ATTACK-MOVE: left-click target"
		"hijack": return "HIJACK: click an enemy worker"
		"rally": return "RALLY: click ground or brass"
		"build":
			if local_player < 0:
				return ""
			if GameData.anchor_radius(build_type) > 0.0:   # v2 turret
				return "Place %s inside a ring: within %d tiles of your HQ or a depot (Shift: keep placing)" % [GameData.display_name(build_type, factions[local_player]), int(GameData.anchor_radius(build_type))]
			return "Place %s (Shift: keep placing)" % GameData.display_name(build_type, factions[local_player])
		"sweep": return "SWEEP: click the map or minimap (%d◆)" % _sweep_cost()
		"jam": return "JAM: click an enemy turret or HQ"
	return ""

func _ghost_tile(sp: Vector2) -> Variant:
	var t = world.cam.screen_to_tile(sp)
	if t == null:
		return null
	var fp := GameData.footprint(build_type)
	return Vector2i(int(floor(t.x - fp * 0.5 + 0.5)), int(floor(t.y - fp * 0.5 + 0.5)))

func _placement_ok(tile: Vector2i) -> bool:
	if local_player >= 0 and sim.has_method("placement_error"):
		return str(sim.placement_error(local_player, build_type, tile.x, tile.y)) == ""
	var fp := GameData.footprint(build_type)
	if tile.x < 0 or tile.y < 0 or tile.x + fp > world.W or tile.y + fp > world.H:
		return false
	for y in range(tile.y, tile.y + fp):
		for x in range(tile.x, tile.x + fp):
			if world.tile_blocked(x, y):
				return false
	var r := Rect2(Vector2(tile), Vector2(fp, fp))
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.kind == "unit":
			continue
		var half := v.footprint * 0.5 if v.kind == "building" else 0.5
		var er := Rect2(Vector2(v.position.x - half, v.position.z - half), Vector2(half * 2, half * 2))
		if r.intersects(er):
			return false
	return true

func _update_hover() -> void:
	var mp := get_viewport().get_mouse_position()
	world.hovered_id = world.entity_at_screen(mp) if mode != "build" else -1
	var cur := "ui.cursor.default"
	match mode:
		"attack_move": cur = "ui.cursor.attack"
		"hijack": cur = "ui.cursor.ability"
		"build": cur = "ui.cursor.build"
		"rally": cur = "ui.cursor.move"
		"sweep", "jam": cur = "ui.cursor.ability"
		_:
			if world.hovered_id >= 0 and not _own_selected().is_empty():
				var hv: EntityVisual = world.visuals[world.hovered_id]
				if _is_enemy(world.hovered_id):
					cur = "ui.cursor.attack"
				elif hv.kind == "resource" and not _own_units_selected("worker").is_empty():
					cur = "ui.cursor.gather"
			elif world.hovered_id >= 0:
				cur = "ui.cursor.select"
	UiTheme.set_cursor(cur)
	if mode == "build":
		var gt = _ghost_tile(mp)
		if gt != null:
			world.show_ghost(build_type, gt, _placement_ok(gt), factions[local_player])
	if GameData.is_v2():
		_update_rings(mp)

func _mode_click(sp: Vector2, shift: bool) -> void:
	var t = world.cam.screen_to_tile(sp)
	var target := world.entity_at_screen(sp)
	match mode:
		"attack_move":
			var units := _own_units_selected()
			if target >= 0 and _is_enemy(target):
				_submit({"tool": "attack", "units": units, "target": target})
				_marker(world.visuals[target].position, Color(1, 0.3, 0.3))
			elif t != null:
				_submit({"tool": "attack_move", "units": units, "x": snappedf(t.x, 0.1), "y": snappedf(t.y, 0.1)})
				_marker(Vector3(t.x, 0, t.y), Color(1, 0.4, 0.3))
			AudioManager.sfx("ack.attack", -4.0)
		"hijack":
			var inf := _own_units_selected("infantry")
			if target >= 0 and _is_enemy(target) and world.visuals[target].type == "worker" and not inf.is_empty():
				_submit({"tool": "use_ability", "unit": _closest(inf, world.visuals[target].position), "ability": "hijack", "target": target})
			else:
				hud.alert("Hijack needs an enemy worker", Color(1, 0.35, 0.35), 1.5)
		"rally":
			if t != null:
				_rally(t, target)
		"sweep":
			if t != null:
				_sweep_at(t)
		"jam":
			var tanks := _own_units_selected("tank")
			if target >= 0 and _is_enemy(target) and _jammable(world.visuals[target]) and not tanks.is_empty():
				_submit({"tool": "use_ability", "unit": _closest(tanks, world.visuals[target].position), "ability": "jam", "target": target})
				_marker(world.visuals[target].position, Art.LIME)
			else:
				hud.alert("Jam needs an enemy turret or HQ", Color(1, 0.35, 0.35), 1.5)
		"build":
			var gt = _ghost_tile(sp)
			var workers := _own_units_selected("worker")
			if gt != null and not workers.is_empty():
				if not _placement_ok(gt):
					hud.alert(_anchor_why(gt) if GameData.is_v2() else "Can't build there", Color(1, 0.35, 0.35), 1.6 if GameData.is_v2() else 1.2)
					AudioManager.ui("ui.error")
					return
				var fp := GameData.footprint(build_type)
				var w := _closest(workers, Vector3(gt.x + fp * 0.5, 0, gt.y + fp * 0.5))
				_submit({"tool": "build", "unit": w, "building": build_type, "x": gt.x, "y": gt.y})
				_marker(Vector3(gt.x + fp * 0.5, 0, gt.y + fp * 0.5), Art.AMBER)
				if shift:
					return
	_cancel_mode()

func _closest(ids: Array, p: Vector3) -> int:
	var best: int = ids[0]
	var bd := 1e9
	for id in ids:
		var d: float = world.visuals[id].position.distance_squared_to(p)
		if d < bd:
			bd = d
			best = id
	return best

func _is_enemy(id: int) -> bool:
	var v: EntityVisual = world.visuals.get(id)
	# a v2 Neon Mast held by the enemy is not a target: it is captured, never attacked
	return v != null and v.owner_id >= 0 and v.owner_id != local_player and v.kind != "mast"

func _right_click(sp: Vector2) -> void:
	if local_player < 0:
		return
	var target := world.entity_at_screen(sp)
	var t = world.cam.screen_to_tile(sp)
	if target >= 0:
		var v: EntityVisual = world.visuals[target]
		var units := _own_units_selected()
		if _is_enemy(target) and not units.is_empty():
			_submit({"tool": "attack", "units": units, "target": target})
			_marker(v.position, Color(1, 0.3, 0.3))
			AudioManager.sfx("ack.attack", -4.0)
			return
		if GameData.is_v2() and v.kind == "building" and v.owner_id == local_player and float(v.data.get("progress", 1.0)) < 1.0:
			# v2: a worker resumes an own unfinished building (build of the same type at its top-left, free)
			var builders := _own_units_selected("worker")
			if not builders.is_empty():
				_submit({"tool": "build", "unit": _closest(builders, v.position), "building": v.type,
					"x": int(v.data.get("tx", 0)), "y": int(v.data.get("ty", 0))})
				_marker(v.position, Art.AMBER)
				return
		if v.kind == "resource":
			var workers := _own_units_selected("worker")
			if not workers.is_empty():
				_submit({"tool": "gather", "units": workers, "node": target})
				_marker(v.position, Art.AMBER)
			var others := units.filter(func(i): return not i in workers)
			if not others.is_empty():
				_submit({"tool": "move", "units": others, "x": v.position.x, "y": v.position.z})
			if units.is_empty():
				_rally(Vector2(v.position.x, v.position.z), target)
			return
	if t != null:
		_command_ground(t)

func _command_ground(t: Vector2) -> void:
	if local_player < 0:
		return
	var units := _own_units_selected()
	if not units.is_empty():
		_submit({"tool": "move", "units": units, "x": snappedf(t.x, 0.1), "y": snappedf(t.y, 0.1)})
		_marker(Vector3(t.x, 0, t.y), Color(0.3, 1.0, 0.5))
		AudioManager.sfx("ack.move", -4.0)
	elif _own_selected().any(func(i): return world.visuals[i].kind == "building"):
		_rally(t, -1)

## New barracks/factory (human): rally a few tiles out toward the enemy HQ so trained units
## gather at a staging point in front of the base instead of idling in the doorway.
func _default_rally(id: int, type: String, pos: Vector2, owner: int = -2) -> void:
	if owner == -2:
		owner = local_player
	var trains_army := type in ["barracks", "factory"]
	if GameData.is_v2() and type == "lab" and owner >= 0:   # v2: the Suits R&D Floor trains drones
		trains_army = not GameData.trains(type, factions[owner]).is_empty()
	if id < 0 or _rally_set.has(id) or owner < 0 or local_player < 0 or not trains_army:
		return
	var starts: Array = world.map.get("starts", [])
	var enemy := Vector2(world.W * 0.5, world.H * 0.5)
	if starts.size() > 1 - owner:
		enemy = Vector2(float(starts[1 - owner].x), float(starts[1 - owner].y))
	var dir := (enemy - pos).normalized()
	if dir == Vector2.ZERO:
		dir = Vector2(1, 1).normalized()
	var fp := float(GameData.footprint(type))
	var t := pos
	for d in [fp * 0.5 + 3.5, fp * 0.5 + 2.5, fp * 0.5 + 4.5, fp * 0.5 + 1.8]:
		var c: Vector2 = pos + dir * d
		if c.x > 0.5 and c.y > 0.5 and c.x < world.W - 0.5 and c.y < world.H - 0.5 and not world.tile_blocked(int(c.x), int(c.y)):
			t = c
			break
	if t == pos:
		return
	var r := driver.submit_human(local_player, {"tool": "set_rally", "building": id, "x": snappedf(t.x, 0.1), "y": snappedf(t.y, 0.1)})
	if bool(r.get("ok", false)):
		world.vfx.click_marker(Vector3(t.x, 0, t.y), Color(0.3, 1.0, 0.5))

func _rally(t: Vector2, target: int) -> void:
	for id in _own_selected():
		if world.visuals[id].kind != "building":
			continue
		_rally_set[id] = true
		var cmd := {"tool": "set_rally", "building": id, "x": snappedf(t.x, 0.1), "y": snappedf(t.y, 0.1)}
		if target >= 0 and world.visuals.has(target) and world.visuals[target].kind == "resource":
			cmd.node = target
		_submit(cmd)
	_marker(Vector3(t.x, 0, t.y), Color(0.3, 1.0, 0.5))

func _train_selected(unit: String = "") -> void:
	var blds := _own_selected().filter(func(i): return world.visuals[i].kind == "building" and float(world.visuals[i].data.get("progress", 1.0)) >= 1.0)
	if blds.is_empty():
		return
	# pick the least-busy building that can train it
	var best := -1
	var best_q := 99
	var best_unit := unit
	for id in blds:
		var trains := GameData.trains(world.visuals[id].type, factions[local_player])
		if trains.is_empty():
			continue
		var u := unit if unit != "" else str(trains[0])
		if not u in trains:
			continue
		var q: Array = _own_building_obs(id).get("queue", [])
		if q.size() < best_q:
			best_q = q.size()
			best = id
			best_unit = u
	if best >= 0:
		_submit({"tool": "train", "building": best, "unit": best_unit, "count": 1})

func _submit(cmd: Dictionary) -> void:
	if local_player < 0:
		return
	if cmd.has("units") and (cmd.units as Array).is_empty():
		return
	var r := driver.submit_human(local_player, cmd)
	if bool(r.get("ok", false)) and str(cmd.tool) == "train":
		AudioManager.ui("ui.click")

func _marker(p: Vector3, c: Color) -> void:
	world.vfx.click_marker(Vector3(p.x, 0, p.z), c)

# ------------------------------------------------------------------ groups & jumps
func _set_group(slot: int) -> void:
	var ids := _own_selected()
	if ids.is_empty():
		return
	groups[slot] = ids.duplicate()
	_submit({"tool": "group", "op": "set", "slot": slot, "units": ids})
	hud.alert("Group %d set (%d)" % [slot, ids.size()], Art.CYAN, 1.0)

func _recall_group(slot: int) -> void:
	var ids: Array = groups.get(slot, []).filter(func(i): return world.visuals.has(i))
	if ids.is_empty():
		return
	var now := Time.get_ticks_msec()
	if _last_group.slot == slot and now - int(_last_group.t) < 400:
		var c := Vector3.ZERO
		for i in ids:
			c += world.visuals[i].position
		c /= ids.size()
		look_at_tile(Vector2(c.x, c.z))
	_last_group = {"slot": slot, "t": now}
	_set_selection(ids)

# ------------------------------------------------------------------ camera
## Centre `tile` in the part of the screen the HUD leaves free (not under the bottom panels).
func look_at_tile(tile: Vector2, manual := true) -> void:
	world.cam.focus(tile)
	var a = world.cam.screen_to_tile(Vector2(800, 450))
	var b = world.cam.screen_to_tile(Vector2(590, 340) if hud.thinking_visible() else Vector2(800, 340))
	if a != null and b != null:
		world.cam.focus(tile + (a as Vector2) - (b as Vector2))
	if manual and auto_cam:
		set_auto_cam(false)

func set_auto_cam(on: bool, announce := true) -> void:
	if director == null:
		return
	auto_cam = on
	world.cam.edge_scroll = not on
	if on:
		director.setup(world, "follow")
		director.free_center = Vector2(590, 350)
		director.free_rect = Rect2(20, 50, 1150, 600)
	if announce:
		hud.alert("Camera: follow action" if on else "Camera: free  (C = follow action)", Art.CYAN, 1.4)
	_update_resources()

## Wheel while following: scale the follow-cam's framing instead of fighting it.
func _on_user_zoom(f: float) -> void:
	if auto_cam and director:
		director.zoom_bias = clampf(director.zoom_bias * f, 0.35, 3.5)

func _on_manual_cam() -> void:
	if auto_cam:
		set_auto_cam(false)

func _minimap_jump(t: Vector2) -> void:
	# a pending order (attack-move / rally) targets the minimap point instead of moving the camera
	if mode == "attack_move":
		var units := _own_units_selected()
		_submit({"tool": "attack_move", "units": units, "x": snappedf(t.x, 0.1), "y": snappedf(t.y, 0.1)})
		hud.minimap.ping(t, Color(1, 0.4, 0.3))
		AudioManager.sfx("ack.attack", -4.0)
		_cancel_mode()
		return
	if mode == "rally":
		_rally(t, -1)
		hud.minimap.ping(t, Color(0.3, 1.0, 0.5))
		_cancel_mode()
		return
	if mode == "sweep":   # v2: sweep anywhere on the map, minimap included
		_sweep_at(t)
		hud.minimap.ping(t, Art.team_color(local_player))
		_cancel_mode()
		return
	look_at_tile(t)

func _right_click_tile(t: Vector2) -> void:
	if mode != "":
		_cancel_mode()
	_command_ground(t)
	if local_player >= 0 and not _own_selected().is_empty():
		hud.minimap.ping(t, Color(0.3, 1.0, 0.5))

func _jump_hq() -> void:
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.type == "hq" and (v.owner_id == local_player or (spectate and v.owner_id == maxi(vision, 0))):
			look_at_tile(Vector2(v.position.x, v.position.z))
			_set_selection([id])
			return

func _idle_worker() -> void:
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.owner_id == local_player and v.type == "worker" and str(v.data.get("state", "")) == "idle":
			look_at_tile(Vector2(v.position.x, v.position.z))
			_set_selection([id])
			return
	hud.alert("No idle workers", Art.TEXT_DIM, 1.0)

# ------------------------------------------------------------------ hotseat (#20)
## Hide the screen and hand control to the other human. The match is paused until the
## next player takes the seat, so neither sees the other's view or loses time.
func pass_seat() -> void:
	if not hotseat or _handover != null or _ended:
		return
	_seat_cam[local_player] = [world.cam.position, world.cam._target_dist]
	_seat_groups[local_player] = groups
	_cancel_mode()
	selection = []
	_mouse_down = false
	_dragging = false
	hud.overlay.dragging = false
	_update_selection_hud()
	_handover_was_paused = driver.paused
	driver.paused = true
	var nxt := 1 - local_player
	var col := Art.team_color(nxt)
	_handover = CanvasLayer.new()
	_handover.layer = 30
	add_child(_handover)
	var bg := ColorRect.new()
	bg.color = Color(0.02, 0.02, 0.05)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	bg.mouse_filter = Control.MOUSE_FILTER_STOP
	bg.theme = UiTheme.get_theme()
	_handover.add_child(bg)
	var v := VBoxContainer.new()
	v.set_anchors_preset(Control.PRESET_CENTER)
	v.offset_left = -420
	v.offset_right = 420
	v.offset_top = -120
	v.offset_bottom = 120
	v.alignment = BoxContainer.ALIGNMENT_CENTER
	v.add_theme_constant_override("separation", 18)
	bg.add_child(v)
	var t := UiTheme.neon_label("PLAYER %d · %s" % [nxt + 1, factions[nxt].to_upper()], 40, col)
	t.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	v.add_child(t)
	var l := UiTheme.label("Player %d, look away: the match is paused.\nPlayer %d, take the seat and press Enter or click below." % [local_player + 1, nxt + 1], UiTheme.FS_BODY, Art.TEXT)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	v.add_child(l)
	var b := UiTheme.button("Take the seat ›", func(): _take_seat())
	b.custom_minimum_size = Vector2(260, 52)
	b.size_flags_horizontal = Control.SIZE_SHRINK_CENTER
	b.add_theme_font_size_override("font_size", UiTheme.FS_MENU_BUTTON)
	v.add_child(b)
	_handover.set_meta("next", nxt)

func _take_seat() -> void:
	if _handover == null:
		return
	var nxt: int = _handover.get_meta("next")
	_handover.queue_free()
	_handover = null
	local_player = nxt
	world.local_player = nxt
	hud.overlay.local_player = nxt
	AudioManager.faction = factions[nxt]
	groups = _seat_groups.get(nxt, {})
	if _seat_cam.has(nxt):
		world.cam.position = _seat_cam[nxt][0]
		world.cam._target_dist = _seat_cam[nxt][1]
	else:
		var starts: Array = world.map.get("starts", [])
		if nxt < starts.size():
			world.cam._target_dist = 21.0
			look_at_tile(Vector2(float(starts[nxt].x), float(starts[nxt].y)), false)
	_refresh_view()
	_update_resources()
	_update_selection_hud()
	driver.paused = _handover_was_paused
	hud.alert("P%d %s at the controls (F4 passes the seat)" % [nxt + 1, factions[nxt].capitalize()], Art.team_color(nxt), 2.5)

func handover_showing() -> bool:
	return _handover != null

# ------------------------------------------------------------------ ruleset v2 (docs/spec-v2.md)
## Everything below runs only when GameData.is_v2(). The command card reads the player's own
## observation (tech, available, resources, own buildings) so a disabled button can say why,
## and every action is one spec-v2 §8 tool command through MatchDriver.submit_human.
const V2_BUILD_KEYS := {"barracks": "B", "factory": "F", "depot": "E", "turret": "T", "lab": "L", "sensor": "N"}
const V2_TRAIN_KEYS := ["Q", "V"]
const V2_RED := Color(1, 0.35, 0.35)

var _rings_on := false

func _obs() -> Dictionary:
	return driver.obs_cache[local_player] if local_player >= 0 and local_player < driver.obs_cache.size() else {}

func _brass() -> int:
	return int(_obs().get("resources", {}).get("brass", 0))

func _secs(ticks: int) -> int:
	return int(ceil(float(ticks) / 20.0))

## A disabled entry's label shows `short` where the cost would be; its tooltip shows `long`.
func _cmd_label(name: String, block: Dictionary, normal: String) -> String:
	return "%s\n%s" % [name, str(block.get("short", normal)) if not block.is_empty() else normal]

func _update_command_card_v2() -> void:
	var cmds: Array = []
	var title := "COMMANDS"
	var mine := _own_selected()
	var fac: String = factions[local_player] if local_player >= 0 else ""
	if not mine.is_empty():
		var types := {}
		var kinds := {}
		for id in mine:
			types[world.visuals[id].type] = true
			kinds[world.visuals[id].kind] = true
		if kinds.has("unit"):
			cmds.append({"id": "attack_move", "label": "Attack-move", "hotkey": "A", "tooltip": "Move, engaging enemies on the way"})
			cmds.append({"id": "stop", "label": "Stop", "hotkey": "S"})
			if types.has("worker"):
				title = "WORKER"
				for b in GameData.buildable(fac):
					var bb := _build_block(b)
					cmds.append({"id": "build", "arg": b, "label": _cmd_label(GameData.display_name(b, fac), bb, "%d◆" % GameData.cost(b, fac)),
						"hotkey": V2_BUILD_KEYS.get(b, ""), "enabled": bb.is_empty(),
						"tooltip": GameData.blurb(b) + ("" if bb.is_empty() else "\n" + str(bb.long))})
			if types.has("infantry") and fac == "hackers":
				cmds.append({"id": "hijack", "label": "Hijack", "hotkey": "H", "tooltip": "Convert an enemy worker in range (long cooldown)"})
			if types.has("tank") and str(GameData.stat("tank", fac, "ability", "")) == "jam":
				var jb := _jam_block()
				cmds.append({"id": "jam", "label": _cmd_label("Jam", jb, "turret / HQ"), "hotkey": "J", "enabled": jb.is_empty(),
					"tooltip": "Jam an enemy turret or HQ: it can't fire for %d s (range %d tiles, %d s cooldown)." % [_secs(int(GameData.stat("tank", fac, "jam_ticks", 200))),
						int(GameData.stat("tank", fac, "ability_range", 7000)) / 1000, _secs(int(GameData.stat("tank", fac, "ability_cooldown", 900)))]
						+ ("" if jb.is_empty() else "\n" + str(jb.long))})
		if kinds.has("building"):
			title = "STRUCTURE"
			var seen := {}
			var rally := false
			for id in mine:
				var v: EntityVisual = world.visuals[id]
				if v.kind != "building" or float(v.data.get("progress", 1.0)) < 1.0 or seen.has(v.type):
					continue
				seen[v.type] = true
				var tl: Array = GameData.trains(v.type, fac)
				rally = rally or not tl.is_empty()
				for i in tl.size():
					var ut := str(tl[i])
					var tb := _train_block(ut, id)
					cmds.append({"id": "train", "arg": ut, "label": _cmd_label(GameData.display_name(ut, fac), tb, "%d◆" % GameData.cost(ut, fac)),
						"hotkey": V2_TRAIN_KEYS[i] if i < V2_TRAIN_KEYS.size() else "", "enabled": tb.is_empty(),
						"tooltip": GameData.blurb(ut) + ("" if tb.is_empty() else "\n" + str(tb.long))})
				if v.type == "hq" and str(GameData.stat("hq", fac, "ability", "")) == "sweep":
					var sb := _sweep_block(id)
					cmds.append({"id": "sweep", "label": _cmd_label("Sweep", sb, "%d◆" % _sweep_cost()), "hotkey": "X", "enabled": sb.is_empty(),
						"tooltip": "Reveal a %d-tile circle anywhere on the map for %d s (%d brass, %d s cooldown). Click the map or the minimap." % [int(_sweep_radius()),
							_secs(int(GameData.stat("hq", fac, "sweep_ticks", 160))), _sweep_cost(), _secs(int(GameData.stat("hq", fac, "ability_cooldown", 900)))]
							+ ("" if sb.is_empty() else "\n" + str(sb.long))})
				for t in GameData.researches(v.type, fac):
					var rb := _research_block(str(t), id)
					var td := GameData.tech(str(t))
					var tip := GameData.tech_summary(str(t), fac) + "  (%d brass, %d s)" % [int(td.get("cost", 0)), _secs(int(td.get("ticks", 0)))]
					if bool(td.get("doctrine", false)):
						tip = "DOCTRINE: one per game; choosing it locks the other.\n" + tip
					cmds.append({"id": "research", "arg": "%d:%s" % [id, t], "label": _cmd_label(GameData.tech_name(str(t)), rb, "%d◆" % int(td.get("cost", 0))),
						"hotkey": "", "enabled": rb.is_empty(), "tooltip": tip + ("" if rb.is_empty() else "\n" + str(rb.long))})
			if rally:
				cmds.append({"id": "rally", "label": "Set rally", "hotkey": "R", "tooltip": "Right-click also sets rally"})
	var sig := str(cmds)
	if sig != _cmd_sig:
		_cmd_sig = sig
		hud.set_commands(title, cmds)

func _count_own(type: String) -> int:
	var n := 0
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.owner_id == local_player and v.kind == "building" and v.type == type:
			n += 1
	return n

## Why the worker can't start `b` now ({} when it can): requirement, max_count, brass.
func _build_block(b: String) -> Dictionary:
	if local_player < 0:
		return {"short": "", "long": ""}
	var fac: String = factions[local_player]
	if not GameData.faction_has(b, fac):
		return {"short": "n/a", "long": "%s can't build this" % fac.capitalize()}
	var req := GameData.requires(b)
	if req != "" and not _has_own_building(req):
		return {"short": "needs " + GameData.display_name(req, fac), "long": "Requires a finished %s" % GameData.display_name(req, fac)}
	var mc := GameData.max_count(b)
	if mc > 0 and _count_own(b) >= mc:
		return {"short": "max %d" % mc, "long": "Limit reached: at most %d at a time" % mc}
	var c := GameData.cost(b, fac)
	if _brass() < c:
		return {"short": "%d◆" % c, "long": "Not enough brass (%d needed)" % c}
	return {}

func _build_block_reason(b: String) -> String:
	return str(_build_block(b).get("long", ""))

## Why `bid` can't train `ut` now: tech, queue, population, brass.
func _train_block(ut: String, bid: int) -> Dictionary:
	var fac: String = factions[local_player]
	var o := _obs()
	var rt := GameData.unit_requires_tech(ut, fac)
	if rt != "" and not rt in o.get("tech", {}).get("done", []):
		return {"short": "needs " + GameData.tech_name(rt), "long": "Research %s at your %s first" % [GameData.tech_name(rt), GameData.display_name("lab", fac)]}
	var mq := int(GameData.rules().get("max_queue", 5))
	if (_own_building_obs(bid).get("queue", []) as Array).size() >= mq:
		return {"short": "queue full", "long": "Queue is full (%d)" % mq}
	var res: Dictionary = o.get("resources", {})
	var pop := int(res.get("pop", 0))
	var cap := int(res.get("pop_cap", 0))
	var pmax := int(res.get("pop_max", GameData.rules().get("pop_max", 60)))
	if pop + GameData.pop(ut, fac) > cap:
		if cap >= pmax:
			return {"short": "pop max", "long": "Population is at the %d maximum" % pmax}
		return {"short": "pop %d/%d" % [pop, cap], "long": "Population %d/%d: finish a %s (+%d, max %d)" % [pop, cap, GameData.display_name("depot", fac),
			int(GameData.stat("depot", fac, "pop_provided", 10)), pmax]}
	var c := GameData.cost(ut, fac)
	if int(res.get("brass", 0)) < c:
		return {"short": "%d◆" % c, "long": "Not enough brass (%d needed)" % c}
	return {}

## Why `bid` can't start tech `t` now: done, running, doctrine taken, lab busy, brass.
func _research_block(t: String, bid: int) -> Dictionary:
	var fac: String = factions[local_player]
	var tech: Dictionary = _obs().get("tech", {})
	if t in tech.get("done", []):
		return {"short": "✓ done", "long": "Researched"}
	for r in tech.get("researching", []):
		if r is Dictionary and str(r.get("tech", "")) == t:
			var total := maxi(1, int(GameData.tech(t).get("ticks", 1)))
			return {"short": "%d%%" % int(100.0 * (1.0 - float(r.get("left_ticks", 0)) / total)), "long": "Researching: %d s left" % _secs(int(r.get("left_ticks", 0)))}
	var td := GameData.tech(t)
	var doc: Variant = tech.get("doctrine")
	if bool(td.get("doctrine", false)) and doc != null and str(doc) != "" and str(doc) != t:
		return {"short": "locked", "long": "Doctrine already chosen: %s (one per game; cancel it while it researches to switch)" % GameData.tech_name(str(doc))}
	var busy: Variant = _own_building_obs(bid).get("researching")
	if busy is Dictionary:
		return {"short": "lab busy", "long": "This %s is researching %s: wait, or cancel it in the queue" % [GameData.display_name("lab", fac), GameData.tech_name(str(busy.get("tech", "")))]}
	var c := int(td.get("cost", 0))
	if _brass() < c:
		return {"short": "%d◆" % c, "long": "Not enough brass (%d needed)" % c}
	return {}

func _sweep_cost() -> int:
	var fac: String = factions[local_player] if local_player >= 0 else "suits"
	return int(GameData.stat("hq", fac, "ability_cost", 50))

func _sweep_radius() -> float:
	var fac: String = factions[local_player] if local_player >= 0 else "suits"
	return float(GameData.stat("hq", fac, "sweep_radius", 10000)) / 1000.0

func _sweep_block(hq_id: int) -> Dictionary:
	var rdy := int(_own_building_obs(hq_id).get("ability_ready_in", 0))
	if rdy > 0:
		return {"short": "%d s" % _secs(rdy), "long": "Sweep recharging: ready in %d s" % _secs(rdy)}
	if _brass() < _sweep_cost():
		return {"short": "%d◆" % _sweep_cost(), "long": "Not enough brass (%d needed)" % _sweep_cost()}
	return {}

func _own_hq() -> int:
	for id in _own_selected():
		if world.visuals[id].type == "hq":
			return id
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.owner_id == local_player and v.type == "hq" and v.kind == "building":
			return id
	return -1

func _jam_block() -> Dictionary:
	var fac: String = factions[local_player]
	var o := _obs()
	var req := str(GameData.stat("tank", fac, "ability_requires_tech", ""))
	if req != "" and not req in o.get("tech", {}).get("done", []):
		return {"short": "needs " + GameData.tech_name(req), "long": "Research %s (doctrine) at your %s to unlock JAM" % [GameData.tech_name(req), GameData.display_name("lab", fac)]}
	# cooldown: only known while the observation lists tanks one by one (not grouped)
	var tanks := _own_units_selected("tank")
	var best := -1
	for u in o.get("own", {}).get("units", []):
		if u is Dictionary and u.has("id") and int(u.id) in tanks and u.has("ability_ready_in"):
			best = int(u.ability_ready_in) if best < 0 else mini(best, int(u.ability_ready_in))
	if best > 0:
		return {"short": "%d s" % _secs(best), "long": "Jam recharging: ready in %d s" % _secs(best)}
	return {}

## Jam targets: an enemy building that fires (HQ, turret).
func _jammable(v: EntityVisual) -> bool:
	return v != null and v.kind == "building" and int(GameData.stat(v.type, v.faction, "dmg", 0)) > 0

func _sweep_at(t: Vector2) -> void:
	var hq := _own_hq()
	if hq < 0:
		return
	var x := snappedf(clampf(t.x, 0.0, world.W - 0.1), 0.1)
	var y := snappedf(clampf(t.y, 0.0, world.H - 0.1), 0.1)
	_submit({"tool": "use_ability", "unit": hq, "ability": "sweep", "x": x, "y": y})
	_marker(Vector3(x, 0, y), Art.team_color(local_player))

func _research(arg: String) -> void:
	var p := arg.split(":")
	if p.size() != 2:
		return
	_submit({"tool": "research", "building": int(p[0]), "tech": p[1]})

## v2 hotkeys: E depot, T turret, L lab, N sensor, V second unit, X sweep, J jam.
## B / F / Q / R / H / A / S keep their v1 meaning (handled by _key). True when handled.
func _key_v2(kc: int) -> bool:
	if local_player < 0:
		return false
	var fac: String = factions[local_player]
	match kc:
		KEY_E, KEY_T, KEY_L, KEY_N:
			var b: String = {KEY_E: "depot", KEY_T: "turret", KEY_L: "lab", KEY_N: "sensor"}[kc]
			if b in GameData.buildable(fac) and not _own_units_selected("worker").is_empty():
				_enter_build(b)
			return true
		KEY_V:
			for id in _own_selected():
				var v: EntityVisual = world.visuals[id]
				var tl: Array = GameData.trains(v.type, fac)
				if v.kind == "building" and tl.size() > 1:
					_train_selected(str(tl[1]))
					return true
			return true
		KEY_X:
			if str(GameData.stat("hq", fac, "ability", "")) != "sweep":
				return false
			var hq := _own_hq()
			var sb := _sweep_block(hq) if hq >= 0 else {"long": "No HQ"}
			if not sb.is_empty():
				hud.alert(str(sb.long), V2_RED, 1.6)
				AudioManager.ui("ui.error")
			else:
				_enter_mode("sweep")
			return true
		KEY_J:
			if _own_units_selected("tank").is_empty() or str(GameData.stat("tank", fac, "ability", "")) != "jam":
				return false
			var jb := _jam_block()
			if not jb.is_empty():
				hud.alert(str(jb.long), V2_RED, 1.6)
				AudioManager.ui("ui.error")
			else:
				_enter_mode("jam")
			return true
	return false

## Turret anchor rings while placing (lime = this spot is inside), sweep circle under the cursor.
func _update_rings(mp: Vector2) -> void:
	var rings: Array = []
	if mode == "build" and local_player >= 0 and GameData.anchor_radius(build_type) > 0.0:
		var r := GameData.anchor_radius(build_type)
		var at := GameData.anchor_types(build_type)
		var gt = _ghost_tile(mp)
		var gc := Vector2(-1e6, -1e6)
		if gt != null:
			gc = Vector2(gt) + Vector2.ONE * GameData.footprint(build_type) * 0.5
		var tc := Art.team_color(local_player)
		for id in world.visuals:
			var v: EntityVisual = world.visuals[id]
			if v.owner_id == local_player and v.kind == "building" and v.type in at and float(v.data.get("progress", 1.0)) >= 1.0:
				var c := Vector2(v.position.x, v.position.z)
				rings.append([c, r, Color(0.55, 1.0, 0.25, 0.7) if c.distance_to(gc) <= r else Color(tc.r, tc.g, tc.b, 0.35)])
	elif mode == "sweep":
		var t = world.cam.screen_to_tile(mp)
		if t != null:
			var tc := Art.team_color(local_player)
			rings.append([t, _sweep_radius(), Color(tc.r, tc.g, tc.b, 0.6)])
	if rings.is_empty():
		_hide_rings()
	else:
		world.show_rings(rings)
		_rings_on = true

## v2: why a refused spot was refused when it is the turret anchor rule, else the v1 text.
func _anchor_why(gt: Vector2i) -> String:
	var r := GameData.anchor_radius(build_type)
	if r <= 0.0 or local_player < 0:
		return "Can't build there"
	var gc := Vector2(gt) + Vector2.ONE * GameData.footprint(build_type) * 0.5
	var at := GameData.anchor_types(build_type)
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.owner_id == local_player and v.kind == "building" and v.type in at and float(v.data.get("progress", 1.0)) >= 1.0:
			if Vector2(v.position.x, v.position.z).distance_to(gc) <= r:
				return "Can't build there"
	return "Too far: a %s must be within %d tiles of your HQ or a depot" % [GameData.display_name(build_type, factions[local_player]), int(r)]

func _hide_rings() -> void:
	if _rings_on:
		world.hide_rings()
		_rings_on = false

## Training queue with the research in front: cancel index 0 stops research (spec-v2 §8), so
## while a lab researches, its first training slot can't be cancelled from here.
func _queue_v2(v: EntityVisual, ob: Dictionary, qi: Array) -> Array:
	var r: Variant = ob.get("researching")
	if not (r is Dictionary):
		return qi
	var t := str(r.get("tech", ""))
	var total := maxi(1, int(GameData.tech(t).get("ticks", 1)))
	var out: Array = [{"label": "Research: " + GameData.tech_name(t), "frac": clampf(1.0 - float(r.get("left_ticks", 0)) / total, 0.0, 1.0),
		"cancel": 0, "show_frac": true, "tooltip": "Click to cancel the research (refund)", "enabled": v.owner_id == local_player}]
	for i in qi.size():
		var e: Dictionary = qi[i].duplicate()
		e["cancel"] = i
		e["show_frac"] = i == 0
		e["enabled"] = i > 0 and v.owner_id == local_player
		if i == 0:
			e["tooltip"] = "Can't cancel while research runs (cancel stops the research first)"
		out.append(e)
	return out

## Selection panel lines for a Neon Mast.
func _mast_lines(v: EntityVisual) -> Array:
	var mr := GameData.mast_rules()
	var out: Array = [intent.mast_text(v)]
	out.append({"text": "Army units within %d tiles capture it in %d s. Held: +%d brass every %d s, %d-tile vision." % [
		int(mr.get("capture_radius", 3000)) / 1000, _secs(int(mr.get("capture_ticks", 300))), int(mr.get("income", 5)),
		_secs(int(mr.get("income_ticks", 100))), int(mr.get("vision", 6000)) / 1000], "color": Art.TEXT_DIM})
	var hold := mast_hold_text()
	if hold != "":
		out.append({"text": hold, "color": Art.TEXT})
	return out

## "Mast victory: hold 3 of 4 for 03:00 (you 00:42, enemy 00:00)" from the observation.
func mast_hold_text() -> String:
	var p := local_player if local_player >= 0 else 0
	var o: Dictionary = driver.obs_cache[p] if p < driver.obs_cache.size() else {}
	var mh: Dictionary = o.get("mast_hold", {}) if o.get("mast_hold") is Dictionary else {}
	var need := int(mh.get("need", 0))
	if need <= 0:
		return ""
	var n := (o.get("masts", []) as Array).size()
	var a := ("P%d" % (p + 1)) if spectate else "you"
	var b := ("P%d" % (2 - p)) if spectate else "enemy"
	return "Mast victory: hold %d of %d for %s (%s %s, %s %s)" % [int(mh.get("majority", 0)), n, _clock(need), a, _clock(int(mh.get("you", 0))), b, _clock(int(mh.get("enemy", 0)))]

## Spectators and the sweeping player hear a sweep; the swept side does not.
func _audible(evs: Array) -> Array:
	if spectate:
		return evs
	return evs.filter(func(ev): return not (str(ev.get("type", "")) == "sweep" and int(ev.get("owner", -1)) != local_player))

## Toasts for v2 events: research (owner only), mast captures (public), jams on your buildings.
func _on_events_v2(evs: Array) -> void:
	for ev in evs:
		var owner := int(ev.get("owner", -1))
		var pos := Vector2(float(ev.get("x", 0)), float(ev.get("y", 0)))
		match str(ev.get("type", "")):
			"research_done":
				if owner == local_player or spectate:
					var who := ("P%d " % (owner + 1)) if spectate else ""
					hud.alert("%s%s researched" % [who, GameData.tech_name(str(ev.get("tech", "")))], Art.VIOLET.lightened(0.35), 2.5)
					if owner == local_player:
						AudioManager.ui("ui.confirm")
			"mast_capture":
				if owner < 0:
					continue
				var txt := ("P%d captured a Neon Mast" % (owner + 1)) if spectate or hotseat else ("Neon Mast captured!" if owner == local_player else "The enemy captured a Neon Mast")
				hud.alert(txt, Art.team_color(owner) if (spectate or owner == local_player) else V2_RED, 2.5)
				hud.minimap.ping(pos, Art.team_color(owner))
			"jam":
				var tv: EntityVisual = world.visuals.get(int(ev.get("to", -1)))
				if spectate:
					continue
				if tv and tv.owner_id == local_player:
					hud.alert("%s jammed: it can't fire!" % GameData.display_name(tv.type, factions[local_player]), V2_RED, 2.5)
					hud.minimap.ping(Vector2(tv.position.x, tv.position.z), V2_RED)
				elif owner == local_player:
					hud.alert("Target jammed", Art.LIME, 1.5)
			"sweep":
				if owner == local_player and not spectate:
					hud.minimap.ping(pos, Art.team_color(owner))
