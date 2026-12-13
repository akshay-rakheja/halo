class_name MatchSetup
extends Control
## Match setup: faction + controller per slot, model picker (AI lane catalog),
## seed/map/speed. Start builds the spec §6 config dict.
## Player orders (docs/orders.md): an LLM slot picks a mode (benchmark / strategy / coached) and, unless benchmark,
## a strategy from a preset, the form fields and free notes. The preview shows the exact text the model gets each
## turn. Benchmark slots add nothing to the config.

signal start(config: Dictionary)
signal back

const CONTROLLERS := [
	["Human", {"type": "human"}],
	["Scripted · easy", {"type": "scripted", "level": "easy"}],
	["Scripted · normal", {"type": "scripted", "level": "normal"}],
	["Scripted · hard", {"type": "scripted", "level": "hard"}],
	["Local LLM", {"type": "llm"}],
	["Remote API model", {"type": "remote_api"}],
]

var spectate_preset := false
const ORDER_MODES := [
	["Benchmark: rules only", "benchmark", "The model gets the rules and the state, nothing else (rated play, evals)."],
	["Strategy: my plan, fixed", "strategy", "Your strategy is added to every turn's message; it is fixed for the match."],
	["Coached: plan + live orders", "coached", "Your strategy plus live orders from the thinking panel during the match (unrated). Your view is locked to this side's fog."],
]
var _slots: Array = []     # [{faction:OptionButton, ctrl:OptionButton, model:OptionButton, model_box, remote_box, remote_model:LineEdit, key_env:LineEdit}]
var _catalog: Array = []
var _seed: SpinBox
var _map: OptionButton
var _maps: Array = []          # config "map" values of the _map items (v1: paths, v2: names / "pool")
var _ruleset: OptionButton     # 0 = v1 (default: the Halo training work depends on it), 1 = v2
var _speed: OptionButton
var _warn: Label

# --- "Get model" (#29): AiModelDownloader.ensure() per slot, with progress and the free-space guard
## Installed state per catalog choice index: {status: checking|ready|missing|unavailable|
## downloading|error, msg, done, total, phase}. Downloads keep running if the slot switches model.
var _model_state := {}
var _backends := {}          # AiModelDownloader.detect_backends() result; empty while checking
var _overrides := {}         # choice index -> controller config from ensure() (llama-server port)
var _downloads := {}         # choice index -> AiModelDownloader while running
## Test hooks (ui/dev/model_get_check.gd): point at a mock Ollama, force the space guard.
var ollama_url_override := ""
var min_free_override := -1
## llama-server processes started from this screen; main.gd stops them on quit.
static var spawned_pids: Array = []

static func quick_config(f0: String, f1: String, c0: Dictionary = {"type": "human"}, c1: Dictionary = {"type": "scripted", "level": "normal"}, seed: int = -1) -> Dictionary:
	var ts := Time.get_datetime_string_from_system().replace(":", "").replace("-", "").replace("T", "_")
	return {
		"seed": seed if seed >= 0 else randi() % 100000,
		"map": default_map(),
		"max_ticks": 72000,
		"players": [{"faction": f0, "controller": c0}, {"faction": f1, "controller": c1}],
		"time_mode": "realtime",
		"speed": 1.0,
		"fixed_latency_ticks": 0,
		"trace_path": "traces/ui/ui_%s.jsonl" % ts,
		"replay_path": "recordings/ui/ui_%s.replay.json" % ts,
		"headless": false,
	}

## v1 maps: every res://data/maps/*.json except ruleset v2 maps ("ruleset": "v2"), which a v1
## match must never pick (they carry masts / sites the v1 rules don't use).
static func list_maps() -> Array:
	var out: Array = []
	var d := DirAccess.open("res://data/maps")
	if d:
		for f in d.get_files():
			if f.ends_with(".json") and not _is_v2_map("res://data/maps/" + f):
				out.append("res://data/maps/" + f)
	out.sort()
	return out

static func _is_v2_map(path: String) -> bool:
	var fa := FileAccess.open(path, FileAccess.READ)
	if fa == null:
		return false
	var d = JSON.parse_string(fa.get_as_text())
	return d is Dictionary and str(d.get("ruleset", "")) == "v2"

## Ruleset v2 map choices: [label, config "map" value]. Named maps from rules.map_pool, then
## "pool" (the sim picks map_pool[seed % n]). A missing map file is still listed (the sim
## lane's error explains it at start); _refresh warns about it.
static func v2_map_choices() -> Array:
	var out: Array = []
	for m in GameData.v2_map_pool():
		out.append([str(m).replace("_", " ").capitalize(), str(m)])
	out.append(["Pool by seed", "pool"])
	return out

## A v1 quick config switched to ruleset v2 (main.gd --ruleset=v2, match setup).
static func as_v2(cfg: Dictionary, map: String = "") -> Dictionary:
	var c := cfg.duplicate(true)
	c["ruleset"] = "v2"
	c["map"] = map if map != "" else GameData.v2_default_map()
	return c

static func default_map() -> String:
	var maps := list_maps()
	if "res://data/maps/district_one.json" in maps or maps.is_empty():
		return "res://data/maps/district_one.json"
	return maps[0]

func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	_catalog = SimFactory.model_choices()
	var p := PanelContainer.new()
	p.add_theme_stylebox_override("panel", UiTheme.panel(Art.CYAN.darkened(0.4)))
	p.set_anchors_preset(Control.PRESET_CENTER)
	p.offset_left = -560
	p.offset_right = 560
	p.offset_top = -430   # tall enough for the orders form (docs/orders.md); cards scroll past that
	p.offset_bottom = 430
	add_child(p)
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 14)
	p.add_child(v)
	v.add_child(UiTheme.neon_label("SPECTATE: AI vs AI" if spectate_preset else "MATCH SETUP", 32, Art.CYAN))
	var slots := HBoxContainer.new()
	slots.add_theme_constant_override("separation", 20)
	v.add_child(slots)
	slots.size_flags_vertical = Control.SIZE_EXPAND_FILL
	slots.size_flags_stretch_ratio = 12.0
	for i in 2:
		slots.add_child(_slot_card(i))
	var opts := HBoxContainer.new()
	opts.add_theme_constant_override("separation", 14)
	v.add_child(opts)
	opts.add_child(UiTheme.label("Seed", 14, Art.TEXT_DIM))
	_seed = SpinBox.new()
	_seed.max_value = 999999
	_seed.value = randi() % 10000
	opts.add_child(_seed)
	opts.add_child(UiTheme.label("   Rules", 14, Art.TEXT_DIM))
	_ruleset = OptionButton.new()
	_ruleset.add_item("Classic (v1)")
	_ruleset.add_item("Depth (v2)")
	_ruleset.set_item_tooltip(0, "The original rules (default)")
	_ruleset.set_item_tooltip(1, "Ruleset v2: depots, turrets, lab research and doctrines, siege, drones, sensors, Neon Masts")
	_ruleset.select(0)
	_ruleset.item_selected.connect(func(_i): _fill_maps(); _refill_orders(); _refresh())
	opts.add_child(_ruleset)
	opts.add_child(UiTheme.label("   Map", 14, Art.TEXT_DIM))
	_map = OptionButton.new()
	_map.item_selected.connect(func(_i): _refresh())
	_fill_maps()
	opts.add_child(_map)
	opts.add_child(UiTheme.label("   Speed", 14, Art.TEXT_DIM))
	_speed = OptionButton.new()
	for s in ["0.5x", "1x", "2x", "4x", "8x"]:
		_speed.add_item(s)
	_speed.select(1)
	opts.add_child(_speed)
	_warn = UiTheme.label("", 13, Art.AMBER)
	_warn.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	v.add_child(_warn)
	var spacer := Control.new()
	spacer.size_flags_vertical = Control.SIZE_EXPAND_FILL
	v.add_child(spacer)
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 14)
	v.add_child(row)
	var bk := UiTheme.button("‹ Back", func(): back.emit())
	bk.custom_minimum_size = Vector2(140, 44)
	row.add_child(bk)
	var sp2 := Control.new()
	sp2.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(sp2)
	var go := UiTheme.button("START MATCH ›", func(): _start())
	go.custom_minimum_size = Vector2(240, 48)
	go.add_theme_font_size_override("font_size", 20)
	row.add_child(go)
	_refresh()
	_detect_backends()

func _exit_tree() -> void:
	for dl in _downloads.values():
		dl.cancel()

## Map dropdown for the selected ruleset (v1: the classic maps, district_one first-choice).
func _fill_maps() -> void:
	_map.clear()
	_maps = []
	if is_v2():
		for ch in v2_map_choices():
			_maps.append(ch[1])
			_map.add_item(str(ch[0]))
		_map.select(maxi(0, _maps.find(GameData.v2_default_map())))
		return
	_maps = list_maps()
	if _maps.is_empty():
		_maps = [default_map()]
	for m in _maps:
		_map.add_item(str(m).get_file().get_basename().replace("_", " ").capitalize())
	_map.select(maxi(0, _maps.find(default_map())))

func is_v2() -> bool:
	return _ruleset != null and _ruleset.selected == 1

## True once the sim understands config "ruleset" (spec-v2 §1); before the v2 sim lands a v2
## pick would silently play v1 rules, so setup warns.
static func v2_sim_ready() -> bool:
	var s: Script = load("res://sim/sim.gd")
	if s == null:
		return false
	for p in s.get_script_property_list():
		if str(p.get("name", "")) == "ruleset":
			return true
	return false

## Problems with the v2 selection ("" when fine): the v2 sim, the map files.
func v2_warning() -> String:
	if not is_v2():
		return ""
	if not v2_sim_ready():
		return "Ruleset v2 needs the v2 sim, which isn't in this build yet: the match would play v1 rules."
	var sel: String = _maps[_map.selected] if _map.selected >= 0 and _map.selected < _maps.size() else ""
	var need: Array = GameData.v2_map_pool() if sel == "pool" else [sel]
	for m in need:
		if not FileAccess.file_exists(SimFactory.map_path(str(m))):
			return "Map %s is missing (%s)." % [str(m), SimFactory.map_path(str(m))]
	return ""

func _slot_card(i: int) -> Control:
	var col := Art.team_color(i)
	var pc := PanelContainer.new()
	pc.add_theme_stylebox_override("panel", UiTheme.panel(col.darkened(0.3)))
	pc.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	pc.custom_minimum_size = Vector2(0, 300)
	# Scrolls when the orders form makes the card taller than the panel.
	var sc := ScrollContainer.new()
	sc.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	pc.add_child(sc)
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 10)
	v.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sc.add_child(v)
	v.add_child(UiTheme.neon_label("PLAYER %d" % (i + 1), 22, col))
	var slot := {}
	var fh := HBoxContainer.new()
	fh.add_child(_lbl("Faction"))
	var fac := OptionButton.new()
	fac.add_item("Hackers — cheap, fast, hijack")
	fac.add_item("Corporate Suits — armour, income")
	fac.select(i)
	fac.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	fh.add_child(fac)
	v.add_child(fh)
	var ch := HBoxContainer.new()
	ch.add_child(_lbl("Controller"))
	var ctrl := OptionButton.new()
	for c in CONTROLLERS:
		ctrl.add_item(c[0])
	ctrl.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	if spectate_preset:
		ctrl.select(2 if i == 0 else 4 if not _catalog.is_empty() else 3)
	else:
		ctrl.select(0 if i == 0 else 2)
	ch.add_child(ctrl)
	v.add_child(ch)
	var mb := HBoxContainer.new()
	mb.add_child(_lbl("Model"))
	var model := OptionButton.new()
	for e in _catalog:
		model.add_item(str(e.label))
	# Long model labels must not widen the card past the panel; the popup still shows them whole.
	model.fit_to_longest_item = false
	model.clip_text = true
	model.custom_minimum_size = Vector2(200, 0)
	model.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	mb.add_child(model)
	v.add_child(mb)
	var mh := UiTheme.label("Checking which models are installed…", 11, Art.TEXT_DIM)
	mh.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	v.add_child(mh)
	var gr := HBoxContainer.new()
	gr.add_theme_constant_override("separation", 10)
	var get_btn := UiTheme.button("Get model", func(): _on_get_pressed(i))
	get_btn.custom_minimum_size = Vector2(150, 34)
	gr.add_child(get_btn)
	var gv := VBoxContainer.new()
	gv.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	gv.add_theme_constant_override("separation", 2)
	var bar := ProgressBar.new()
	bar.custom_minimum_size = Vector2(0, 12)
	bar.show_percentage = false
	bar.max_value = 1.0
	gv.add_child(bar)
	var gst := UiTheme.label("", 12, Art.TEXT_DIM)
	gst.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	gv.add_child(gst)
	gr.add_child(gv)
	v.add_child(gr)
	var note := UiTheme.label("", 12, Art.TEXT_DIM)
	note.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	v.add_child(note)
	var rb := VBoxContainer.new()
	var r1 := HBoxContainer.new()
	r1.add_child(_lbl("Model id"))
	var rm := LineEdit.new()
	rm.text = "claude-sonnet-5-5"
	rm.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	r1.add_child(rm)
	rb.add_child(r1)
	var r3 := HBoxContainer.new()
	r3.add_child(_lbl("API key"))
	var kv := LineEdit.new()
	kv.secret = true
	kv.placeholder_text = "paste a key (kept in memory only)"
	kv.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	r3.add_child(kv)
	rb.add_child(r3)
	var r2 := HBoxContainer.new()
	r2.add_child(_lbl("or env var"))
	var ke := LineEdit.new()
	ke.text = "ANTHROPIC_API_KEY"
	ke.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	r2.add_child(ke)
	rb.add_child(r2)
	var ks := UiTheme.label("", 12, Art.TEXT_DIM)
	ks.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	rb.add_child(ks)
	rb.add_child(UiTheme.label("A pasted key lives only in this game process; configs, traces and replays store just the env var name.", 11, Art.TEXT_DIM))
	v.add_child(rb)
	slot = {"faction": fac, "ctrl": ctrl, "model": model, "model_box": mb, "note": note,
		"get_row": gr, "get_btn": get_btn, "bar": bar, "get_status": gst, "remote_box": rb, "remote_model": rm,
		"key_env": ke, "key_value": kv, "key_status": ks, "model_hint": mh, "model_touched": false}
	v.add_child(_orders_section(slot))
	fac.item_selected.connect(func(_i): _fill_orders(slot); _refresh())
	ctrl.item_selected.connect(func(_i): _refresh())
	model.item_selected.connect(func(_i):
		slot.model_touched = true
		_refresh())
	kv.text_changed.connect(func(_t): _refresh())
	ke.text_changed.connect(func(_t): _refresh())
	rm.text_changed.connect(func(t: String) -> void:
		# Follow the provider's usual env var until the user types their own.
		if ke.text in ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"]:
			ke.text = "ANTHROPIC_API_KEY" if t.strip_edges().begins_with("claude") else "OPENAI_API_KEY"
		_refresh())
	_slots.append(slot)
	return pc

# ------------------------------------------------------------------ player orders (docs/orders.md)
## Mode, preset, form fields, notes and preview for one LLM slot. Adds its controls to `slot`.
func _orders_section(slot: Dictionary) -> Control:
	var box := VBoxContainer.new()
	box.add_theme_constant_override("separation", 6)
	box.add_child(UiTheme.label("ORDERS FROM YOU", 12, Art.TEXT_DIM))
	var mr := HBoxContainer.new()
	mr.add_child(_lbl("Mode"))
	var mode := OptionButton.new()
	for i in ORDER_MODES.size():
		mode.add_item(ORDER_MODES[i][0])
		mode.set_item_tooltip(i, ORDER_MODES[i][2])
	mode.select(0)
	mode.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	mr.add_child(mode)
	box.add_child(mr)
	var form := VBoxContainer.new()
	form.add_theme_constant_override("separation", 6)
	var pr := HBoxContainer.new()
	pr.add_child(_lbl("Preset"))
	var preset := OptionButton.new()
	preset.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	pr.add_child(preset)
	form.add_child(pr)
	var grid := GridContainer.new()
	grid.columns = 2
	grid.add_theme_constant_override("h_separation", 8)
	grid.add_theme_constant_override("v_separation", 6)
	form.add_child(grid)
	var nr := HBoxContainer.new()
	nr.add_child(_lbl("Notes"))
	var notes := LineEdit.new()
	notes.placeholder_text = "your own instructions (optional)"
	notes.max_length = AiOrders.NOTES_MAX_CHARS
	notes.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	nr.add_child(notes)
	form.add_child(nr)
	box.add_child(form)
	var prev := UiTheme.label("", 12, Art.TEXT_DIM)
	prev.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	box.add_child(prev)
	slot.merge({"orders_box": box, "order_mode": mode, "order_form": form, "order_preset": preset,
		"order_grid": grid, "order_fields": {}, "order_notes": notes, "order_preview": prev})
	mode.item_selected.connect(func(_i): _refresh())
	preset.item_selected.connect(func(i: int) -> void:
		_apply_preset(slot, i)
		_refresh())
	notes.text_changed.connect(func(_t): _refresh())
	_fill_orders(slot)
	return box

## (Re)build the preset list and field menus for the slot's faction and the selected ruleset, keeping choices
## that still exist.
func _fill_orders(slot: Dictionary) -> void:
	if not slot.has("order_grid"):
		return
	var rs := "v2" if is_v2() else "v1"
	var fac := "hackers" if slot.faction.selected == 0 else "suits"
	var keep := order_fields(slot)
	var preset: OptionButton = slot.order_preset
	preset.clear()
	for pz in AiOrders.presets_for(rs):
		preset.add_item(str(pz[0]))
	preset.select(0)
	var grid: GridContainer = slot.order_grid
	for c in grid.get_children():
		grid.remove_child(c)
		c.queue_free()
	var fields := {}
	for f in AiOrders.fields_for(rs):
		var ob := OptionButton.new()
		ob.fit_to_longest_item = false
		ob.clip_text = true
		ob.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		var opts := AiOrders.options(f, fac, rs)
		var sel := 0
		for j in opts.size():
			ob.add_item("%s: %s" % [AiOrders.FIELDS[f].label, opts[j][1]])
			ob.set_item_metadata(j, str(opts[j][0]))
			ob.set_item_tooltip(j, str(opts[j][2]) if str(opts[j][2]) != "" else "The model decides; nothing is added.")
			if str(opts[j][0]) == str(keep.get(f, "")):
				sel = j
		ob.select(sel)
		ob.item_selected.connect(func(_i): _refresh())
		grid.add_child(ob)
		fields[f] = ob
	slot.order_fields = fields

func _refill_orders() -> void:
	for s in _slots:
		_fill_orders(s)

func _apply_preset(slot: Dictionary, idx: int) -> void:
	var presets := AiOrders.presets_for("v2" if is_v2() else "v1")
	if idx <= 0 or idx >= presets.size():
		return
	var want: Dictionary = presets[idx][1]
	for f in slot.order_fields:
		var ob: OptionButton = slot.order_fields[f]
		var target := str(want.get(f, ""))
		for j in ob.item_count:
			if str(ob.get_item_metadata(j)) == target:
				ob.select(j)
				break

## The slot's form: {field: value} for the fields set (model-decides fields left out).
func order_fields(slot: Dictionary) -> Dictionary:
	var out := {}
	for f in slot.get("order_fields", {}):
		var ob: OptionButton = slot.order_fields[f]
		var val := str(ob.get_item_metadata(ob.selected)) if ob.selected >= 0 else ""
		if val != "":
			out[f] = val
	return out

func order_mode(slot: Dictionary) -> String:
	var m: OptionButton = slot.get("order_mode")
	return str(ORDER_MODES[m.selected][1]) if m != null and m.selected >= 0 else "benchmark"

## The strategy text this slot's model will get each turn ("" in benchmark mode or with an empty form).
func order_strategy(slot: Dictionary) -> String:
	if order_mode(slot) == "benchmark":
		return ""
	return AiOrders.compile(order_fields(slot), str(slot.order_notes.text), "hackers" if slot.faction.selected == 0 else "suits",
		"v2" if is_v2() else "v1")

func _refresh_orders(slot: Dictionary, is_llm: bool) -> void:
	slot.orders_box.visible = is_llm
	var m := order_mode(slot)
	slot.order_form.visible = m != "benchmark"
	var prev: Label = slot.order_preview
	if m == "benchmark":
		prev.text = "The model gets the rules and the game state, nothing else."
		return
	var txt := order_strategy(slot)
	if txt == "":
		prev.text = "No strategy set: pick a preset or fields, or type notes." + (" Live orders still work." if m == "coached" else "")
	else:
		prev.text = "Sent at the top of every turn (~%d tokens): %s" % [AiOrders.approx_tokens(txt), txt]

func _lbl(t: String) -> Label:
	var l := UiTheme.label(t, 14, Art.TEXT_DIM)
	l.custom_minimum_size = Vector2(110, 0)
	return l

func _refresh() -> void:
	var humans := 0
	for s in _slots:
		var c: Dictionary = CONTROLLERS[s.ctrl.selected][1]
		_refresh_orders(s, c.type in ["llm", "remote_api"])
		s.model_box.visible = c.type == "llm"
		s.model_hint.visible = c.type == "llm"
		s.remote_box.visible = c.type == "remote_api"
		s.get_row.visible = c.type == "llm" and s.model.selected >= 0 and s.model.selected < _catalog.size()
		s.note.text = ""
		if c.type == "llm" and s.model.selected >= 0 and s.model.selected < _catalog.size():
			s.note.text = str(_catalog[s.model.selected].note)
			_show_model_state(s, s.model.selected)
		if c.type == "human":
			humans += 1
		if c.type == "remote_api":
			var k := remote_key(s)
			s.key_status.text = str(k.msg)
			s.key_status.add_theme_color_override("font_color", Art.LIME if k.key != "" else Color(1, 0.45, 0.45))
	var w: PackedStringArray = []
	if humans == 2:
		w.append("Hotseat: both players share this screen. F4 passes the seat (the match pauses and the screen is hidden while you swap).")
	if humans == 0:
		w.append("No human: spectate mode (free camera, both thinking panels, F2 cycles vision).")
	for s in _slots:
		var c: Dictionary = CONTROLLERS[s.ctrl.selected][1]
		if c.type == "llm" and s.model.selected >= 0 and str(model_state(s.model.selected).status) in ["missing", "error"] \
				and not model_state(s.model.selected).get("downloaded", false):
			w.append("A Local LLM slot's model is not installed yet: press Get model (or ollama pull <tag> yourself).")
			break
	if not _downloads.is_empty():
		w.append("Downloading a model: START waits until it finishes or you cancel it.")
	for s in _slots:
		if CONTROLLERS[s.ctrl.selected][1].type == "remote_api" and remote_key(s).key == "":
			w.append("A Remote API slot has no key: paste one (or set its env var and relaunch). START is blocked until then.")
			break
	var n_coached := 0
	for s in _slots:
		if CONTROLLERS[s.ctrl.selected][1].type in ["llm", "remote_api"] and order_mode(s) == "coached":
			n_coached += 1
	if n_coached > 0 and humans > 0:
		w.append("Coaching works when you spectate (no human player): set both Controllers to AI to coach.")
	elif n_coached == 2:
		w.append("Two coached AIs on one screen: F2 switches between their views; neither side's fog is private.")
	elif n_coached == 1:
		w.append("Coached AI: your view is locked to its side's fog; give orders from its thinking card (Enter focuses the order box). Coached games are unrated.")
	if _ruleset != null and is_v2():
		var vw := v2_warning()
		w.append(vw if vw != "" else "Ruleset v2: depots, turrets, research, siege, drones, sensors and Neon Masts (hold most of them long enough to win).")
	_warn.text = "  ".join(w)

## Where a Remote API slot's key comes from: {key, env, msg}. A key pasted into either field
## wins; otherwise the env var named in "or env var" is read from this process's environment.
func remote_key(s: Dictionary) -> Dictionary:
	var pasted := str(s.key_value.text).strip_edges()
	var env := str(s.key_env.text).strip_edges()
	if pasted == "" and _looks_like_key(env):
		pasted = env   # a key pasted into the env var field by mistake
		env = ""
	if pasted != "":
		return {"key": pasted, "env": "", "msg": "✓ Using the pasted key (…%s)." % pasted.right(4)}
	if env == "":
		return {"key": "", "env": "", "msg": "✗ No key: paste one above, or name the env var that holds it."}
	var v := OS.get_environment(env)
	if v != "":
		return {"key": v, "env": env, "msg": "✓ Found $%s in the environment (…%s)." % [env, v.right(4)]}
	return {"key": "", "env": env, "msg": "✗ $%s is not set in this game's environment (apps opened from Finder or the dock don't see shell exports). Paste the key above, or launch from a shell where it is set." % env}

static func _looks_like_key(t: String) -> bool:
	return t.begins_with("sk-") or (t.length() >= 32 and not t.contains(" ") and t != t.to_upper())

func build_config() -> Dictionary:
	var f: Array = []
	var c: Array = []
	for si in _slots.size():
		var s: Dictionary = _slots[si]
		f.append("hackers" if s.faction.selected == 0 else "suits")
		var base: Dictionary = (CONTROLLERS[s.ctrl.selected][1] as Dictionary).duplicate()
		match str(base.type):
			"llm":
				if s.model.selected >= 0 and s.model.selected < _catalog.size():
					base.merge(_catalog[s.model.selected].controller, true)
					if _overrides.has(s.model.selected):
						base.merge(_overrides[s.model.selected], true)
				base["max_think_ms"] = 20000
			"remote_api":
				base["model"] = s.remote_model.text.strip_edges()
				var k := remote_key(s)
				if k.key != "" and k.env == "":
					# Pasted key: hand it to the client through a process-local env var, so the
					# config (and every trace/replay written from it) holds only the name.
					var name := "NEON_BRASS_API_KEY_P%d" % (si + 1)
					OS.set_environment(name, str(k.key))
					base["api_key_env"] = name
				else:
					base["api_key_env"] = str(k.env) if str(k.env) != "" else s.key_env.text.strip_edges()
				base["provider"] = "anthropic" if base.model.begins_with("claude") else "openai_compat"
				base["max_think_ms"] = 30000
		if str(base.type) in ["llm", "remote_api"] and order_mode(s) != "benchmark":
			# Benchmark slots add nothing, so their configs stay as before (docs/orders.md).
			base["mode"] = order_mode(s)
			base["strategy"] = {"fields": order_fields(s), "notes": AiOrders.clean(s.order_notes.text, AiOrders.NOTES_MAX_CHARS)}
		c.append(base)
	var cfg := quick_config(f[0], f[1], c[0], c[1], int(_seed.value))
	if is_v2():   # v2 only: a v1 config carries no "ruleset" key (spec-v2 §1)
		cfg = as_v2(cfg, _maps[_map.selected] if _map.selected >= 0 and _map.selected < _maps.size() else "")
	else:
		cfg["map"] = _maps[_map.selected] if _map.selected >= 0 and _map.selected < _maps.size() else default_map()
	cfg["speed"] = [0.5, 1.0, 2.0, 4.0, 8.0][_speed.selected]
	return cfg

func _start() -> void:
	if not _downloads.is_empty():
		_refresh()
		return
	for s in _slots:
		if CONTROLLERS[s.ctrl.selected][1].type == "remote_api" and remote_key(s).key == "":
			_refresh()
			return
	# llama-server models already on disk but not served yet: launch them before the match.
	for s in _slots:
		var idx: int = s.model.selected
		if CONTROLLERS[s.ctrl.selected][1].type != "llm" or idx < 0 or idx >= _catalog.size():
			continue
		if str(_catalog[idx].backend) == "llama_server" and not _overrides.has(idx) and model_state(idx).get("downloaded", false):
			await _get_model(idx)
			if not is_inside_tree() or not _overrides.has(idx):
				_refresh()   # the slot shows why the server did not start
				return
	start.emit(build_config())

# ------------------------------------------------------------------ Get model (#29)
func _downloader() -> AiModelDownloader:
	var dl := AiModelDownloader.new()
	if ollama_url_override != "":
		dl.ollama_url = ollama_url_override
	if min_free_override >= 0:
		dl.min_free_after = min_free_override
	return dl

func _detect_backends() -> void:
	_backends = {}
	_refresh()
	var r: Dictionary = await _downloader().detect_backends()
	if not is_inside_tree():
		return
	_backends = r
	_model_state.clear()
	_sort_installed_first()
	_refresh()

## Installed models first (● in the list), then the ones that need a download, so nobody has to
## scroll the whole catalog to find what is already on disk. Ollama models that are installed but
## not in the catalog are added too. Choice indices change, so this runs only before any download.
func _sort_installed_first() -> void:
	if not _downloads.is_empty() or not _overrides.is_empty():
		return
	var known := {}
	for ch in _catalog:
		if str(ch.backend) == "ollama":
			known[str(ch.entry.get("ollama", ""))] = true
	var ol: Dictionary = _backends.get("ollama", {})
	var extra: Array = []
	for m in ol.get("models", []):
		var tag := str(m)
		if tag == "" or known.has(tag) or known.has(tag.trim_suffix(":latest")):
			continue
		known[tag] = true
		var url := ollama_url_override if ollama_url_override != "" else str(AiModelCatalog.DEFAULT_URLS.ollama)
		extra.append({"label": "%s · ollama" % tag, "extra": true, "backend": "ollama",
			"note": "%s @ %s · installed in Ollama, not in the benchmarked catalog (tool support is detected at match start)." % [tag, url],
			"controller": {"type": "llm", "backend": "ollama", "base_url": url, "model": tag},
			"entry": {"id": tag, "ollama": tag, "display_name": tag}})
	var prev: Array = []
	for s in _slots:
		prev.append(_catalog[s.model.selected] if s.model.selected >= 0 and s.model.selected < _catalog.size() else null)
	var installed: Array = []
	var rest: Array = []
	for ch in _catalog + extra:
		if _is_installed(ch):
			installed.append(ch)
		else:
			rest.append(ch)
	_catalog = installed + rest
	for si in _slots.size():
		var s: Dictionary = _slots[si]
		s.model.clear()
		for ch in _catalog:
			s.model.add_item(("● %s   (installed)" % ch.label) if _is_installed(ch) else ("    %s" % ch.label))
		var keep: int = _catalog.find(prev[si]) if s.model_touched and prev[si] != null else -1
		s.model.select(keep if keep >= 0 else 0)
		s.model_hint.text = ("● %d installed, listed first · %d more can be downloaded with Get model." % [installed.size(), rest.size()]) if not installed.is_empty() \
			else "No local models installed yet: pick one and press Get model."

func _is_installed(ch: Dictionary) -> bool:
	var e: Dictionary = ch.get("entry", {})
	if e.get("placeholder", false):
		return false
	match str(ch.get("backend", "ollama")):
		"ollama":
			var tag := str(e.get("ollama", ""))
			for m in _backends.get("ollama", {}).get("models", []):
				if str(m) == tag or str(m) == tag + ":latest":
					return true
		"llama_server":
			return AiModelCatalog.new().is_downloaded(e)
	return false

func model_state(idx: int) -> Dictionary:
	if _model_state.has(idx):
		return _model_state[idx]
	return _compute_state(idx)

## Installed/missing/unavailable for one catalog choice, from the detected backends.
func _compute_state(idx: int) -> Dictionary:
	if idx < 0 or idx >= _catalog.size():
		return {"status": "unavailable", "msg": ""}
	var ch: Dictionary = _catalog[idx]
	var e: Dictionary = ch.get("entry", {})
	var gb := float(e.get("size_gb", 0))
	if _backends.is_empty():
		return {"status": "checking", "msg": "Checking installed models…"}
	if e.get("placeholder", false):
		return {"status": "unavailable", "msg": "Placeholder: this fine-tune is not published yet."}
	match str(ch.get("backend", "ollama")):
		"ollama":
			var ol: Dictionary = _backends.get("ollama", {})
			if not ol.get("running", false):
				return {"status": "unavailable", "msg": "Ollama is installed but not running: start the Ollama app or run `ollama serve`, then reopen this screen." if ol.get("installed", false) else "Ollama not found: install it from ollama.com, or pick a llama-server entry."}
			var tag := str(e.get("ollama", ""))
			for m in ol.get("models", []):
				if str(m) == tag or str(m) == tag + ":latest":
					return {"status": "ready", "msg": "Installed in Ollama (%s)." % tag}
			return {"status": "missing", "msg": "Not installed: %.1f GB download, %s free." % [gb, _free_text(AiModelDownloader.ollama_models_dir())]}
		"llama_server":
			var ls: Dictionary = _backends.get("llama_server", {})
			if not ls.get("installed", false):
				return {"status": "unavailable", "msg": "llama-server not found: install llama.cpp (brew install llama.cpp), or pick an Ollama entry."}
			if AiModelCatalog.new().is_downloaded(e):
				if _overrides.has(idx):
					return {"status": "ready", "msg": "Downloaded; llama-server running at %s." % _overrides[idx].base_url}
				return {"status": "missing", "msg": "On disk. START launches llama-server with it (or press Start server now).", "downloaded": true}
			return {"status": "missing", "msg": "Not downloaded: %.1f GB from Hugging Face, %s free." % [gb, _free_text(AiModelCatalog.MODELS_DIR)]}
	return {"status": "unavailable", "msg": ""}

func _free_text(path: String) -> String:
	var f := AiModelDownloader.free_bytes(path)
	return "%.1f GB" % (f / 1e9) if f >= 0 else "unknown space"

func _show_model_state(s: Dictionary, idx: int) -> void:
	var st := model_state(idx)
	var status := str(st.status)
	s.get_status.text = str(st.get("msg", ""))
	s.get_status.add_theme_color_override("font_color", {"ready": Art.LIME, "error": Color(1, 0.45, 0.45), "unavailable": Art.AMBER}.get(status, Art.TEXT_DIM))
	s.bar.visible = status == "downloading"
	if status == "downloading" and float(st.get("total", 0)) > 0:
		s.bar.value = float(st.done) / float(st.total)
	s.get_btn.visible = status in ["missing", "downloading", "error"]
	s.get_btn.disabled = false
	if status == "downloading":
		s.get_btn.text = "Cancel"
	elif st.get("downloaded", false):
		s.get_btn.text = "Start server"
	else:
		s.get_btn.text = "Retry" if status == "error" else "Get model"

func _on_get_pressed(slot_i: int) -> void:
	var s: Dictionary = _slots[slot_i]
	var idx: int = s.model.selected
	if idx < 0 or idx >= _catalog.size():
		return
	if _downloads.has(idx):
		_downloads[idx].cancel()
		return
	_get_model(idx)

## Runs AiModelDownloader.ensure() for one catalog choice (Ollama pull, or GGUF download +
## llama-server). The downloader refuses when the disk would drop under 2 GB free.
func _get_model(idx: int) -> void:
	var ch: Dictionary = _catalog[idx]
	var e: Dictionary = ch.entry
	var backend := str(ch.backend)
	var dl := _downloader()
	_downloads[idx] = dl
	_model_state[idx] = {"status": "downloading", "msg": "Starting…", "done": 0, "total": 0}
	dl.progress.connect(func(_id: String, done: int, total: int, phase: String) -> void:
		if not is_inside_tree():
			return
		var txt := phase if phase != "" else "downloading"
		if total > 0:
			txt = "%s  %.2f / %.2f GB  (%d%%)" % [txt, done / 1e9, total / 1e9, int(100.0 * done / total)]
		_model_state[idx] = {"status": "downloading", "msg": txt, "done": done, "total": total}
		_refresh())
	_refresh()
	var cfg: Dictionary
	if backend == "llama_server" and AiModelCatalog.new().is_downloaded(e):
		_model_state[idx].msg = "Starting llama-server…"
		_refresh()
		var sv: Dictionary = await dl.spawn_llama_server(AiModelCatalog.new().local_gguf_path(e))
		cfg = AiModelCatalog.new().controller_config(str(e.id), "llama_server", sv.base_url) if sv.ok else {"error": sv.error}
		if sv.ok:
			cfg["server_pid"] = sv.pid
	else:
		cfg = await dl.ensure(e, backend)
	spawned_pids.append_array(dl.spawned_pids)
	if not is_inside_tree():
		return
	_downloads.erase(idx)
	if cfg.has("error"):
		var err := str(cfg.error)
		if dl.cancelled:
			err = "Cancelled." + (" Partial files are kept so the next try resumes." if backend == "llama_server" else "")
		_model_state[idx] = {"status": "error", "msg": err}
	else:
		if backend == "llama_server":
			_overrides[idx] = cfg
			_model_state.erase(idx)
		else:
			var ol: Dictionary = _backends.get("ollama", {})
			if ol.has("models"):
				ol.models.append(str(e.get("ollama", "")))
			_model_state.erase(idx)
	_refresh()
