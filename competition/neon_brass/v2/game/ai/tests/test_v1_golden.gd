extends RefCounted
## Ruleset v1 must not change: every v1 prompt, tool schema, validation and fixture bot decision equals the recording
## in golden/v1_golden.json (made before the v2 work; see v1_golden_lib.gd).

const Lib = preload("res://ai/tests/v1_golden_lib.gd")
const Fixtures = preload("res://ai/dev/fixtures.gd")


func run(t) -> bool:
	var j := JSON.new()
	if j.parse(FileAccess.get_file_as_string(Lib.PATH)) != OK or typeof(j.data) != TYPE_DICTIONARY:
		t.check(false, "golden file readable: " + Lib.PATH)
		return true
	var gold: Dictionary = j.data
	var inputs := {}
	for k in gold.inputs:
		inputs[k] = Fixtures._intify(gold.inputs[k])
	var obs_all := Lib.fixture_observations()
	obs_all.merge(inputs)
	var now := Lib.build(obs_all)
	var want: Dictionary = gold.outputs
	t.eq(now.size(), want.size(), "v1 golden: same number of outputs")
	var bad := 0
	for k in want:
		var same: bool = now.has(k) and String(now[k]) == String(want[k])
		if not same:
			bad += 1
			if bad <= 5:
				var a := String(now.get(k, "<missing>"))
				var b := String(want[k])
				var i := 0
				while i < mini(a.length(), b.length()) and a[i] == b[i]:
					i += 1
				t.check(false, "v1 golden differs: %s at char %d: now ...%s... want ...%s..." % [k, i,
					a.substr(maxi(0, i - 40), 120), b.substr(maxi(0, i - 40), 120)])
	t.check(bad == 0, "v1 golden: %d of %d outputs identical" % [want.size() - bad, want.size()])
	return true
