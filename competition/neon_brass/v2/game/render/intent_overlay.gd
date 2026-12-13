class_name IntentOverlay
extends Control
## 2D layer that explains what the economy is doing (#33 item 5; R2-R6):
##  - floating "+N" over the HQ on every delivery (plus a ring pulse), "<unit> ready",
##    "<building> online"
##  - name + percent over construction sites, unit icon + bar + xN over training buildings
##  - an always-on amber pip over every worker carrying brass when zoomed out
##  - dashed intent lines (worker -> node / HQ / site, soldier -> target) for the selection,
##    the hovered unit and, in spectate, every builder; plain-language state on hover
##  - builder sparks at construction sites
## Reads WorldView visuals, MatchDriver.obs_cache and the event stream; never touches the sim.
## Floaters come from WorldView.event_played, so fog and off-screen culling already apply.

const FLOAT_LIFE := 1.1
const MAX_FLOATS := 24
const MAX_LINES := 12
const COL_NODE := Color(1.0, 0.62, 0.18)
const COL_HAUL := Color(1.0, 0.8, 0.3)
const COL_BUILD := Color(0.55, 1.0, 0.25)
const COL_ATTACK := Color(1.0, 0.3, 0.3)
## Brass drop-offs: the HQ, and in ruleset v2 the depot.
const DROPOFFS := ["hq", "depot"]

var world: WorldView
var gs: GameScreen
var labels := true            # building labels / pips (off: --perf-exp=nointent)

var _floats: Array = []       # {pos: Vector3, text, color, age, size}
var _pending := {}            # hq id -> {amount, t, pos} (deposits aggregated at high speed)
var _site := {}               # worker id -> building id (build_start)
var _node := {}               # worker id -> brass node id (gather)
var _drop := {}               # worker id -> hq id (deposit)
var _obs_target := {}         # worker id -> node id from observe() (fresh gather orders)
var _obs_tick := -1
var _spark_t := 0.0
var _carry_cap := {}
static var _used := {}        # texture -> opaque rect (Kenney unit sprites have wide padding)

## The opaque part of an icon texture, so 22 px shows the unit and not its transparent margin.
static func icon_region(tex: Texture2D) -> Rect2:
	if not _used.has(tex):
		var r := Rect2(Vector2.ZERO, tex.get_size())
		var img := tex.get_image()
		if img:
			if img.is_compressed():
				img.decompress()
			var u := img.get_used_rect()
			if u.size.x > 0:
				var side := maxf(u.size.x, u.size.y)
				r = Rect2(Vector2(u.get_center()) - Vector2(side, side) * 0.5, Vector2(side, side))
		_used[tex] = r
	return _used[tex]

## Cropped icon for Controls (TextureRect / RichTextLabel).
static func icon_tex(id: String) -> Texture2D:
	var tex := Art.texture(id)
	if tex == null:
		return null
	var at := AtlasTexture.new()
	at.atlas = tex
	at.region = icon_region(tex)
	return at

func _ready() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	set_anchors_preset(Control.PRESET_FULL_RECT)

func setup(p_world: WorldView, p_gs: GameScreen) -> void:
	world = p_world
	gs = p_gs
	world.event_played.connect(_on_event_played)
	gs.driver.events.connect(_on_events)

# ------------------------------------------------------------------ events
## Raw event stream: remembers which node / HQ / site each worker is tied to.
func _on_events(evs: Array) -> void:
	for ev in evs:
		match str(ev.get("type", "")):
			"build_start": _site[int(ev.get("from", -1))] = int(ev.get("to", -1))
			"gather": _node[int(ev.get("from", -1))] = int(ev.get("to", -1))
			"deposit": _drop[int(ev.get("from", -1))] = int(ev.get("to", -1))
	if _node.size() + _drop.size() + _site.size() > 600:
		for d in [_node, _drop, _site]:
			for k in d.keys():
				if not world.visuals.has(k):
					d.erase(k)

## Fog-/view-gated events from WorldView: floaters and the HQ pulse.
func _on_event_played(ev: Dictionary, p: Vector3, owner: int) -> void:
	var fac := _fac(owner)
	match str(ev.type):
		"deposit":
			var hq_id := int(ev.get("to", -1))
			var hq: EntityVisual = world.visuals.get(hq_id)
			var pos := hq.position if hq else p
			var amt := int(ev.get("damage", 0))
			if hq:
				world.vfx.pulse(pos, Art.AMBER, hq.footprint * 0.55, 0.35)
			if gs.driver.speed > 4.0:
				var pe: Dictionary = _pending.get(hq_id, {"amount": 0, "t": 0.0, "pos": pos, "h": hq.height if hq else 1.0})
				pe.amount = int(pe.amount) + amt
				_pending[hq_id] = pe
			else:
				_float(pos + Vector3(0, (hq.height if hq else 1.0) * 0.45, 0), "+%d" % amt, Art.AMBER, 26)
		"gather":
			if world.vfx.quality >= 0.5:
				var w: EntityVisual = world.visuals.get(int(ev.get("from", -1)))
				var f2 := w.faction if w else fac
				var c := COL_NODE
				c.a = 0.75
				_float(p + Vector3(0, 0.6, 0), "+%d" % _cap(f2), c, 14)
		"train_done":
			_float(p + Vector3(0, 1.0, 0), "%s ready" % GameData.display_name(str(ev.get("unit_type", "")), fac), Art.team_color(owner).lightened(0.35), 16)
		"build_done":
			var b: EntityVisual = world.visuals.get(int(ev.get("to", -1)))
			_float(p + Vector3(0, (b.height if b else 2.0) + 0.4, 0), "%s online" % GameData.display_name(str(ev.get("unit_type", "")), fac), COL_BUILD, 18)

func _float(pos: Vector3, text: String, col: Color, size: int) -> void:
	_floats.append({"pos": pos, "text": text, "color": col, "age": 0.0, "size": size})
	if _floats.size() > MAX_FLOATS:
		_floats.pop_front()

func _fac(owner: int) -> String:
	return gs.factions[owner] if owner >= 0 and owner < gs.factions.size() else ""

func _cap(fac: String) -> int:
	if not _carry_cap.has(fac):
		GameData._load()
		var w: Dictionary = GameData._units.get("worker", {})
		_carry_cap[fac] = int(w.get(fac, {}).get("carry", 8)) if w.get(fac) is Dictionary else 8
	return int(_carry_cap[fac])

# ------------------------------------------------------------------ per frame
func _process(delta: float) -> void:
	if world == null or gs == null or gs.sim == null:
		return
	var pt := Perf.t0()
	for f in _floats:
		f.age += delta
	_floats = _floats.filter(func(f): return f.age < FLOAT_LIFE)
	for id in _pending.keys():
		var pe: Dictionary = _pending[id]
		pe.t = float(pe.t) + delta
		if pe.t >= 0.5:
			_float(pe.pos + Vector3(0, float(pe.h) * 0.45, 0), "+%d" % int(pe.amount), Art.AMBER, 26)
			_pending.erase(id)
	var ot := int(gs.driver.obs_cache[0].get("tick", -1)) if gs.driver.obs_cache.size() > 0 else -1
	if ot != _obs_tick:
		_obs_tick = ot
		_obs_target.clear()
		for p in 2:
			for u in gs.driver.obs_cache[p].get("own", {}).get("units", []):
				if u is Dictionary and u.has("id") and str(u.get("orders", "")) == "gather" and u.has("target"):
					_obs_target[int(u.id)] = int(u.target)
	_spark_t += delta
	if _spark_t > 0.4:
		_spark_t = 0.0
		_builder_sparks()
	Perf.add("intent", pt)
	queue_redraw()

func _builder_sparks() -> void:
	if world.vfx.quality <= 0.5 or world.cam == null:
		return
	var n := 0
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.kind != "unit" or v.type != "worker" or str(v.data.get("state", "")) != "building":
			continue
		if Vector2(v.position.x - world.cam.position.x, v.position.z - world.cam.position.z).length() > world.cam.dist * 1.2:
			continue
		var site := _site_of(v)
		var at := v.position.lerp(site.position, 0.35) if site else v.position
		world.vfx.sparks(at + Vector3(0, 0.55, 0), Art.AMBER, 3, 1.5)
		n += 1
		if n >= 6:
			return

# ------------------------------------------------------------------ intent model
## The worker's build site: from its build_start event, else the nearest own unfinished building.
func _site_of(v: EntityVisual) -> EntityVisual:
	var b: EntityVisual = world.visuals.get(int(_site.get(v.id, -1)))
	if b and b.kind == "building" and float(b.data.get("progress", 1.0)) < 1.0:
		return b
	var best: EntityVisual = null
	var bd := 1e9
	for id in world.visuals:
		var o: EntityVisual = world.visuals[id]
		if o.kind == "building" and o.owner_id == v.owner_id and float(o.data.get("progress", 1.0)) < 1.0:
			var d := o.position.distance_squared_to(v.position)
			if d < bd:
				bd = d
				best = o
	return best

## The worker's drop-off: its last deposit target, else the nearest own HQ (or, v2, a
## finished depot; v1 has no depots so this is the HQ as before).
func _hq_of(v: EntityVisual) -> EntityVisual:
	var h: EntityVisual = world.visuals.get(int(_drop.get(v.id, -1)))
	if h and h.type in DROPOFFS:
		return h
	var best: EntityVisual = null
	var bd := 1e9
	for id in world.visuals:
		var o: EntityVisual = world.visuals[id]
		if o.type in DROPOFFS and o.owner_id == v.owner_id and not o.last_known and float(o.data.get("progress", 1.0)) >= 1.0:
			var d := o.position.distance_squared_to(v.position)
			if d < bd:
				bd = d
				best = o
	return best

func _node_of(v: EntityVisual) -> EntityVisual:
	var nid := int(_obs_target.get(v.id, _node.get(v.id, -1)))
	var n: EntityVisual = world.visuals.get(nid)
	return n if n and n.kind == "resource" else null

## Whether this viewer may see the unit's intent (spectate: all; human: own units only).
func _may_read(v: EntityVisual) -> bool:
	return gs.spectate or v.owner_id == gs.local_player

## {target: EntityVisual, color} or {} for a unit's current job.
func target_of(v: EntityVisual) -> Dictionary:
	if v.kind != "unit" or not _may_read(v):
		return {}
	var order := str(v.data.get("order", ""))
	var st := str(v.data.get("state", ""))
	if v.type == "worker":
		if order == "gather":
			if int(v.data.get("carrying", 0)) > 0:
				var h := _hq_of(v)
				return {"target": h, "color": COL_HAUL} if h else {}
			var n := _node_of(v)
			return {"target": n, "color": COL_NODE} if n else {}
		if order == "build" or st == "building":
			var s := _site_of(v)
			return {"target": s, "color": COL_BUILD} if s else {}
	var tid := int(v.data.get("target", -1))
	if tid >= 0 and (st == "attacking" or order == "attack") and world.visuals.has(tid):
		return {"target": world.visuals[tid], "color": COL_ATTACK}
	return {}

## Plain-language state for the selection panel and hover: {text, color}.
func describe(v: EntityVisual) -> Dictionary:
	var d := v.data
	var st := str(d.get("state", "idle"))
	var order := str(d.get("order", ""))
	var fac := v.faction
	if v.kind == "building":
		if float(d.get("progress", 1.0)) < 1.0:
			var busy := false
			for id in world.visuals:
				var w: EntityVisual = world.visuals[id]
				if w.type == "worker" and w.owner_id == v.owner_id and str(w.data.get("state", "")) == "building" and _site_of(w) == v:
					busy = true
					break
			return {"text": "Builder at work" if busy else "Waiting for a builder", "color": COL_BUILD if busy else Art.AMBER}
		var q: Array = d.get("queue", [])
		if not q.is_empty():
			var first := str(q[0].get("unit", "")) if q[0] is Dictionary else str(q[0])
			var more := ("  (+%d queued)" % (q.size() - 1)) if q.size() > 1 else ""
			return {"text": "Training %s %d%%%s" % [GameData.display_name(first, fac), int(float(d.get("train_progress", 0.0)) * 100), more], "color": Art.TEXT}
		if v.jammed:
			return {"text": "JAMMED — cannot fire", "color": Art.LIME}
		if str(d.get("research", "")) != "" and _may_read(v):   # v2 lab; the enemy's research stays secret
			return {"text": "Researching %s %d%%" % [GameData.tech_name(str(d.research)), int(float(d.get("research_progress", 0.0)) * 100)], "color": Art.VIOLET.lightened(0.3)}
		if not GameData.trains(v.type, fac).is_empty():
			return {"text": "Idle — nothing in production", "color": Art.TEXT_DIM}
		if v.type == "lab":
			return {"text": "Idle — no research running", "color": Art.TEXT_DIM}
		if v.type == "sensor":
			return {"text": "Listening (hidden from the enemy)", "color": Art.TEXT_DIM}
		return {"text": "Ready", "color": Art.TEXT_DIM}
	if v.kind == "mast":
		return mast_text(v)
	if v.kind != "unit":
		return {"text": "", "color": Art.TEXT}
	if not _may_read(v):
		return {"text": st.capitalize(), "color": Art.TEXT}
	if v.type == "worker":
		if order == "gather":
			var carrying := int(d.get("carrying", 0))
			if carrying > 0:
				var h := _hq_of(v)
				return {"text": "Hauling %d brass to %s" % [carrying, GameData.display_name(h.type, fac) if h else "the HQ"], "color": COL_HAUL}
			if st == "gathering":
				var n := _node_of(v)
				return {"text": ("Mining brass (node has %d left)" % int(n.data.get("amount", 0))) if n else "Mining brass", "color": COL_NODE}
			return {"text": "Walking to a brass node", "color": COL_NODE}
		if order == "build" or st == "building":
			var s := _site_of(v)
			var nm := GameData.display_name(s.type, fac) if s else "a building"
			if st == "building":
				return {"text": "Building %s (%d%%)" % [nm, int(float(s.data.get("progress", 0.0)) * 100) if s else 0], "color": COL_BUILD}
			return {"text": "Walking to build %s" % nm, "color": COL_BUILD}
		if st == "idle" or order == "idle":
			return {"text": "Idle — no orders", "color": Color(1, 0.4, 0.4)}
	if st == "attacking":
		var t: EntityVisual = world.visuals.get(int(d.get("target", -1)))
		var tn := GameData.display_name(t.type, t.faction) if t and t.kind != "resource" else "the enemy"
		return {"text": "Attacking %s" % tn, "color": COL_ATTACK}
	match order:
		"attack_move": return {"text": "Attack-moving (fights anything on the way)", "color": COL_ATTACK}
		"attack": return {"text": "Chasing a target", "color": COL_ATTACK}
		"move": return {"text": "Moving", "color": Art.TEXT}
		"ability": return {"text": "Moving to jam a building" if v.type == "tank" else "Hijacking an enemy worker", "color": Art.LIME}
	if st == "moving":
		return {"text": "Moving", "color": Art.TEXT}
	return {"text": "Holding position", "color": Art.TEXT_DIM}

## v2 Neon Mast state for the selection panel / hover, from the viewer's side.
func mast_text(v: EntityVisual) -> Dictionary:
	var prog := v.mast_progress()
	var cap := v.mast_capturer()
	var who := func(p: int) -> String:
		if gs.spectate or gs.local_player < 0:
			return "P%d" % (p + 1)
		return "You" if p == gs.local_player else "The enemy"
	if bool(v.data.get("contested", false)):
		return {"text": "Contested — both sides are here, capture paused", "color": Art.AMBER}
	if prog > 0.0 and cap >= 0:
		return {"text": "%s capturing — %d%%" % [who.call(cap), int(prog * 100)], "color": Art.team_color(cap).lightened(0.3)}
	if v.owner_id >= 0:
		var holder: String = who.call(v.owner_id)
		if holder != "P1" and holder != "P2":
			holder = holder.to_lower()   # "you" / "the enemy"
		return {"text": "Held by %s — pays brass and gives vision" % holder, "color": Art.team_color(v.owner_id).lightened(0.3)}
	return {"text": "Neutral — park army units beside it to capture", "color": Art.TEXT_DIM}

# ------------------------------------------------------------------ drawing
func _draw() -> void:
	if world == null or world.cam == null or gs == null:
		return
	var pt := Perf.t0()
	_draw_inner()
	Perf.add("intent_draw", pt)

func _text(pos: Vector2, text: String, size: int, col: Color, center := true, chip := false) -> void:
	var font := get_theme_default_font()
	var tw := font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, size).x
	var x := pos.x - (tw * 0.5 if center else 0.0)
	if chip:   # dark backing so labels stay legible over bright scaffold rails / neon
		draw_rect(Rect2(x - 5, pos.y - size * 0.95, tw + 10, size * 1.25), Color(0.02, 0.025, 0.045, 0.78 * col.a))
	draw_string_outline(font, Vector2(x, pos.y), text, HORIZONTAL_ALIGNMENT_LEFT, -1, size, 5, Color(0, 0, 0, 0.85 * col.a))
	draw_string(font, Vector2(x, pos.y), text, HORIZONTAL_ALIGNMENT_LEFT, -1, size, col)

func _draw_inner() -> void:
	var cam := world.cam
	var zoom := clampf(22.0 / cam.dist, 0.6, 1.6)
	var tsize := int(clampf(15.0 * sqrt(zoom), 13.0, 18.0))
	var far := cam.dist > 18.0
	var sel := {}
	for i in gs.selection:
		sel[i] = true
	var worker_sel := false
	for i in gs.selection:
		var sv: EntityVisual = world.visuals.get(i)
		if sv and sv.type == "worker" and _may_read(sv):
			worker_sel = true
	var early := int(gs.sim.tick) < 400
	var line_ids: Array = []
	for id in world.visuals:
		var v: EntityVisual = world.visuals[id]
		if v.last_known:
			continue
		if v.kind == "building" and v.owner_id >= 0 and labels:
			_building_label(v, zoom, tsize)
		elif v.kind == "resource":
			if labels and (id == world.hovered_id or worker_sel or early):
				var sp = world.screen_pos(id, 0.35)
				if sp != null:
					_text(sp, "BRASS %d" % int(v.data.get("amount", 0)), tsize - 1, COL_NODE)
		elif v.kind == "unit":
			if labels and far and int(v.data.get("carrying", 0)) > 0:
				var sp = world.screen_pos(id, 0.3)
				if sp != null:
					var r := 4.0 * zoom + 1.5
					var pts := PackedVector2Array([sp + Vector2(0, -r * 1.3), sp + Vector2(r, 0), sp + Vector2(0, r * 1.3), sp + Vector2(-r, 0)])
					var outline := PackedVector2Array([sp + Vector2(0, -r * 1.3 - 2), sp + Vector2(r + 2, 0), sp + Vector2(0, r * 1.3 + 2), sp + Vector2(-r - 2, 0)])
					draw_colored_polygon(outline, Color(0, 0, 0, 0.75))
					draw_colored_polygon(pts, COL_HAUL)
			if sel.has(id) or id == world.hovered_id or (gs.spectate and v.type == "worker" and str(v.data.get("state", "")) == "building"):
				line_ids.append(id)
	# intent lines
	var n := 0
	for id in line_ids:
		if n >= MAX_LINES:
			break
		var v: EntityVisual = world.visuals[id]
		var t := target_of(v)
		if t.is_empty() or t.target == null:
			continue
		var tv: EntityVisual = t.target
		if cam.camera.is_position_behind(v.global_position) or cam.camera.is_position_behind(tv.global_position):
			continue
		var a := cam.camera.unproject_position(v.global_position + Vector3(0, 0.25, 0))
		var b := cam.camera.unproject_position(tv.global_position + Vector3(0, 0.1, 0))
		var col: Color = t.color
		col.a = 0.9 if sel.has(id) else 0.6
		draw_dashed_line(a, b, Color(0, 0, 0, col.a * 0.6), 4.0, 9.0)
		draw_dashed_line(a, b, col, 2.0, 9.0)
		var rr := 8.0 * zoom if tv.kind != "building" else 14.0 * zoom
		draw_arc(b, rr, 0.0, TAU, 24, col, 2.0)
		n += 1
	# plain-language state next to the hovered unit
	var hv: EntityVisual = world.visuals.get(world.hovered_id)
	if hv and (hv.kind == "unit" or hv.kind == "mast") and not sel.has(hv.id) and gs.mode == "":
		var dsc := describe(hv)
		var sp = world.screen_pos(hv.id, -hv.height - 0.2)
		if sp != null and str(dsc.text) != "":
			_text(sp + Vector2(0, 26), str(dsc.text), 14, dsc.color, true, true)
	# floaters
	for f in _floats:
		var k: float = f.age / FLOAT_LIFE
		var wp: Vector3 = f.pos + Vector3(0, f.age * 1.2, 0)
		if cam.camera.is_position_behind(wp):
			continue
		var c: Color = f.color
		c.a *= 1.0 - k * k
		_text(cam.camera.unproject_position(wp), f.text, int(f.size), c, true, not str(f.text).begins_with("+"))

func _building_label(v: EntityVisual, zoom: float, tsize: int) -> void:
	var prog := float(v.data.get("progress", 1.0))
	var q: Array = v.data.get("queue", [])
	var research := str(v.data.get("research", ""))   # v2 labs only
	if prog >= 1.0 and q.is_empty() and research == "":
		return
	var sp = world.screen_pos(v.id, 0.25)
	if sp == null:
		return
	var w := 84.0 * zoom
	var h := 5.0
	if prog < 1.0:
		var name := "%s  %d%%" % [GameData.display_name(v.type, v.faction), int(prog * 100)]
		_text(sp + Vector2(0, -10), name, tsize, Color(1.0, 0.82, 0.45), true, true)
		var r := Rect2(sp + Vector2(-w * 0.5, 6.0 * zoom + 4.0), Vector2(w, h))
		draw_rect(r.grow(1.5), Color(0, 0, 0, 0.85))
		draw_rect(Rect2(r.position, Vector2(w * prog, h)), Art.AMBER)
		return
	# training: hidden from the opponent in human play (only the owner knows the queue)
	if not gs.spectate and v.owner_id != gs.local_player:
		return
	if q.is_empty():
		# v2 research: tech name over a violet bar
		var rp := clampf(float(v.data.get("research_progress", 0.0)), 0.0, 1.0)
		_text(sp + Vector2(0, -10), "%s  %d%%" % [GameData.tech_name(research), int(rp * 100)], tsize, Art.VIOLET.lightened(0.45), true, true)
		var rr := Rect2(sp + Vector2(-w * 0.5, 6.0 * zoom + 4.0), Vector2(w, h))
		draw_rect(rr.grow(1.5), Color(0, 0, 0, 0.85))
		draw_rect(Rect2(rr.position, Vector2(w * rp, h)), Art.VIOLET.lightened(0.2))
		return
	var ut := str(q[0].get("unit", "")) if q[0] is Dictionary else str(q[0])
	var tp := clampf(float(v.data.get("train_progress", 0.0)), 0.0, 1.0)
	var team := Art.team_color(v.owner_id)
	var icon := Art.texture("ui.icon.unit." + ut)
	var isz := 26.0 * clampf(zoom, 0.8, 1.3)
	var bw := w * 0.8
	var total := isz + 4.0 + bw
	var x0: float = sp.x - total * 0.5
	var y0: float = sp.y - 16.0 - isz
	draw_rect(Rect2(x0 - 4, y0 - 3, total + 8 + (22 if q.size() > 1 else 0), isz + 6), Color(0.02, 0.03, 0.05, 0.75))
	if icon:
		draw_texture_rect_region(icon, Rect2(x0, y0, isz, isz), icon_region(icon), team.lightened(0.45))
	else:
		_text(Vector2(x0 + isz * 0.5, y0 + isz * 0.8), ut.left(1).to_upper(), int(isz * 0.8), team)
	var br := Rect2(x0 + isz + 4.0, y0 + isz * 0.5 - 4.0, bw, 8.0)
	draw_rect(br.grow(1.5), Color(0, 0, 0, 0.9))
	draw_rect(Rect2(br.position, Vector2(bw * tp, br.size.y)), team.lightened(0.2))
	if q.size() > 1:
		_text(Vector2(br.end.x + 4, y0 + isz * 0.75), "×%d" % q.size(), tsize - 1, Art.TEXT, false)
