class_name Hud
extends CanvasLayer
## In-match HUD: top bar (resources/pop/clock/speed), minimap, selection panel,
## command card, alerts, thinking panels, pause/help/menu and end-of-match screens.
## Emits `action(name, arg)` for GameScreen to turn into sim commands.

signal action(name: String, arg: Variant)

var overlay: WorldOverlay
var minimap: Minimap
var thinking: ThinkingPanel
var root: Control

var _res_label: RichTextLabel
var _clock: Label
var _speed: Label
var _pause_btn: Button
var _sel_panel: PanelContainer
var _sel_box: VBoxContainer
var _cmd_grid: GridContainer
var _cmd_title: Label
var _alerts: VBoxContainer
var _center: Control
var _end_panel: PanelContainer
var _help: PanelContainer
var _menu: PanelContainer
var _paused_label: Label
var _vision_label: Label
var _engine_note: Label
var _think_scroll: ScrollContainer
var _cmd_panel: PanelContainer
var _top_buttons: Array = []
var cinematic := false

const HELP_ROWS := [
	["L-click", "select", "drag", "box select (Shift adds)"],
	["R-click", "move / attack / gather", "dbl-click", "all of that type on screen"],
	["A", "attack-move, then click", "S", "stop"],
	["B / F", "build barracks / factory", "Q", "train (building selected)"],
	["R", "set rally point", "H", "hijack (Hacker infantry)"],
	["Ctrl+0-9", "set group", "0-9", "recall (twice: jump)"],
	[". (period)", "next idle worker", "Home", "jump to HQ"],
	["Space", "jump to last alert", "Alt", "show all health bars"],
	["WASD/arrows", "pan (edge / middle-drag)", "wheel", "zoom"],
	["minimap", "click: jump, R-click: move", "Tab", "thinking panels"],
	["P", "pause", "+ / -", "game speed"],
	["C", "spectate: follow action", "F2", "spectate: vision"],
	["F4", "hotseat: pass the seat", "", ""],
]
## Ruleset v2 additions to the F1 controls grid (docs/spec-v2.md).
const HELP_ROWS_V2 := [
	["E / T", "build depot / turret", "L / N", "build lab / sensor (Hackers)"],
	["V", "train a building's 2nd unit", "X", "sweep (Suits HQ), then click"],
	["J", "jam (Overclock tanks), then click", "", ""],
]

static func help_rows() -> Array:
	return HELP_ROWS + HELP_ROWS_V2 if GameData.is_v2() else HELP_ROWS

func build(world: WorldView, spectate: bool) -> void:
	layer = 5
	root = Control.new()
	root.set_anchors_preset(Control.PRESET_FULL_RECT)
	root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.theme = UiTheme.get_theme()
	add_child(root)
	overlay = WorldOverlay.new()
	overlay.world = world
	overlay.local_player = world.local_player
	root.add_child(overlay)
	_build_top(spectate)
	_build_bottom(world)
	_build_side()
	_build_alerts()
	_build_overlays()

# ------------------------------------------------------------------ top bar
func _build_top(spectate: bool) -> void:
	var bar := PanelContainer.new()
	bar.add_theme_stylebox_override("panel", UiTheme.box(Color(0.03, 0.035, 0.06, 0.92), Art.BRASS_DARK, 0, 0, 6))
	bar.set_anchors_preset(Control.PRESET_TOP_WIDE)
	bar.custom_minimum_size = Vector2(0, 44)
	root.add_child(bar)
	var h := HBoxContainer.new()
	h.add_theme_constant_override("separation", 16)
	bar.add_child(h)
	var logo := UiTheme.neon_label("NEON BRASS", UiTheme.FS_LOGO_SMALL, Art.MAGENTA)
	h.add_child(logo)
	_res_label = RichTextLabel.new()
	_res_label.bbcode_enabled = true
	_res_label.fit_content = true
	_res_label.scroll_active = false
	_res_label.autowrap_mode = TextServer.AUTOWRAP_OFF
	_res_label.custom_minimum_size = Vector2(600, 28)
	_res_label.add_theme_font_size_override("normal_font_size", UiTheme.FS_RESOURCES)
	_res_label.add_theme_font_size_override("bold_font_size", UiTheme.FS_RESOURCES)
	_res_label.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	h.add_child(_res_label)
	_vision_label = UiTheme.label("", UiTheme.FS_SMALL, Art.TEXT_DIM)
	h.add_child(_vision_label)
	_clock = UiTheme.label("00:00", UiTheme.FS_CLOCK, Art.TEXT)
	h.add_child(_clock)
	var b0 := UiTheme.button("–", func(): action.emit("speed_down", null), "Slower (-)")
	_top_buttons.append(b0)
	h.add_child(b0)
	_speed = UiTheme.label("1x", UiTheme.FS_SPEED, Art.CYAN)
	_speed.custom_minimum_size = Vector2(56, 0)
	_speed.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	h.add_child(_speed)
	var b1 := UiTheme.button("+", func(): action.emit("speed_up", null), "Faster (+)")
	_top_buttons.append(b1)
	h.add_child(b1)
	_pause_btn = UiTheme.button("❚❚", func(): action.emit("pause", null), "Pause (P)")
	h.add_child(_pause_btn)
	_top_buttons.append(_pause_btn)
	for b in [UiTheme.button("?", func(): toggle_help(), "Help (F1)"), UiTheme.button("☰", func(): toggle_menu(), "Menu (Esc)")]:
		_top_buttons.append(b)
		h.add_child(b)

func set_resources_text(bb: String) -> void:
	_res_label.text = bb

func set_clock(tick: int, speed: float, paused: bool) -> void:
	var s := tick / 20
	_clock.text = "%02d:%02d" % [s / 60, s % 60]
	_speed.text = _fmt_speed(speed)
	_pause_btn.text = "▶" if paused else "❚❚"
	_paused_label.visible = paused and not cinematic

func set_vision_text(t: String) -> void:
	_vision_label.text = t

# ------------------------------------------------------------------ bottom
func _build_bottom(world: WorldView) -> void:
	var bottom := HBoxContainer.new()
	bottom.set_anchors_preset(Control.PRESET_BOTTOM_WIDE)
	bottom.offset_top = -252
	bottom.offset_left = 8
	bottom.offset_right = -8
	bottom.offset_bottom = -8
	bottom.add_theme_constant_override("separation", 8)
	bottom.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(bottom)
	var mm_panel := PanelContainer.new()
	mm_panel.add_theme_stylebox_override("panel", UiTheme.panel())
	bottom.add_child(mm_panel)
	minimap = Minimap.new()
	minimap.custom_minimum_size = Vector2(212, 212)
	mm_panel.add_child(minimap)
	minimap.setup(world)
	_sel_panel = PanelContainer.new()
	_sel_panel.add_theme_stylebox_override("panel", UiTheme.panel())
	_sel_panel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_sel_panel.custom_minimum_size = Vector2(520, 0)
	bottom.add_child(_sel_panel)
	_sel_box = VBoxContainer.new()
	_sel_panel.add_child(_sel_box)
	var cmd_panel := PanelContainer.new()
	_cmd_panel = cmd_panel
	cmd_panel.add_theme_stylebox_override("panel", UiTheme.panel())
	cmd_panel.custom_minimum_size = Vector2(372, 0)
	bottom.add_child(cmd_panel)
	var cv := VBoxContainer.new()
	cmd_panel.add_child(cv)
	_cmd_title = UiTheme.label("COMMANDS", UiTheme.FS_SMALL, Art.TEXT_DIM)
	cv.add_child(_cmd_title)
	_cmd_grid = GridContainer.new()
	_cmd_grid.columns = 3
	_cmd_grid.add_theme_constant_override("h_separation", 6)
	_cmd_grid.add_theme_constant_override("v_separation", 6)
	cv.add_child(_cmd_grid)
	# spacer to keep panels from stealing clicks above them
	_engine_note = UiTheme.label("", UiTheme.FS_SMALL, Art.TEXT_DIM)
	_engine_note.set_anchors_preset(Control.PRESET_BOTTOM_LEFT)
	_engine_note.position = Vector2(12, -278)
	_engine_note.offset_top = -278
	_engine_note.offset_bottom = -258
	root.add_child(_engine_note)

## Broadcast/video layout: world + top bar + minimap + thinking panels; no command UI.
func set_cinematic(on: bool) -> void:
	cinematic = on
	_sel_panel.visible = not on
	_cmd_panel.visible = not on
	for b in _top_buttons:
		b.visible = not on
	_think_scroll.offset_bottom = -8 if on else -266
	_think_scroll.vertical_scroll_mode = ScrollContainer.SCROLL_MODE_SHOW_NEVER if on else ScrollContainer.SCROLL_MODE_AUTO
	_engine_note.visible = not on
	if on:
		for c in _alerts.get_children():
			c.queue_free()

func hide_end() -> void:
	_end_panel.visible = false

func set_engine_note(t: String) -> void:
	_engine_note.text = t

var _debug: Label
func toggle_debug() -> void:
	if _debug == null:
		_debug = UiTheme.label("", UiTheme.FS_SMALL, Art.LIME)
		_debug.position = Vector2(12, 48)
		root.add_child(_debug)
		_debug.visible = false
	_debug.visible = not _debug.visible

func debug_visible() -> bool:
	return _debug != null and _debug.visible

func set_debug(t: String) -> void:
	_debug.text = t

## Selection panel contents. info: {title, subtitle, hp, max_hp, lines:[String], queue:[{label, frac}], groups:[{label,count,color}]}
func set_selection(info: Dictionary) -> void:
	for c in _sel_box.get_children():
		c.queue_free()
	if info.is_empty():
		_sel_box.add_child(UiTheme.label("Nothing selected", UiTheme.FS_BODY, Art.TEXT_DIM))
		_sel_box.add_child(UiTheme.label("Left-click or drag to select.  Right-click to command.  F1 for controls.", UiTheme.FS_SMALL, Art.TEXT_DIM))
		return
	var head := HBoxContainer.new()
	_sel_box.add_child(head)
	var col: Color = info.get("color", Art.CYAN)
	head.add_child(UiTheme.neon_label(str(info.get("title", "")), UiTheme.FS_SEL_TITLE, col))
	var sub := UiTheme.label("   " + str(info.get("subtitle", "")), UiTheme.FS_SMALL, Art.TEXT_DIM)
	head.add_child(sub)
	if info.has("max_hp"):
		var hpb := ProgressBar.new()
		hpb.max_value = maxi(1, int(info.max_hp))
		hpb.value = int(info.get("hp", 0))
		hpb.show_percentage = false
		hpb.custom_minimum_size = Vector2(300, 10)
		hpb.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
		var fill := StyleBoxFlat.new()
		fill.bg_color = Color(0.3, 1.0, 0.45) if hpb.value > hpb.max_value * 0.5 else (Color(1, 0.8, 0.2) if hpb.value > hpb.max_value * 0.25 else Color(1, 0.25, 0.25))
		hpb.add_theme_stylebox_override("fill", fill)
		hpb.add_theme_stylebox_override("background", UiTheme.box(Color(0.1, 0.1, 0.12), Color(0, 0, 0), 0, 2, 0))
		_sel_box.add_child(hpb)
		_sel_box.add_child(UiTheme.label("HP %d / %d" % [int(info.hp), int(info.max_hp)], UiTheme.FS_SMALL, Art.TEXT_DIM))
	for l in info.get("lines", []):   # String, or {text, color} (plain-language state)
		_sel_box.add_child(UiTheme.label(str(l.text), UiTheme.FS_SEL_LINE, l.color) if l is Dictionary else UiTheme.label(str(l), UiTheme.FS_SEL_LINE, Art.TEXT))
	var q: Array = info.get("queue", [])
	if not q.is_empty():
		var qh := HBoxContainer.new()
		qh.add_child(UiTheme.label("Queue:", UiTheme.FS_SMALL, Art.TEXT_DIM))
		for i in q.size():
			var item: Dictionary = q[i]
			# v2 items may carry their own cancel index (research is cancel index 0), a tooltip,
			# enabled=false and show_frac; v1 items have none of these keys
			var ci := int(item.get("cancel", i))
			var b := UiTheme.button(str(item.label), func(): action.emit("cancel", ci), str(item.get("tooltip", "Click to cancel (refund)")))
			b.add_theme_font_size_override("font_size", UiTheme.FS_QUEUE)
			# this panel is rebuilt every 0.2 s: act on press, or a press and release that straddle
			# a rebuild land on two different buttons and the click is lost
			b.action_mode = BaseButton.ACTION_MODE_BUTTON_PRESS
			if (i == 0 or bool(item.get("show_frac", false))) and item.has("frac"):
				b.text = "%s %d%%" % [item.label, int(float(item.frac) * 100)]
			b.disabled = not bool(item.get("enabled", true))
			qh.add_child(b)
		_sel_box.add_child(qh)
	var groups: Array = info.get("groups", [])
	if not groups.is_empty():
		var gh := HFlowContainer.new()
		for g in groups:
			var b := UiTheme.button("%s ×%d" % [g.label, g.count], func(): action.emit("select_type", g.type), "Select only these")
			b.action_mode = BaseButton.ACTION_MODE_BUTTON_PRESS   # rebuilt every 0.2 s (see the queue)
			b.add_theme_color_override("font_color", g.get("color", Art.TEXT))
			gh.add_child(b)
		_sel_box.add_child(gh)

## Command card: [{id, label, hotkey, enabled, tooltip}]
var commands: Array = []        # the card as last set (dev checks read it)
func set_commands(title: String, cmds: Array) -> void:
	commands = cmds
	_cmd_title.text = title
	for c in _cmd_grid.get_children():
		c.queue_free()
	# v2 cards can hold up to 12 commands (6 builds, 6 research, abilities). The panel fits three
	# rows of the normal 112x56 buttons, so past 6 commands v2 switches to 112x44 buttons with two
	# fixed lines (name; cost or why it's disabled + hotkey), four rows of three. Lines never wrap
	# (too long: "…"; the tooltip has the full text), so no row can grow. v1 is unchanged.
	var v2 := GameData.is_v2()
	var compact := v2 and cmds.size() > 6
	for c in cmds:
		var hk := str(c.get("hotkey", ""))
		var on := bool(c.get("enabled", true))
		var txt := "%s\n[%s]" % [c.label, hk] if hk != "" else str(c.label)
		var b := UiTheme.button("" if compact else txt, func(): action.emit(str(c.id), c.get("arg", null)), str(c.get("tooltip", "")))
		b.disabled = not on
		if compact:
			b.custom_minimum_size = Vector2(112, 44)
			b.clip_contents = true
			var parts := str(c.label).split("\n")
			var status := " ".join(parts.slice(1)) + ("  [%s]" % hk if hk != "" and on else "")   # disabled: the reason only
			var vb := VBoxContainer.new()
			vb.mouse_filter = Control.MOUSE_FILTER_IGNORE
			vb.alignment = BoxContainer.ALIGNMENT_CENTER
			vb.add_theme_constant_override("separation", -3)
			vb.add_child(_cmd_line(parts[0], UiTheme.FS_CMD - 2, Art.TEXT if on else Art.TEXT_DIM))
			if status.strip_edges() != "":
				vb.add_child(_cmd_line(status.strip_edges(), UiTheme.FS_CMD - 4, Art.TEXT_DIM if on else Color(1.0, 0.5, 0.45)))
			b.add_child(vb)
			vb.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT, Control.PRESET_MODE_MINSIZE, 3)
		else:
			b.custom_minimum_size = Vector2(112, 56)
			b.add_theme_font_size_override("font_size", UiTheme.FS_CMD)
			if v2:   # a reason line ("needs Drone Wing") wraps instead of widening the column
				b.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
				b.clip_text = true
		_cmd_grid.add_child(b)

## One fixed line of a compact (v2) command button.
func _cmd_line(text: String, size: int, color: Color) -> Label:
	var l := UiTheme.label(text, size, color)
	l.clip_text = true
	l.text_overrun_behavior = TextServer.OVERRUN_TRIM_ELLIPSIS
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return l

# ------------------------------------------------------------------ thinking (right side)
func _build_side() -> void:
	_think_scroll = ScrollContainer.new()
	_think_scroll.set_anchors_preset(Control.PRESET_RIGHT_WIDE)
	_think_scroll.offset_left = -420
	_think_scroll.offset_right = -8
	_think_scroll.offset_top = 48
	_think_scroll.offset_bottom = -266
	_think_scroll.horizontal_scroll_mode = ScrollContainer.SCROLL_MODE_DISABLED
	_think_scroll.mouse_filter = Control.MOUSE_FILTER_PASS
	root.add_child(_think_scroll)
	thinking = ThinkingPanel.new()
	thinking.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	_think_scroll.add_child(thinking)

func thinking_visible() -> bool:
	return _think_scroll.visible and not thinking.cards.is_empty()

func toggle_thinking() -> void:
	_think_scroll.visible = not _think_scroll.visible

# ------------------------------------------------------------------ alerts
func _build_alerts() -> void:
	_alerts = VBoxContainer.new()
	_alerts.set_anchors_preset(Control.PRESET_CENTER_TOP)
	_alerts.offset_top = 124   # below the per-player goal chips (GoalStrip)
	_alerts.offset_left = -300
	_alerts.offset_right = 300
	_alerts.alignment = BoxContainer.ALIGNMENT_BEGIN
	_alerts.mouse_filter = Control.MOUSE_FILTER_IGNORE
	root.add_child(_alerts)

var _recent_alerts := {}
## true when alert(text) would show now (not a repeat still on screen)
func alert_is_new(text: String) -> bool:
	return Time.get_ticks_msec() - int(_recent_alerts.get(text, -100000)) >= 4000

func alert(text: String, color: Color = Art.AMBER, secs: float = 3.0) -> void:
	var now := Time.get_ticks_msec()
	if now - int(_recent_alerts.get(text, -100000)) < 4000:
		return   # same alert still on screen
	_recent_alerts[text] = now
	var l := UiTheme.neon_label(text, UiTheme.FS_ALERT, color)
	l.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_alerts.add_child(l)
	if _alerts.get_child_count() > 4:
		_alerts.get_child(0).queue_free()
	var tw := l.create_tween()
	tw.tween_interval(secs)
	tw.tween_property(l, "modulate:a", 0.0, 0.6)
	tw.tween_callback(l.queue_free)

# ------------------------------------------------------------------ overlays
func _build_overlays() -> void:
	_paused_label = UiTheme.neon_label("PAUSED", 46, Art.CYAN)
	_paused_label.set_anchors_preset(Control.PRESET_CENTER)
	_paused_label.offset_left = -120
	_paused_label.offset_right = 120
	_paused_label.offset_top = -160
	_paused_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_paused_label.visible = false
	root.add_child(_paused_label)
	_help = _center_panel(800, 600)
	var hv := VBoxContainer.new()
	hv.add_theme_constant_override("separation", 8)
	_help.add_child(hv)
	var hh := HBoxContainer.new()
	hh.add_child(UiTheme.neon_label("CONTROLS", UiTheme.FS_HEADING, Art.CYAN))
	var hint := UiTheme.label("   F1 / Esc to close", UiTheme.FS_SMALL, Art.TEXT_DIM)
	hint.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hh.add_child(hint)
	hv.add_child(hh)
	hv.add_child(ObjectiveCard.legend_box(false, 13))
	var grid := GridContainer.new()
	grid.columns = 4
	grid.add_theme_constant_override("h_separation", 14)
	grid.add_theme_constant_override("v_separation", 5)
	hv.add_child(grid)
	for row in help_rows():
		for i in 2:
			var k := UiTheme.label(str(row[i * 2]), UiTheme.FS_HELP, Art.AMBER)
			k.add_theme_font_override("font", UiTheme.bold_font())
			k.custom_minimum_size = Vector2(112, 0)
			k.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
			grid.add_child(k)
			var d := UiTheme.label(str(row[i * 2 + 1]), UiTheme.FS_HELP, Art.TEXT)
			d.custom_minimum_size = Vector2(240, 0)
			grid.add_child(d)
	var tip_text := "Workers: B barracks / F factory, then click a lit spot (Shift keeps placing).\nBuildings: Q trains, right-click sets rally. Pending orders (A, R) also accept a minimap click."
	if GameData.is_v2():
		tip_text = "Workers: B/F/E/T/L/N build; a turret must sit inside a ring near your HQ or a depot.\nLab: click a research; one doctrine per game. Masts: park army units beside one to capture it."
	var tip := UiTheme.label(tip_text, UiTheme.FS_SMALL, Art.TEXT_DIM)
	hv.add_child(tip)
	hv.add_child(UiTheme.button("Close", func(): _help.visible = false))
	_menu = _center_panel(380, 300)
	var mv := VBoxContainer.new()
	mv.add_theme_constant_override("separation", 10)
	_menu.add_child(mv)
	mv.add_child(UiTheme.neon_label("MENU", UiTheme.FS_HEADING, Art.MAGENTA))
	mv.add_child(UiTheme.button("Resume", func(): toggle_menu()))
	mv.add_child(UiTheme.button("Controls", func(): _menu.visible = false; toggle_help()))
	mv.add_child(UiTheme.button("Surrender / Quit to menu", func(): action.emit("quit_to_menu", null)))
	mv.add_child(UiTheme.button("Exit game", func(): action.emit("exit", null)))
	_end_panel = _center_panel(600, 340)

func _center_panel(w: float, h: float) -> PanelContainer:
	var p := PanelContainer.new()
	p.add_theme_stylebox_override("panel", UiTheme.panel(Art.CYAN.darkened(0.4)))
	p.set_anchors_preset(Control.PRESET_CENTER)
	p.offset_left = -w * 0.5
	p.offset_right = w * 0.5
	p.offset_top = -h * 0.5 - 60
	p.offset_bottom = h * 0.5 - 60
	p.grow_horizontal = Control.GROW_DIRECTION_BOTH   # grow evenly if the content needs more room
	p.grow_vertical = Control.GROW_DIRECTION_BOTH
	p.visible = false
	root.add_child(p)
	return p

func toggle_help() -> void:
	_help.visible = not _help.visible

func toggle_menu() -> void:
	_menu.visible = not _menu.visible

func any_modal_open() -> bool:
	return _help.visible or _menu.visible or _end_panel.visible

func close_modals() -> bool:
	if _help.visible or _menu.visible:
		_help.visible = false
		_menu.visible = false
		return true
	return false

func show_end(title: String, color: Color, lines: Array) -> void:
	for c in _end_panel.get_children():
		c.queue_free()
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 10)
	v.alignment = BoxContainer.ALIGNMENT_CENTER
	_end_panel.add_child(v)
	var t := UiTheme.neon_label(title, 52, color)
	t.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	v.add_child(t)
	for l in lines:
		var ll := UiTheme.label(str(l), UiTheme.FS_END_LINE, Art.TEXT)
		ll.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
		v.add_child(ll)
	var hb := HBoxContainer.new()
	hb.alignment = BoxContainer.ALIGNMENT_CENTER
	hb.add_theme_constant_override("separation", 12)
	hb.add_child(UiTheme.button("Keep watching", func(): _end_panel.visible = false))
	hb.add_child(UiTheme.button("Rematch", func(): action.emit("rematch", null)))
	hb.add_child(UiTheme.button("Main menu", func(): action.emit("quit_to_menu", null)))
	v.add_child(hb)
	_end_panel.visible = true
	_end_panel.modulate.a = 0.0
	_end_panel.create_tween().tween_property(_end_panel, "modulate:a", 1.0, 0.8)

static func _fmt_speed(s: float) -> String:
	return ("%dx" % int(s)) if is_equal_approx(s, roundf(s)) else ("%.2fx" % s).replace("0x", "x").replace(".50x", ".5x")
