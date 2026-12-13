class_name GoalStrip
extends VBoxContainer
## Per-player "what is this side working toward" chips under the top bar (#33 item 5, R1).
## One line per player: workers, income per minute, current build goal, army status.
## Reads only MatchDriver.obs_cache and Sim.stats(); never touches the sim.
## Spectate shows both players; a human sees only their own side, worded as advice.

const ICON_PX := 18
const WINDOW_TICKS := 600     # income rate window (30 s of game time)

var _chips: Array = []        # RichTextLabel per row
var _samples := {}            # player -> Array of [tick, resources_gathered]

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_anchors_preset(Control.PRESET_TOP_LEFT)
	offset_left = 10
	offset_top = 46
	add_theme_constant_override("separation", 4)

func _chip() -> RichTextLabel:
	var pc := PanelContainer.new()
	pc.mouse_filter = Control.MOUSE_FILTER_IGNORE
	pc.add_theme_stylebox_override("panel", UiTheme.box(Color(0.03, 0.035, 0.06, 0.85), Art.BRASS_DARK, 1, 4, 4))
	pc.size_flags_horizontal = Control.SIZE_SHRINK_BEGIN
	add_child(pc)
	var l := RichTextLabel.new()
	l.bbcode_enabled = true
	l.fit_content = true
	l.scroll_active = false
	l.autowrap_mode = TextServer.AUTOWRAP_OFF
	l.mouse_filter = Control.MOUSE_FILTER_IGNORE
	l.add_theme_font_size_override("normal_font_size", 16)
	l.add_theme_font_size_override("bold_font_size", 16)
	pc.add_child(l)
	return l

## Called from GameScreen._update_resources (every 0.2 s).
func refresh(gs: GameScreen) -> void:
	var who: Array = [0, 1] if gs.spectate else [gs.local_player]
	# v2 maps with masts: one more chip, the mast race (owners + both hold timers)
	var mast_row := GameData.is_v2() and not (gs.driver.obs_cache[who[0]].get("masts", []) as Array).is_empty()
	var rows := who.size() + (1 if mast_row else 0)
	while _chips.size() < rows:
		_chips.append(_chip())
	for i in _chips.size():
		_chips[i].get_parent().visible = i < rows
	var tick := int(gs.sim.tick)
	var stats: Dictionary = gs.sim.stats() if gs.sim.has_method("stats") else {}
	for i in who.size():
		var p: int = who[i]
		var s: Dictionary = stats.get(p, stats.get(str(p), {}))
		var rate := _income(p, tick, int(s.get("resources_gathered", -1)))
		_chips[i].text = line(p, gs.driver.obs_cache[p], gs.factions[p], rate, gs.spectate)
	if mast_row:
		_chips[who.size()].text = mast_line(who[0], gs.driver.obs_cache[who[0]], gs.spectate)

## Brass gathered per minute over the last WINDOW_TICKS, or -1 while there is too little data.
func _income(p: int, tick: int, gathered: int) -> int:
	if gathered < 0:
		return -1
	var buf: Array = _samples.get(p, [])
	if not buf.is_empty() and int(buf[-1][0]) > tick:
		buf.clear()   # replay seek / restart
	if buf.is_empty() or int(buf[-1][0]) != tick:
		buf.append([tick, gathered])
	while buf.size() > 2 and int(buf[1][0]) <= tick - WINDOW_TICKS:
		buf.pop_front()
	_samples[p] = buf
	var span := tick - int(buf[0][0])
	if span < 100:
		return -1
	return (gathered - int(buf[0][1])) * 1200 / span

static func _icon(id: String, col: Color) -> String:
	var path := Art.path(id)
	if path == "":
		return ""
	return "[img=%dx%d color=#%s]%s[/img] " % [ICON_PX, ICON_PX, col.to_html(false), path]

static func _count(units: Array, pred: Callable) -> int:
	var n := 0
	for u in units:
		if u is Dictionary and pred.call(u):
			n += int(u.get("count", 1))
	return n

## One chip of BBCode for player p from its observation (pure; unit-testable).
static func line(p: int, o: Dictionary, fac: String, rate: int, spectate: bool) -> String:
	var own: Dictionary = o.get("own", {})
	var units: Array = own.get("units", [])
	var blds: Array = own.get("buildings", [])
	var brass := int(o.get("resources", {}).get("brass", 0))
	var team := Art.team_color(p)
	var tc := team.to_html(false)
	var dim := Art.TEXT_DIM.to_html(false)
	var amber := "ffc25a"
	var workers := _count(units, func(u): return str(u.get("type", "")) == "worker")
	var inf := _count(units, func(u): return str(u.get("type", "")) == "infantry")
	var tanks := _count(units, func(u): return str(u.get("type", "")) == "tank")
	var attacking := 0
	for u in units:
		if not (u is Dictionary) or str(u.get("type", "")) == "worker":
			continue
		if u.has("states"):
			attacking += int(u.states.get("attacking", 0))
		elif str(u.get("orders", "")) in ["attack", "attack_move"] or str(u.get("state", "")) == "attacking":
			attacking += 1
	var parts: PackedStringArray = []
	var head := "[color=#%s]P%d[/color]" % [tc, p + 1] if spectate else "[color=#%s]YOU[/color]" % tc
	parts.append(head)
	var eco := "[color=#e6ecff]%d[/color] [color=#%s]workers[/color]" % [workers, dim]
	if rate >= 0:
		eco += "  [color=#%s]+%d[/color] [color=#%s]brass/min[/color]" % [amber, rate, dim]
	parts.append(eco)
	var goal := _goal(blds, brass, fac, spectate)
	if GameData.is_v2():
		# v2 supply: a capped population needs a depot (+10, up to pop_max) before anything else
		var res: Dictionary = o.get("resources", {})
		var cap := int(res.get("pop_cap", 0))
		if cap > 0 and int(res.get("pop", 0)) >= cap and cap < int(res.get("pop_max", 60)) and not _has(blds, "depot", false, true):
			goal = "Population capped: build a [color=#9dff5a]%s[/color] (+%d pop)%s" % [GameData.display_name("depot", fac),
				int(GameData.stat("depot", fac, "pop_provided", 10)), "" if spectate else " — select a worker, press E"]
	parts.append(_icon("ui.icon.build", Art.LIME) + goal)
	# v2 armies have more types (anti-armour, siege, drones): count every non-worker type
	var extra := {}
	if GameData.is_v2():
		for u in units:
			var ut := str(u.get("type", "")) if u is Dictionary else ""
			if ut != "" and not ut in ["worker", "infantry", "tank"]:
				extra[ut] = int(extra.get(ut, 0)) + int(u.get("count", 1))
	var n_extra := 0
	for ut in extra:
		n_extra += int(extra[ut])
	if inf + tanks + n_extra > 0 or _has(blds, "barracks"):
		var army := _icon("ui.icon.attack", Color(1, 0.4, 0.4))
		if inf + tanks + n_extra == 0:
			army += "[color=#%s]No army yet[/color]" % dim
		elif attacking > 0:
			army += "[color=#ff6a6a]Attacking[/color] with %d" % (inf + tanks + n_extra)
		else:
			var mix: PackedStringArray = []
			if inf > 0:
				mix.append("%d %s" % [inf, GameData.display_name("infantry", fac)])
			if tanks > 0:
				mix.append("%d %s" % [tanks, GameData.display_name("tank", fac)])
			for ut in extra:
				mix.append("%d %s" % [int(extra[ut]), GameData.display_name(str(ut), fac)])
			army += "Massing army: " + ", ".join(mix)
		parts.append(army)
	return "    ".join(parts)

static func _mmss(ticks: int) -> String:
	var s := maxi(ticks, 0) / 20
	return "%d:%02d" % [s / 60, s % 60]

## v2 mast race chip from player p's observation: one diamond per mast in its holder's colour
## (pale violet = neutral, with the capture % while one runs) and both hold timers against the
## mast-victory time (spec-v2 §6). Pure; unit-testable.
static func mast_line(p: int, o: Dictionary, spectate: bool) -> String:
	var ms: Array = o.get("masts", [])
	var mh: Dictionary = o.get("mast_hold", {}) if o.get("mast_hold") is Dictionary else {}
	var side := func(rel: String) -> int:
		return p if rel == "you" else (1 - p if rel == "enemy" else -1)
	var dots: PackedStringArray = []
	for m in ms:
		if not (m is Dictionary):
			continue
		var ow: int = side.call(str(m.get("owner", "none")))
		var col := Art.team_color(ow) if ow >= 0 else EntityVisual.MAST_NEUTRAL
		var d := "[color=#%s]◆[/color]" % col.to_html(false)
		var cap: Variant = m.get("capturing")
		if int(m.get("progress", 0)) > 0 and cap != null:
			d += "[color=#%s]%d%%[/color]" % [Art.team_color(side.call(str(cap))).to_html(false), int(m.progress)]
		dots.append(d)
	var out := "[color=#cbb8ff]MASTS[/color] " + " ".join(dots)
	var need := int(mh.get("need", 0))
	if need <= 0:
		return out
	var dim := Art.TEXT_DIM.to_html(false)
	var a := ("P%d" % (p + 1)) if spectate else "You"
	var b := ("P%d" % (2 - p)) if spectate else "Enemy"
	out += "    [color=#%s]%s %s[/color] [color=#%s]/ %s[/color]    [color=#%s]%s %s[/color]" % [Art.team_color(p).to_html(false), a, _mmss(int(mh.get("you", 0))),
		dim, _mmss(need), Art.team_color(1 - p).to_html(false), b, _mmss(int(mh.get("enemy", 0)))]
	out += "    [color=#%s]hold %d of %d to win[/color]" % [dim, int(mh.get("majority", 0)), ms.size()]
	return out

static func _has(blds: Array, type: String, done_only := true, building_only := false) -> bool:
	for b in blds:
		if b is Dictionary and str(b.get("type", "")) == type and (not done_only or bool(b.get("done", true))) \
				and (not building_only or not bool(b.get("done", true))):
			return true
	return false

static func _goal(blds: Array, brass: int, fac: String, spectate: bool) -> String:
	# 1. something under construction
	for b in blds:
		if b is Dictionary and not bool(b.get("done", true)):
			var bt := str(b.get("type", ""))
			var tr: Array = GameData.trains(bt)
			var will := ("  [color=#8c96b8]→ trains %s[/color]" % GameData.display_name(str(tr[0]), fac)) if not tr.is_empty() else ""
			return "Building [color=#9dff5a]%s[/color] [color=#ffc25a]%d%%[/color]%s" % [GameData.display_name(bt, fac), int(b.get("progress", 0)), will]
	# 2./3. next tech building
	for bt in ["barracks", "factory"]:
		if _has(blds, bt, false):
			continue
		var cost := GameData.cost(bt, fac)
		var tr: Array = GameData.trains(bt)
		var unit := GameData.display_name(str(tr[0]), fac) if not tr.is_empty() else ""
		var money := "[color=#%s]%d/%d ◆[/color]" % ["9dff5a" if brass >= cost else "ffc25a", mini(brass, cost), cost]
		if spectate:
			return "Next: [color=#9dff5a]%s[/color] (trains %s)  %s" % [GameData.display_name(bt, fac), unit, money]
		return "Next: build a [color=#9dff5a]%s[/color] (trains %s) — select a worker, press %s  %s" % [GameData.display_name(bt, fac), unit, "B" if bt == "barracks" else "F", money]
	# 4. training
	var q := {}
	for b in blds:
		if b is Dictionary:
			for item in b.get("queue", []):
				var ut := str(item.get("unit", "")) if item is Dictionary else str(item)
				q[ut] = int(q.get(ut, 0)) + 1
	if not q.is_empty():
		var tl: PackedStringArray = []
		for ut in q:
			tl.append("%d %s" % [q[ut], GameData.display_name(ut, fac)])
		return "Training " + ", ".join(tl)
	return "Tech complete" if spectate else "Tech complete — train an army and attack the enemy HQ"
