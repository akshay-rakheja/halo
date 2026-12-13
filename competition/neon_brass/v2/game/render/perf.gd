class_name Perf
extends RefCounted
## Tiny per-frame CPU profiler for the rendered game (off unless a dev run enables it).
##   var t := Perf.t0()  ...work...  Perf.add("name", t)
## ui/dev/perf_run.gd collects Perf.take() once per frame. Costs one branch when disabled.

static var enabled := false
static var _acc := {}   # name -> usec accumulated this frame

static func t0() -> int:
	return Time.get_ticks_usec() if enabled else 0

static func add(name: String, start: int) -> void:
	if enabled:
		_acc[name] = int(_acc.get(name, 0)) + Time.get_ticks_usec() - start

## This frame's {name: usec}; resets the accumulator.
static func take() -> Dictionary:
	var a := _acc
	_acc = {}
	return a
