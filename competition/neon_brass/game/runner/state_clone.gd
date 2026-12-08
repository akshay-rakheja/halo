extends RefCounted
## Deep copy of a GDScript object graph (the Sim with its Ent/Player/Proj objects, a ScriptedBot,
## ...) so a GRPO branch can fork a match state in memory instead of replaying it from tick 0.
##
## Script objects are re-created with `get_script().new()` and every script variable is copied
## recursively. Shared references between objects are preserved through `memo` (instance id ->
## copy), so `Sim.ents` and `Sim._order` keep pointing at the same copied Ent. Arrays and
## dictionaries are copied with their element types kept (typed arrays such as Ent.queue stay
## typed). RandomNumberGenerator copies seed and state. Packed arrays are duplicated. Engine
## objects without a script (and Resources such as scripts) are shared, not copied.
##
## Containers referenced from two places are NOT shared in the copy (GDScript has no identity id
## for Array/Dictionary); callers fix the few places that rely on that (see branch_runner.gd).

## Properties that hold read-only data loaded once (rules, unit tables, map json) or a pure cache;
## sharing them makes a Sim copy several times cheaper.
const SHARED_PROPS := {"rules": true, "udata": true, "bdata": true, "_map_data": true, "config": true,
	"_circles": true, "P": true}


static func copy(v: Variant, memo: Dictionary) -> Variant:
	match typeof(v):
		TYPE_OBJECT:
			return _copy_obj(v, memo)
		TYPE_ARRAY:
			return _copy_arr(v, memo)
		TYPE_DICTIONARY:
			return _copy_dict(v, memo)
		TYPE_PACKED_BYTE_ARRAY, TYPE_PACKED_INT32_ARRAY, TYPE_PACKED_INT64_ARRAY, TYPE_PACKED_FLOAT32_ARRAY, \
				TYPE_PACKED_FLOAT64_ARRAY, TYPE_PACKED_STRING_ARRAY, TYPE_PACKED_VECTOR2_ARRAY, \
				TYPE_PACKED_VECTOR3_ARRAY, TYPE_PACKED_COLOR_ARRAY, TYPE_PACKED_VECTOR4_ARRAY:
			return v.duplicate()
	return v


static func _copy_obj(o: Object, memo: Dictionary) -> Variant:
	if o == null:
		return null
	var id := o.get_instance_id()
	if memo.has(id):
		return memo[id]
	if o is RandomNumberGenerator:
		var r := RandomNumberGenerator.new()
		r.seed = o.seed
		r.state = o.state
		memo[id] = r
		return r
	if o is Resource:
		return o
	var scr: Variant = o.get_script()
	if scr == null:
		return o
	var c: Object = _new_like(o, scr)
	memo[id] = c
	for prop in o.get_property_list():
		if not (int(prop.usage) & PROPERTY_USAGE_SCRIPT_VARIABLE):
			continue
		var name: String = prop.name
		var val: Variant = o.get(name)
		c.set(name, val if SHARED_PROPS.has(name) else copy(val, memo))
	return c


## A blank instance to copy into. A Sim's _init(cfg) loads and sets up a whole match, so it gets
## a cheap stub config (every field is overwritten by the copy anyway).
static func _new_like(o: Object, scr: Script) -> Object:
	if o.has_method("state_hash") and o.has_method("observe") and "_map_data" in o:
		return scr.new({"map": o._map_data, "players": [{"faction": o.players[0].faction}, {"faction": o.players[1].faction}]})
	return scr.new()


static func _copy_arr(a: Array, memo: Dictionary) -> Array:
	var out := a.duplicate(false)   # keeps the element type of typed arrays
	for i in out.size():
		var t := typeof(out[i])
		if t == TYPE_OBJECT or t == TYPE_ARRAY or t == TYPE_DICTIONARY or t >= TYPE_PACKED_BYTE_ARRAY:
			out[i] = copy(out[i], memo)
	return out


static func _copy_dict(d: Dictionary, memo: Dictionary) -> Dictionary:
	var out := d.duplicate(false)
	for k in out:
		var t := typeof(out[k])
		if t == TYPE_OBJECT or t == TYPE_ARRAY or t == TYPE_DICTIONARY or t >= TYPE_PACKED_BYTE_ARRAY:
			out[k] = copy(out[k], memo)
	return out
