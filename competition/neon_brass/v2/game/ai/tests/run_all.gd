extends SceneTree
## AI lane test runner.
##   godot --headless --path game -s res://ai/tests/run_all.gd
## Exit code 0 = all pass.

const SUITES := [
	"res://ai/tests/test_v1_golden.gd",
	"res://ai/tests/test_tools.gd",
	"res://ai/tests/test_tools_v2.gd",
	"res://ai/tests/test_reasoning.gd",
	"res://ai/tests/test_prompt.gd",
	"res://ai/tests/test_prompt_v2.gd",
	"res://ai/tests/test_scripted_bot.gd",
	"res://ai/tests/test_scripted_bot_v2.gd",
	"res://ai/tests/test_catalog.gd",
	"res://ai/tests/test_repair.gd",
	"res://ai/tests/test_advisor.gd",
	"res://ai/tests/test_llm_clients.gd",
	"res://ai/tests/test_downloader.gd",
	"res://ai/tests/test_orders.gd",
]


class T:
	var passed := 0
	var failed := 0
	var suite := ""

	func check(cond: bool, msg: String) -> void:
		if cond:
			passed += 1
		else:
			failed += 1
			print("  FAIL [%s] %s" % [suite, msg])

	func eq(a: Variant, b: Variant, msg: String) -> void:
		check(a == b, "%s (got %s, want %s)" % [msg, str(a), str(b)])


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var t := T.new()
	for path in SUITES:
		var s: Variant = load(path)
		if s == null or not (s as GDScript).can_instantiate():
			t.failed += 1
			print("  FAIL could not load ", path)
			continue
		t.suite = path.get_file().get_basename()
		var before := t.failed
		var inst: Object = s.new()
		var finished: Variant = await inst.run(t)
		if finished != true:
			t.failed += 1
			print("  FAIL [%s] suite crashed before finishing" % t.suite)
		print("%s %s" % ["ok  " if t.failed == before else "FAIL", t.suite])
	print("AI tests: %d passed, %d failed" % [t.passed, t.failed])
	quit(0 if t.failed == 0 else 1)
