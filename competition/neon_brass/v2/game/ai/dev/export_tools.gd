extends SceneTree
## Regenerates res://ai/tools.json (spec §15) and res://ai/tools_v2.json (docs/spec-v2.md §8) from the single table
## in ai/tools.gd.
##   godot --headless --path game -s res://ai/dev/export_tools.gd
## ai/tests/test_tools.gd fails if a checked-in file drifts from the table.

const Tools = preload("res://ai/tools.gd")


func _initialize() -> void:
	for rs in ["v1", "v2"]:
		var f := FileAccess.open(Tools.tools_path(rs), FileAccess.WRITE)
		f.store_string(Tools.tools_json(rs))
		f.close()
		print("wrote %s (%d tools)" % [Tools.tools_path(rs), Tools.table(rs).size()])
	quit(0)
