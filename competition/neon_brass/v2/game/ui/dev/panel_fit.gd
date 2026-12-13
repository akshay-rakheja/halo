extends Node
## DEV (#28): pushes worst-case decisions (huge latency/cost totals, long subtitles, many tool
## calls) into every thinking card, then checks that every card and label stays inside the
## window. Prints {"panel_fit": "pass"|"fail", ...}, optionally saves a screenshot, quits.
##   godot --path game -- --replay=<r> --movie --movie-hud=full --intro=0 --panel-fit[=out.png]

var out_png := ""
var _t := 0.0
var _pushed := false

func _process(delta: float) -> void:
	_t += delta
	var gs := get_parent().get_children().filter(func(c): return c is GameScreen)
	if gs.is_empty() or _t < 1.5:
		return
	var g: GameScreen = gs[0]
	if not _pushed:
		_pushed = true
		for p in g.hud.thinking.cards:
			var card = g.hud.thinking.cards[p]
			for i in 70:
				card.push({"tick": 123456 + i, "latency_ms": 99999, "cost_ticks": 98765,
					"thinking": "Long reasoning line with a_very_long_unbroken_identifier_that_should_wrap_somewhere " + str(i),
					"commands": [{"tool": "attack_move", "units": range(40), "x": 123.456, "y": 78.9},
						{"tool": "train", "building": 31, "count": 5, "unit": "infantry"}]})
		return
	if _t < 2.5:
		return
	var vw := get_viewport().get_visible_rect().size.x
	var bad: Array = []
	for p in g.hud.thinking.cards:
		var card: Control = g.hud.thinking.cards[p]
		for c in [card] + card.find_children("*", "Control", true, false):
			var ctl := c as Control
			if ctl.is_visible_in_tree() and ctl.get_global_rect().end.x > vw + 0.5:
				bad.append("%s right=%.0f" % [ctl.get_class(), ctl.get_global_rect().end.x])
	var r: Rect2 = g.hud.thinking.cards.values()[0].get_global_rect() if not g.hud.thinking.cards.is_empty() else Rect2()
	if out_png != "":
		get_viewport().get_texture().get_image().save_png(out_png)
	print(JSON.stringify({"panel_fit": "pass" if bad.is_empty() and not g.hud.thinking.cards.is_empty() else "fail",
		"cards": g.hud.thinking.cards.size(), "viewport_w": vw, "card0": [r.position.x, r.end.x], "overflow": bad.slice(0, 8)}))
	get_tree().quit()
