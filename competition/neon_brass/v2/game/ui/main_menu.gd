class_name MainMenu
extends Control
## Title screen over a slowly drifting night-city backdrop.
## Emits start(config) for Quick Battle / Spectate; opens MatchSetup, Credits, Settings.

signal start(config: Dictionary)
signal quit

var _backdrop: Node3D
var _pages: Control
var _main: VBoxContainer
var _t := 0.0

func _ready() -> void:
	set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	theme = UiTheme.get_theme()
	_build_backdrop()
	var shade := ColorRect.new()
	shade.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	shade.color = Color(0.0, 0.0, 0.03, 0.35)
	shade.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(shade)
	_pages = Control.new()
	_pages.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	_pages.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(_pages)
	_build_main()
	for a in OS.get_cmdline_user_args():
		if a.begins_with("--menu-page="):
			match a.substr(12):
				"setup": _open_setup(false)
				"spectate": _open_setup(true)
				"credits": _open_credits()
				"settings": _open_settings()
	AudioManager.music("menu")
	AudioManager.ambience(["city"])

func _build_backdrop() -> void:
	var map := SimFactory.backdrop_map()
	var w := WorldView.new()
	add_child(w)
	w.setup(map, ["hackers", "suits"], -1, false)
	w.cam.edge_scroll = false
	w.cam.keys_enabled = false
	w.cam.set_process_unhandled_input(false)
	w.cam.pitch_deg = 38.0
	w.cam._target_dist = 30.0
	w.cam.dist = 30.0
	w.cam.focus(Vector2(20, 26))
	_backdrop = w

func _process(delta: float) -> void:
	_t += delta
	if _backdrop:
		var w := _backdrop as WorldView
		w.cam.position = Vector3(32 + sin(_t * 0.05) * 18.0, 0, 34 + cos(_t * 0.04) * 12.0)

func _clear_page() -> void:
	for c in _pages.get_children():
		c.queue_free()

func _build_main() -> void:
	_clear_page()
	var grad := Gradient.new()
	# dark behind the title, tagline and buttons; fades out past them (tagline contrast, #33)
	grad.offsets = PackedFloat32Array([0.0, 0.6, 1.0])
	grad.colors = PackedColorArray([Color(0.0, 0.0, 0.03, 0.9), Color(0.0, 0.0, 0.03, 0.72), Color(0.0, 0.0, 0.03, 0.0)])
	var gt := GradientTexture2D.new()
	gt.gradient = grad
	var tr := TextureRect.new()
	tr.texture = gt
	tr.set_anchors_preset(Control.PRESET_LEFT_WIDE)
	tr.offset_right = 980
	tr.stretch_mode = TextureRect.STRETCH_SCALE
	tr.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_pages.add_child(tr)
	var v := VBoxContainer.new()
	v.position = Vector2(110, 140)
	v.size = Vector2(560, 640)
	v.add_theme_constant_override("separation", 12)
	_pages.add_child(v)
	var title := UiTheme.neon_label("NEON BRASS", 78, Art.MAGENTA)
	v.add_child(title)
	var sub := UiTheme.neon_label("HACKERS  vs  CORPORATE SUITS", UiTheme.FS_SUBTITLE, Art.CYAN)
	v.add_child(sub)
	var tag := UiTheme.label("A steam-and-neon real-time strategy duel. Humans and AIs share one action space.", UiTheme.FS_TAGLINE, Art.TEXT)
	tag.autowrap_mode = TextServer.AUTOWRAP_WORD_SMART
	tag.custom_minimum_size = Vector2(560, 0)
	tag.add_theme_color_override("font_outline_color", Color(0, 0, 0, 0.85))
	tag.add_theme_constant_override("outline_size", 4)
	v.add_child(tag)
	var spacer := Control.new()
	spacer.custom_minimum_size = Vector2(0, 24)
	v.add_child(spacer)
	for item in [
		["Play", func(): _open_setup(false), "Set up a match: factions, controllers, models"],
		["Quick Battle", func(): start.emit(MatchSetup.quick_config("hackers", "suits")), "You (Hackers) vs scripted Suits"],
		["Spectate AI vs AI", func(): _open_setup(true), "Watch two AIs fight with live thinking panels"],
		["Settings", func(): _open_settings(), "Audio volumes, unit visuals"],
		["Credits", func(): _open_credits(), "Third-party assets and licences"],
		["Quit", func(): quit.emit(), ""],
	]:
		var b := UiTheme.button(item[0], item[1], item[2])
		b.custom_minimum_size = Vector2(340, 52)
		b.add_theme_font_size_override("font_size", UiTheme.FS_MENU_BUTTON)
		b.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
		v.add_child(b)
	var ver := UiTheme.label("v0.1 · Godot %s" % Engine.get_version_info().string, UiTheme.FS_SMALL, Art.TEXT_DIM)
	ver.set_anchors_preset(Control.PRESET_BOTTOM_RIGHT)
	ver.offset_left = -360
	ver.offset_top = -32
	ver.offset_right = -16
	ver.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
	_pages.add_child(ver)

func _back_button() -> Button:
	var b := UiTheme.button("‹ Back", func(): _build_main())
	b.custom_minimum_size = Vector2(130, 42)
	b.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	return b

func _open_setup(spectate: bool) -> void:
	_clear_page()
	var s := MatchSetup.new()
	s.spectate_preset = spectate
	s.start.connect(func(cfg): start.emit(cfg))
	s.back.connect(_build_main)
	_pages.add_child(s)

func _open_credits() -> void:
	_clear_page()
	var p := PanelContainer.new()
	p.add_theme_stylebox_override("panel", UiTheme.panel(Art.CYAN.darkened(0.4)))
	p.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	p.offset_left = 140
	p.offset_right = -140
	p.offset_top = 70
	p.offset_bottom = -70
	_pages.add_child(p)
	var v := VBoxContainer.new()
	p.add_child(v)
	v.add_child(UiTheme.neon_label("CREDITS", 34, Art.CYAN))
	var txt := RichTextLabel.new()
	txt.size_flags_vertical = Control.SIZE_EXPAND_FILL
	txt.add_theme_font_size_override("normal_font_size", UiTheme.FS_MONO)
	var mono := UiTheme.mono_font()
	if mono:
		txt.add_theme_font_override("normal_font", mono)
	txt.text = Credits.text()
	txt.selection_enabled = true
	v.add_child(txt)
	v.add_child(_back_button())

func _open_settings() -> void:
	_clear_page()
	var p := PanelContainer.new()
	p.add_theme_stylebox_override("panel", UiTheme.panel(Art.CYAN.darkened(0.4)))
	# sized by its content (grows both ways from the centre)
	p.custom_minimum_size = Vector2(580, 0)
	p.set_anchors_preset(Control.PRESET_CENTER)
	p.grow_horizontal = Control.GROW_DIRECTION_BOTH
	p.grow_vertical = Control.GROW_DIRECTION_BOTH
	_pages.add_child(p)
	var v := VBoxContainer.new()
	v.add_theme_constant_override("separation", 12)
	p.add_child(v)
	v.add_child(UiTheme.neon_label("SETTINGS", 30, Art.CYAN))
	for bus in ["Master", "Music", "SFX", "Ambience"]:
		var h := HBoxContainer.new()
		var l := UiTheme.label(bus, UiTheme.FS_BODY)
		l.custom_minimum_size = Vector2(130, 0)
		h.add_child(l)
		var sl := HSlider.new()
		sl.min_value = 0.0
		sl.max_value = 1.0
		sl.step = 0.05
		sl.value = AudioManager.get_volume(bus)
		sl.custom_minimum_size = Vector2(320, 28)
		sl.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		sl.value_changed.connect(func(val): AudioManager.set_volume(bus, val); Settings.save_value("audio", bus, val))
		h.add_child(sl)
		v.add_child(h)
	var cb := CheckBox.new()
	cb.text = "Units drawn with asset sprites (off = procedural 3D models)"
	cb.button_pressed = Art.use_unit_sprites
	cb.toggled.connect(func(on): Art.use_unit_sprites = on; Settings.save_value("render", "unit_sprites_v2", on))
	v.add_child(cb)
	var rain := CheckBox.new()
	rain.text = "Rain"
	rain.button_pressed = Settings.get_value("render", "rain", true)
	rain.toggled.connect(func(on): Settings.save_value("render", "rain", on); (_backdrop as WorldView).set_rain(on))
	v.add_child(rain)
	if Mats.rd:
		var look := CheckBox.new()
		look.text = "Illustrated night look: ink outlines, light pools, battle marks (applies from the next match)"
		look.button_pressed = Settings.get_value("render", "lookdev", true)
		look.toggled.connect(func(on): Settings.save_value("render", "lookdev", on); Look.reload())
		v.add_child(look)
	v.add_child(Settings.render_scale_row())
	v.add_child(_back_button())
