class_name ObjectiveCard
extends PanelContainer
## Match-start "how this game works" card (#31, #33 item 5 R7): four icon rows explaining
## brass -> buildings -> army -> destroy the HQ. Stays ~9 s or until any click / key, never
## blocks input (mouse filter ignore; it only listens). Not shown in replays or video runs
## (it frees itself as soon as the HUD goes cinematic). legend_box() is reused by the F1 panel.

const SHOW_SECS := 9.0

var hud: Hud
var _t := 0.0
var _closing := false

## [icon id, text] rows; spectate swaps the controls row for a viewer's legend.
static func rows(spectate: bool) -> Array:
	var r := [
		["ui.icon.resource.brass", "Workers mine BRASS from the glowing nodes and carry it to the HQ (+N pops up)."],
		["ui.icon.build", "Brass buys a barracks (trains infantry), then a factory (trains tanks)."],
		["ui.icon.attack", "Armies attack in waves. Destroy the enemy HQ to win."],
	]
	if GameData.is_v2():   # ruleset v2: supply, tech and the mast race
		var vt := int(GameData.mast_rules().get("victory_ticks", 3600))
		r = [
			["ui.icon.resource.brass", "Workers mine BRASS and carry it to the HQ or a depot. Depots also add +10 population (max 60)."],
			["ui.icon.build", "Barracks and factory train the army; a lab researches upgrades and ONE doctrine per game."],
			["ui.icon.attack", ("Win by destroying the enemy HQ, or by holding most NEON MASTS for %s: park army units beside a mast to capture it." % GoalStrip._mmss(vt)) if vt > 0
				else "Destroy the enemy HQ to win. NEON MASTS pay brass and give vision: park army units beside one to capture it."],
		]
	if spectate:
		r.append(["ui.icon.info", "Cyan = P1, magenta = P2. Top-left: what each side is working toward. Click anything to see what it is doing."])
	else:
		r.append(["ui.icon.info", "Select a worker and press B to build. Top-left tells you what to do next. F1: all controls."])
	return r

static func legend_box(spectate: bool, size: int = 15) -> VBoxContainer:
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 6)
	v.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for row in rows(spectate):
		var h := HBoxContainer.new()
		h.add_theme_constant_override("separation", 10)
		h.mouse_filter = Control.MOUSE_FILTER_IGNORE
		var tex := IntentOverlay.icon_tex(str(row[0]))
		if tex:
			var tr := TextureRect.new()
			tr.texture = tex
			tr.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
			tr.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
			tr.custom_minimum_size = Vector2(size * 2, size * 2)
			tr.mouse_filter = Control.MOUSE_FILTER_IGNORE
			if str(row[0]) != "ui.icon.resource.brass":
				tr.modulate = Art.AMBER
			h.add_child(tr)
		var l := UiTheme.label(str(row[1]), size, Art.TEXT)
		l.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
		l.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		l.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
		h.add_child(l)
		v.add_child(h)
	return v

func setup(p_hud: Hud, spectate: bool) -> void:
	hud = p_hud
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_theme_stylebox_override("panel", UiTheme.panel(Art.CYAN.darkened(0.3)))
	set_anchors_preset(Control.PRESET_CENTER)
	offset_left = -330
	offset_right = 330
	offset_top = 10           # lower half of the view: keeps the bases at screen centre visible
	offset_bottom = 190
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 10)
	v.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(v)
	var head := HBoxContainer.new()
	head.mouse_filter = Control.MOUSE_FILTER_IGNORE
	head.add_child(UiTheme.neon_label("HOW IT WORKS", 22, Art.CYAN))
	var hint := UiTheme.label("click to close · F1 shows this again", 13, Art.TEXT_DIM)
	hint.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	hint.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	head.add_child(hint)
	v.add_child(head)
	v.add_child(legend_box(spectate, 16))
	modulate.a = 0.0
	create_tween().tween_property(self, "modulate:a", 1.0, 0.4)

func _process(delta: float) -> void:
	if hud and hud.cinematic:
		queue_free()
		return
	_t += delta
	if _t > SHOW_SECS:
		close()

func _input(event: InputEvent) -> void:
	if _t > 0.5 and ((event is InputEventMouseButton and event.pressed) or (event is InputEventKey and event.pressed)):
		close()

func close() -> void:
	if _closing:
		return
	_closing = true
	var tw := create_tween()
	tw.tween_property(self, "modulate:a", 0.0, 0.4)
	tw.tween_callback(queue_free)
