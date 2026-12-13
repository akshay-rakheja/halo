class_name UiTheme
extends RefCounted
## Neon/brass UI theme built in code. Body text is Chakra Petch (font.body), titles of
## TITLE_MIN px and up are Audiowide (font.display_alt), mono is JetBrains Mono (font.mono).

## Font sizes per text role, in the 1600x900 design space (#33). Use these, not literals.
const FS_BODY := 17          # theme default: labels, body text
const FS_SMALL := 14         # secondary text, hints, footers, version (never go smaller)
const FS_TOOLTIP := 16
const FS_BUTTON := 17        # generic buttons
const FS_MENU_BUTTON := 22   # main menu buttons
const FS_CMD := 15           # command-card buttons
const FS_QUEUE := 14         # production queue buttons
const FS_HELP := 16          # F1 controls grid (keys in SemiBold)
const FS_RESOURCES := 19     # HUD resource line
const FS_CLOCK := 20
const FS_SPEED := 18
const FS_MONO := 15          # credits, logs, thinking text
const FS_ALERT := 19         # HUD alerts (neon, body bold)
const FS_SEL_TITLE := 20     # selection panel title (neon, body bold)
const FS_SEL_LINE := 16      # selection panel stat lines
const FS_LOGO_SMALL := 20    # HUD logo
const FS_HEADING := 24       # panel headings (CONTROLS, MENU, errors)
const FS_SUBTITLE := 22      # menu subtitle
const FS_END_LINE := 18      # end-of-match summary lines
const FS_TAGLINE := 16       # main menu tagline
const TITLE_MIN := 28        # neon labels at this size and up use the display face + full glow

const TEXT_DISABLED := Color(0.55, 0.57, 0.65)

static var _theme: Theme

static func body_font() -> Font:
	var f := Art.font("font.body")
	return f if f else Art.font("font.display", 500)

static func bold_font() -> Font:
	var f := Art.font("font.body_bold")
	return f if f else body_font()

static func mono_font() -> Font:
	return Art.font("font.mono")

static func get_theme() -> Theme:
	if _theme:
		return _theme
	var t := Theme.new()
	var f := body_font()
	if f:
		t.default_font = f
	t.default_font_size = FS_BODY
	var bf := bold_font()
	if bf:
		t.set_font("bold_font", "RichTextLabel", bf)
	var mf := mono_font()
	if mf:
		t.set_font("mono_font", "RichTextLabel", mf)
	t.set_font_size("font_size", "Button", FS_BUTTON)
	t.set_font_size("font_size", "TooltipLabel", FS_TOOLTIP)
	t.set_color("font_color", "Label", Art.TEXT)
	t.set_color("font_color", "Button", Art.TEXT)
	t.set_color("font_hover_color", "Button", Color(1, 1, 1))
	t.set_color("font_pressed_color", "Button", Art.CYAN)
	t.set_color("font_disabled_color", "Button", TEXT_DISABLED)
	t.set_stylebox("normal", "Button", box(Color(0.07, 0.08, 0.12, 0.95), Art.BRASS_DARK, 1, 4))
	t.set_stylebox("hover", "Button", box(Color(0.1, 0.12, 0.18, 0.95), Art.CYAN, 1, 4))
	t.set_stylebox("pressed", "Button", box(Color(0.05, 0.15, 0.2, 0.95), Art.CYAN, 2, 4))
	t.set_stylebox("disabled", "Button", box(Color(0.05, 0.05, 0.07, 0.9), Color(0.2, 0.2, 0.25), 1, 4))
	t.set_stylebox("focus", "Button", box(Color(0, 0, 0, 0), Art.CYAN, 1, 4))
	t.set_stylebox("panel", "Panel", panel())
	t.set_stylebox("panel", "PanelContainer", panel())
	t.set_stylebox("normal", "OptionButton", box(Color(0.07, 0.08, 0.12, 0.95), Art.BRASS_DARK, 1, 4))
	t.set_stylebox("hover", "OptionButton", box(Color(0.1, 0.12, 0.18, 0.95), Art.CYAN, 1, 4))
	t.set_stylebox("pressed", "OptionButton", box(Color(0.05, 0.15, 0.2, 0.95), Art.CYAN, 1, 4))
	t.set_stylebox("normal", "LineEdit", box(Color(0.03, 0.035, 0.06, 0.95), Art.BRASS_DARK, 1, 3))
	t.set_stylebox("focus", "LineEdit", box(Color(0.03, 0.035, 0.06, 0.95), Art.CYAN, 1, 3))
	t.set_stylebox("normal", "RichTextLabel", StyleBoxEmpty.new())
	t.set_stylebox("panel", "PopupMenu", box(Color(0.05, 0.06, 0.09, 0.98), Art.CYAN, 1, 3))
	t.set_stylebox("panel", "TooltipPanel", box(Color(0.03, 0.035, 0.06, 0.97), Art.BRASS, 1, 3))
	t.set_color("font_color", "TooltipLabel", Art.TEXT)
	t.set_stylebox("grabber_area", "HSlider", box(Art.CYAN * 0.6, Art.CYAN, 0, 2))
	t.set_stylebox("slider", "HSlider", box(Color(0.1, 0.1, 0.15), Art.BRASS_DARK, 1, 2))
	_style_checkbox(t)
	_theme = t
	return t

static func box(bg: Color, border: Color, bw: int = 1, radius: int = 4, pad: float = 6.0) -> StyleBoxFlat:
	var s := StyleBoxFlat.new()
	s.bg_color = bg
	s.border_color = border
	s.set_border_width_all(bw)
	s.set_corner_radius_all(radius)
	s.content_margin_left = pad + 2
	s.content_margin_right = pad + 2
	s.content_margin_top = pad
	s.content_margin_bottom = pad
	return s

static func panel(accent: Color = Art.BRASS_DARK) -> StyleBoxFlat:
	var s := box(Art.PANEL_BG, accent, 1, 6, 8)
	s.shadow_color = Color(0, 0, 0, 0.5)
	s.shadow_size = 6
	return s

## CheckBox: no button frame (so toggles don't look like buttons), light text, visible
## unchecked box drawn in code (the default icon is dark-on-dark).
static func _style_checkbox(t: Theme) -> void:
	var empty := StyleBoxEmpty.new()
	empty.content_margin_left = 2
	empty.content_margin_right = 4
	empty.content_margin_top = 4
	empty.content_margin_bottom = 4
	for st in ["normal", "pressed", "hover", "hover_pressed", "disabled", "focus"]:
		t.set_stylebox(st, "CheckBox", empty)
	t.set_color("font_color", "CheckBox", Art.TEXT)
	t.set_color("font_hover_color", "CheckBox", Color(1, 1, 1))
	t.set_color("font_pressed_color", "CheckBox", Art.TEXT)
	t.set_color("font_hover_pressed_color", "CheckBox", Color(1, 1, 1))
	t.set_color("font_disabled_color", "CheckBox", TEXT_DISABLED)
	t.set_constant("h_separation", "CheckBox", 10)
	t.set_icon("unchecked", "CheckBox", _check_icon(false))
	t.set_icon("checked", "CheckBox", _check_icon(true))
	t.set_icon("unchecked_disabled", "CheckBox", _check_icon(false, true))
	t.set_icon("checked_disabled", "CheckBox", _check_icon(true, true))

static func _check_icon(on: bool, disabled: bool = false) -> Texture2D:
	const N := 22
	var img := Image.create(N, N, false, Image.FORMAT_RGBA8)
	img.fill(Color(0, 0, 0, 0))
	var border := TEXT_DISABLED.darkened(0.3) if disabled else (Art.CYAN if on else Art.TEXT_DIM)
	var fill := Color(0.03, 0.035, 0.06, 0.95)
	for y in N:
		for x in N:
			var edge := x < 2 or y < 2 or x >= N - 2 or y >= N - 2
			img.set_pixel(x, y, border if edge else fill)
	if on:
		var c := border if disabled else Art.CYAN
		for y in range(6, N - 6):
			for x in range(6, N - 6):
				img.set_pixel(x, y, c)
	return ImageTexture.create_from_image(img)

static func label(text: String, size: int = FS_BODY, color: Color = Art.TEXT) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_font_size_override("font_size", size)
	l.add_theme_color_override("font_color", color)
	return l

## Neon sign label. TITLE_MIN px and up: display face with a full glow. Smaller: SemiBold body
## face with a glow scaled to the size, so small titles keep clean counters.
static func neon_label(text: String, size: int, color: Color) -> Label:
	var l := label(text, size, color.lightened(0.35))
	var big := size >= TITLE_MIN
	l.add_theme_color_override("font_shadow_color", Color(color.r, color.g, color.b, 0.7 if big else 0.55))
	l.add_theme_constant_override("shadow_offset_x", 0)
	l.add_theme_constant_override("shadow_offset_y", 0)
	l.add_theme_constant_override("shadow_outline_size", 10 if big else clampi(size / 6, 2, 4))
	var tf := Art.font("font.display_alt") if big else bold_font()
	if tf:
		l.add_theme_font_override("font", tf)
	return l

static func button(text: String, cb: Callable, tooltip: String = "") -> Button:
	var b := Button.new()
	b.text = text
	b.tooltip_text = tooltip
	b.focus_mode = Control.FOCUS_NONE
	if cb.is_valid():
		b.pressed.connect(cb)
	b.pressed.connect(func(): AudioManager.ui("ui.click"))
	return b

static var _cursor_id := ""

## Set the arrow cursor from an ASSETS cursor id (ui.cursor.*); falls back to default.
static func set_cursor(id: String) -> void:
	if id == _cursor_id:
		return
	_cursor_id = id
	var tex := Art.texture(id)
	if tex == null:
		tex = Art.texture("ui.cursor.default")
		id = "ui.cursor.default"
	if tex == null:
		Input.set_custom_mouse_cursor(null)
		return
	var hs: Array = Art.entry(id).get("hotspot", [0, 0])
	Input.set_custom_mouse_cursor(tex, Input.CURSOR_ARROW, Vector2(hs[0], hs[1]))
