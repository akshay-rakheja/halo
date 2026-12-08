extends SceneTree
## Regenerates res://ai/tools.json (spec §15) from the single table in ai/tools.gd.
##   godot --headless --path game -s res://ai/dev/export_tools.gd
## ai/tests/test_tools.gd fails if the checked-in file drifts from the table.

const Tools = preload("res://ai/tools.gd")


func _initialize() -> void:
	var f := FileAccess.open("res://ai/tools.json", FileAccess.WRITE)
	f.store_string(Tools.tools_json())
	f.close()
	print("wrote res://ai/tools.json (%d tools)" % Tools.TOOL_TABLE.size())
	quit(0)
