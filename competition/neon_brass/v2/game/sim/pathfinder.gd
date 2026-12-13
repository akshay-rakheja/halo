extends RefCounted
## Deterministic 8-connected grid A* for the sim (integer costs 10 / 14, octile heuristic,
## no corner cutting). Goal is a tile rectangle; if unreachable, returns the path to the
## expanded tile closest to the goal. Tie-breaking is fully specified by the heap key
## (f, h, squared euclidean distance to the goal rect, tile index): the euclidean term breaks most
## octile ties in a mirror-symmetric way, so both players get equivalent paths on symmetric maps.

var w := 0
var h := 0
var _g := PackedInt32Array()
var _par := PackedInt32Array()
var _open := PackedInt32Array()
var _closed := PackedInt32Array()
var _sid := 0
var _heap := PackedInt64Array()
var _hn := 0
var expansions_total := 0

# Neighbour order is fixed: N, E, S, W, NE, SE, SW, NW.
const DX := [0, 1, 0, -1, 1, 1, -1, -1]
const DY := [-1, 0, 1, 0, -1, 1, 1, -1]
const COST := [10, 10, 10, 10, 14, 14, 14, 14]


func setup(width: int, height: int) -> void:
	w = width
	h = height
	var n := w * h
	_g.resize(n)
	_par.resize(n)
	_open.resize(n)
	_closed.resize(n)
	_open.fill(0)
	_closed.fill(0)
	_heap.resize(1024)
	_sid = 0


static func _e2(x: int, y: int, x0: int, y0: int, x1: int, y1: int) -> int:
	var dx := 0
	if x < x0:
		dx = x0 - x
	elif x > x1:
		dx = x - x1
	var dy := 0
	if y < y0:
		dy = y0 - y
	elif y > y1:
		dy = y - y1
	return mini(dx * dx + dy * dy, 32767)


static func _heur(x: int, y: int, x0: int, y0: int, x1: int, y1: int) -> int:
	var dx := 0
	if x < x0:
		dx = x0 - x
	elif x > x1:
		dx = x - x1
	var dy := 0
	if y < y0:
		dy = y0 - y
	elif y > y1:
		dy = y - y1
	if dx > dy:
		return 10 * dx + 4 * dy
	return 10 * dy + 4 * dx


func _push(key: int) -> void:
	if _hn >= _heap.size():
		_heap.resize(_heap.size() * 2)
	var i := _hn
	_hn += 1
	while i > 0:
		var parent := (i - 1) >> 1
		var pk := _heap[parent]
		if pk <= key:
			break
		_heap[i] = pk
		i = parent
	_heap[i] = key


func _pop() -> int:
	var top := _heap[0]
	_hn -= 1
	if _hn == 0:
		return top
	var key := _heap[_hn]
	var i := 0
	var n := _hn
	while true:
		var l := 2 * i + 1
		if l >= n:
			break
		var r := l + 1
		var c := l
		if r < n and _heap[r] < _heap[l]:
			c = r
		if _heap[c] >= key:
			break
		_heap[i] = _heap[c]
		i = c
	_heap[i] = key
	return top


## Returns tile indices (y*w+x) from the first step after start to the goal (start excluded).
## Empty if the start is already in the goal rect. `block[i] != 0` means impassable.
## flip = true resolves the final tile-index tie-break as if the map were rotated 180 degrees
## (used for player 1, so both players get mirror-identical paths on point-symmetric maps).
func find(block: PackedByteArray, sx: int, sy: int, x0: int, y0: int, x1: int, y1: int, max_expand: int = 5000, flip: bool = false) -> PackedInt32Array:
	var out := PackedInt32Array()
	if sx >= x0 and sx <= x1 and sy >= y0 and sy <= y1:
		return out
	_sid += 1
	var sid := _sid
	var start := sy * w + sx
	_g[start] = 0
	_par[start] = -1
	_open[start] = sid
	_hn = 0
	var hs := _heur(sx, sy, x0, y0, x1, y1)
	var nm1 := w * h - 1
	_push((hs << 44) | (hs << 31) | (_e2(sx, sy, x0, y0, x1, y1) << 16) | (nm1 - start if flip else start))
	var best := start
	var best_h := hs
	var best_g := 0
	var found := -1
	var exp := 0
	while _hn > 0:
		var key := _pop()
		var idx := key & 0xFFFF
		if flip:
			idx = nm1 - idx
		if _closed[idx] == sid:
			continue
		_closed[idx] = sid
		var cx := idx % w
		var cy := idx / w
		var hh := (key >> 31) & 0x1FFF
		var g := _g[idx]
		if hh == 0:
			found = idx
			break
		if hh < best_h or (hh == best_h and g < best_g):
			best = idx
			best_h = hh
			best_g = g
		exp += 1
		if exp > max_expand:
			break
		for d in 8:
			var nx: int = cx + DX[d]
			var ny: int = cy + DY[d]
			if nx < 0 or ny < 0 or nx >= w or ny >= h:
				continue
			var n := ny * w + nx
			if block[n] != 0 or _closed[n] == sid:
				continue
			if d >= 4:
				# no corner cutting: both orthogonal neighbours must be open
				if block[cy * w + nx] != 0 or block[ny * w + cx] != 0:
					continue
			var ng: int = g + COST[d]
			if _open[n] != sid or ng < _g[n]:
				_open[n] = sid
				_g[n] = ng
				_par[n] = idx
				var nh := _heur(nx, ny, x0, y0, x1, y1)
				_push(((ng + nh) << 44) | (nh << 31) | (_e2(nx, ny, x0, y0, x1, y1) << 16) | (nm1 - n if flip else n))
	expansions_total += exp
	var end := found if found >= 0 else best
	var rev := PackedInt32Array()
	var cur := end
	while cur != start and cur >= 0:
		rev.append(cur)
		cur = _par[cur]
	var n2 := rev.size()
	out.resize(n2)
	for i in n2:
		out[i] = rev[n2 - 1 - i]
	return out
