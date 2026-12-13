#!/usr/bin/env python3
"""Validates Neon Brass map JSON files (rules: docs/maps.md, contract: docs/spec-v2.md A3).

    python3 game/data/maps/check_maps.py                 # every *.json next to this script
    python3 game/data/maps/check_maps.py a.json b.json   # just these
    python3 game/data/maps/check_maps.py --render district_two.json

Every map (v1 and v2) is checked for format, exact point symmetry (tiles, starts and the
alternating mirrored pairs of resources, masts and sites) and reachability. Maps with
"ruleset": "v2" also get the layout rules: base content per side, site free space, build and
turret room, choke widths, natural defensibility, masts and the sim's A* budget.

Movement matches the sim's A* (game/sim/pathfinder.gd): 8-connected, octile costs 10/14, no
corner cutting (a diagonal step needs both orthogonal neighbours open). Path lengths are in
tiles. Exit code 0 means every map passed.
"""
import argparse
import glob
import heapq
import json
import math
import os
import sys
from collections import deque

HERE = os.path.dirname(os.path.abspath(__file__))

HQ_SIZE = 4                 # buildings.json hq w/h; footprint top-left = start - 2
DEPOT_SIZE = 3              # depot/barracks/factory/lab
TURRET_SIZE = 2
HQ_VISION = 9               # hq vision 9000 mt -> explored disc at tick 0
BASE_RADIUS = 10            # rules.base_radius_tiles: nodes within this of a drop-off belong to it
ANCHOR_RADIUS = 8           # turret anchor_radius (centre to centre)
TAKEN_RADIUS = 6            # spec-v2 §7: a site is "taken" by a drop-off within 6 tiles
SIM_MAX_EXPAND = 5000       # sim.gd _compute_path: pf.find(..., 5000, ...)
CUT_CAP = 16                # max-flow is capped here (reported as ">=16")

# v2 layout rules (docs/maps.md). Distances are euclidean, HQ centre to node centre or to the
# depot centre of a site.
HOME_NODES = (5, 1000, 100)
NATURAL_NODES = (4, 1500, 100)
THIRD_NODES = (4, 1500, 100)
CENTRE_NODES = (1, 2000, 150)
HOME_NODE_DIST = (5.0, 7.0)
NATURAL_DIST = (14.0, 18.0)
THIRD_DIST = (24.0, 32.0)
CENTRE_NODE_FROM_MID = 10.0
NATURAL_WIDTH = (3, 4)      # natural approach width (min vertex cut)
THIRD_MIN_WIDTH = 5         # thirds are in "more open ground"
MIN_NODE_FREE_NEIGHBOURS = 5
MIN_BUILD_SPOTS = 3
MIN_TURRET_SPOTS = 3
CHOKE_MIN = 3
PER_MAP = {
    "district_two": {"size": (72, 72), "thirds": (2, 2)},
    "canal_cross": {"size": (64, 64), "thirds": (2, 2), "crossings": (9, 12)},
    "long_haul": {"size": (80, 80), "thirds": (2, 3), "min_rush": 70.0},
}
SITE_KINDS = ("home", "natural", "third", "centre")

DIRS = [(0, -1), (1, 0), (0, 1), (-1, 0), (1, -1), (1, 1), (-1, 1), (-1, -1)]   # pathfinder.gd order
COSTS = [10, 10, 10, 10, 14, 14, 14, 14]


class Report:
    def __init__(self):
        self.errors = []
        self.info = []

    def err(self, msg):
        self.errors.append(msg)

    def check(self, ok, msg):
        if not ok:
            self.err(msg)
        return ok


class Map:
    def __init__(self, path, d):
        self.path = path
        self.d = d
        self.name = str(d.get("name", os.path.basename(path)))
        self.W = int(d["width"])
        self.H = int(d["height"])
        self.rows = [str(r) for r in d["tiles"]]
        self.v2 = d.get("ruleset") == "v2"
        self.starts = [(s["x"], s["y"]) for s in d["starts"]]
        self.nodes = [r for r in d.get("resources", [])]
        self.masts = [(m["x"], m["y"]) for m in d.get("masts", [])]
        self.sites = [(s["x"], s["y"], s["kind"]) for s in d.get("sites", [])]

    # --- geometry helpers -------------------------------------------------------------------
    def idx(self, x, y):
        return y * self.W + x

    def inside(self, x, y):
        return 0 <= x < self.W and 0 <= y < self.H

    def tile(self, x, y):
        return self.rows[y][x]

    def mirror(self, x, y):
        return self.W - 1 - x, self.H - 1 - y

    def hq_tl(self, i):
        sx, sy = self.starts[i]
        return int(sx) - HQ_SIZE // 2, int(sy) - HQ_SIZE // 2

    def hq_centre(self, i):
        return float(self.starts[i][0]), float(self.starts[i][1])

    @staticmethod
    def site_centre(s):
        return s[0] + DEPOT_SIZE / 2.0, s[1] + DEPOT_SIZE / 2.0

    def build_blocked(self):
        """block[] as the sim has it at tick 0: terrain, HQ footprints, nodes, (v2) masts."""
        W, H = self.W, self.H
        self.terrain = [False] * (W * H)
        for y in range(H):
            row = self.rows[y]
            for x in range(W):
                if row[x] == "#":
                    self.terrain[y * W + x] = True
        self.hq_tiles = set()
        for i in range(2):
            tx, ty = self.hq_tl(i)
            for y in range(ty, ty + HQ_SIZE):
                for x in range(tx, tx + HQ_SIZE):
                    if self.inside(x, y):
                        self.hq_tiles.add(self.idx(x, y))
        self.node_tiles = {}
        for k, r in enumerate(self.nodes):
            if self.inside(r["x"], r["y"]):
                self.node_tiles[self.idx(r["x"], r["y"])] = k
        self.mast_tiles = {}
        for k, (x, y) in enumerate(self.masts):
            if self.inside(x, y):
                self.mast_tiles[self.idx(x, y)] = k
        self.blocked = list(self.terrain)
        for t in self.hq_tiles:
            self.blocked[t] = True
        for t in self.node_tiles:
            self.blocked[t] = True
        if self.v2:
            for t in self.mast_tiles:
                self.blocked[t] = True

    def neighbours(self, t, blocked=None):
        """8-connected moves without corner cutting (pathfinder.gd)."""
        b = self.blocked if blocked is None else blocked
        W, H = self.W, self.H
        x, y = t % W, t // W
        for d in range(8):
            dx, dy = DIRS[d]
            nx, ny = x + dx, y + dy
            if nx < 0 or ny < 0 or nx >= W or ny >= H:
                continue
            n = ny * W + nx
            if b[n]:
                continue
            if d >= 4 and (b[y * W + nx] or b[ny * W + x]):
                continue
            yield n, COSTS[d]

    def ring(self, tx, ty, w, h, pad=1):
        """Tiles of the rectangle [tx-pad, tx+w-1+pad] x [ty-pad, ty+h-1+pad] minus the footprint."""
        out = []
        for y in range(ty - pad, ty + h + pad):
            for x in range(tx - pad, tx + w + pad):
                if tx <= x < tx + w and ty <= y < ty + h:
                    continue
                if self.inside(x, y):
                    out.append(self.idx(x, y))
        return out

    def open_ring(self, tx, ty, w, h):
        return [t for t in self.ring(tx, ty, w, h) if not self.blocked[t]]

    def dijkstra(self, sources, blocked=None):
        INF = float("inf")
        dist = [INF] * (self.W * self.H)
        pq = []
        for s in sources:
            if dist[s] != 0:
                dist[s] = 0
                pq.append((0, s))
        heapq.heapify(pq)
        while pq:
            dd, t = heapq.heappop(pq)
            if dd > dist[t]:
                continue
            for n, c in self.neighbours(t, blocked):
                nd = dd + c
                if nd < dist[n]:
                    dist[n] = nd
                    heapq.heappush(pq, (nd, n))
        return dist


# --- the sim's A* (pathfinder.gd find), to measure expansions against max_expand -------------
def sim_astar(m, sx, sy, rect, flip, max_expand=SIM_MAX_EXPAND):
    x0, y0, x1, y1 = rect
    W, H = m.W, m.H
    nm1 = W * H - 1
    block = m.blocked

    def heur(x, y):
        dx = x0 - x if x < x0 else (x - x1 if x > x1 else 0)
        dy = y0 - y if y < y0 else (y - y1 if y > y1 else 0)
        return 10 * dx + 4 * dy if dx > dy else 10 * dy + 4 * dx

    def e2(x, y):
        dx = x0 - x if x < x0 else (x - x1 if x > x1 else 0)
        dy = y0 - y if y < y0 else (y - y1 if y > y1 else 0)
        return min(dx * dx + dy * dy, 32767)

    if x0 <= sx <= x1 and y0 <= sy <= y1:
        return True, 0, 0
    start = sy * W + sx
    g = {start: 0}
    closed = set()
    hs = heur(sx, sy)
    heap = [(hs, hs, e2(sx, sy), nm1 - start if flip else start)]
    exp = 0
    while heap:
        f, hh, _, key = heapq.heappop(heap)
        idx = nm1 - key if flip else key
        if idx in closed:
            continue
        closed.add(idx)
        if hh == 0:
            return True, exp, g[idx]
        exp += 1
        if exp > max_expand:
            return False, exp, None
        cx, cy = idx % W, idx // W
        gi = g[idx]
        for d in range(8):
            nx, ny = cx + DIRS[d][0], cy + DIRS[d][1]
            if nx < 0 or ny < 0 or nx >= W or ny >= H:
                continue
            n = ny * W + nx
            if block[n] or n in closed:
                continue
            if d >= 4 and (block[cy * W + nx] or block[ny * W + cx]):
                continue
            ng = gi + COSTS[d]
            if n not in g or ng < g[n]:
                g[n] = ng
                nh = heur(nx, ny)
                heapq.heappush(heap, (ng + nh, nh, e2(nx, ny), nm1 - n if flip else n))
    return False, exp, None


# --- vertex-capacity max-flow (min vertex cut between two tile sets) ---------------------------
def min_vertex_cut(m, sources, sinks, removed=None, cap=CUT_CAP):
    """Number of vertex-disjoint paths from `sources` to `sinks` (tiles), i.e. the width in tiles
    of the narrowest gap separating them. Source and sink tiles are uncuttable."""
    W = m.W
    blocked = list(m.blocked)
    if removed:
        for t in removed:
            blocked[t] = True
    S = set(t for t in sources if not blocked[t])
    T = set(t for t in sinks if not blocked[t])
    if not S or not T:
        return 0
    if S & T:
        return cap
    vflow = {}          # tile -> flow through its in->out edge (0/1)
    aflow = {}          # (i, j) -> flow on arc i_out -> j_in
    nbr = {}

    def nb(t):
        r = nbr.get(t)
        if r is None:
            r = [n for n, _ in m.neighbours(t, blocked)]
            nbr[t] = r
        return r

    flow = 0
    while flow < cap:
        # BFS over (tile, side): side 0 = in-node, 1 = out-node
        parent = {}
        q = deque()
        for s in S:
            st = (s, 1)
            parent[st] = None
            q.append(st)
        found = None
        while q and found is None:
            cur = q.popleft()
            t, side = cur
            if side == 0:
                if t in T:
                    found = cur
                    break
                inf = t in S
                if inf or vflow.get(t, 0) < 1:
                    nxt = (t, 1)
                    if nxt not in parent:
                        parent[nxt] = cur
                        q.append(nxt)
                for j in nb(t):          # cancel flow that arrived from j_out
                    if aflow.get((j, t), 0) > 0:
                        nxt = (j, 1)
                        if nxt not in parent:
                            parent[nxt] = cur
                            q.append(nxt)
            else:
                for j in nb(t):
                    nxt = (j, 0)
                    if nxt not in parent:
                        parent[nxt] = cur
                        q.append(nxt)
                if t not in S and vflow.get(t, 0) > 0:
                    nxt = (t, 0)
                    if nxt not in parent:
                        parent[nxt] = cur
                        q.append(nxt)
        if found is None:
            break
        cur = found
        while parent[cur] is not None:
            prev = parent[cur]
            (pt, ps), (ct, cs) = prev, cur
            if pt == ct:
                if ps == 0 and cs == 1:
                    if pt not in S and pt not in T:
                        vflow[pt] = vflow.get(pt, 0) + 1
                else:
                    vflow[pt] = vflow.get(pt, 0) - 1
            elif ps == 1 and cs == 0:
                aflow[(pt, ct)] = aflow.get((pt, ct), 0) + 1
            else:   # in -> out across an arc: cancelling ct_out -> pt_in
                aflow[(ct, pt)] = aflow.get((ct, pt), 0) - 1
            cur = prev
        flow += 1
    return flow


def euclid(a, b):
    return math.hypot(a[0] - b[0], a[1] - b[1])


def node_centre(r):
    return r["x"] + 0.5, r["y"] + 0.5


def fmt_path(cost):
    if cost is None or cost == float("inf"):
        return "unreach"
    return "%.1f" % (cost / 10.0)


# --- the checks -------------------------------------------------------------------------------
def check_format(m, rep):
    d = m.d
    for k in ("name", "width", "height", "starts", "tiles", "resources"):
        rep.check(k in d, "missing key '%s'" % k)
    rep.check(m.W % 2 == 0 and m.H % 2 == 0, "size %dx%d is not even" % (m.W, m.H))
    rep.check(len(m.rows) == m.H, "tiles has %d rows, height is %d" % (len(m.rows), m.H))
    for y, r in enumerate(m.rows):
        if len(r) != m.W:
            rep.err("row %d has length %d, width is %d" % (y, len(r), m.W))
        bad = set(r) - set(".#~")
        if bad:
            rep.err("row %d has characters %s (only . # ~)" % (y, sorted(bad)))
    rep.check(len(m.starts) == 2, "starts must have 2 entries")
    for s in m.starts:
        rep.check(all(float(v).is_integer() for v in s), "start %s is not integral" % (s,))
    for r in m.nodes:
        rep.check(r.get("type") == "brass_node", "resource %s: type must be brass_node" % r)
        rep.check(m.inside(r["x"], r["y"]), "resource %s off the map" % r)
        rep.check(int(r.get("amount", 0)) > 0, "resource %s has no amount" % r)
    if m.v2:
        for k in ("masts", "sites"):
            rep.check(k in d, "v2 map missing key '%s'" % k)
        for s in m.sites:
            rep.check(s[2] in SITE_KINDS, "site %s: kind must be one of %s" % (s, SITE_KINDS))
    else:
        rep.check(not m.masts and not m.sites, "a v1 map has masts or sites")


def check_symmetry(m, rep):
    W, H = m.W, m.H
    bad = 0
    for y in range(H):
        for x in range(W):
            mx, my = m.mirror(x, y)
            if m.tile(x, y) != m.tile(mx, my):
                bad += 1
                if bad <= 5:
                    rep.err("tile (%d,%d)=%r but its mirror (%d,%d)=%r" % (x, y, m.tile(x, y), mx, my, m.tile(mx, my)))
    if bad > 5:
        rep.err("... %d asymmetric tiles in total" % bad)
    s0, s1 = m.starts
    rep.check((s1[0], s1[1]) == (W - s0[0], H - s0[1]),
              "start 1 %s is not the mirror of start 0 %s (expected (%s,%s))" % (s1, s0, W - s0[0], H - s0[1]))

    def pairs(items, mirror_of, same, label, pos, half=0.5):
        if len(items) % 2:
            rep.err("%s: odd count %d (must alternate mirrored pairs)" % (label, len(items)))
            return
        seen = set()
        for k in range(0, len(items), 2):
            a, b = items[k], items[k + 1]
            if mirror_of(a) != pos(b) or not same(a, b):
                rep.err("%s %d,%d: %s and %s are not a mirrored pair" % (label, k, k + 1, a, b))
            pa = pos(a)
            ca = (pa[0] + half, pa[1] + half)
            if euclid(ca, m.hq_centre(0)) > euclid(ca, m.hq_centre(1)) + 1e-9:
                rep.err("%s %d: the first of each pair must be side 0's (nearer start 0): %s" % (label, k, a))
            for it in (a, b):
                if pos(it) in seen:
                    rep.err("%s: duplicate position %s" % (label, pos(it)))
                seen.add(pos(it))

    pairs(m.nodes, lambda r: m.mirror(r["x"], r["y"]),
          lambda a, b: (a.get("type"), int(a.get("amount", 0)), int(a.get("yield_pct", 100)))
          == (b.get("type"), int(b.get("amount", 0)), int(b.get("yield_pct", 100))),
          "resources", lambda r: (r["x"], r["y"]))
    pairs(m.masts, lambda p: m.mirror(*p), lambda a, b: True, "masts", lambda p: p)
    pairs(m.sites, lambda s: (W - DEPOT_SIZE - s[0], H - DEPOT_SIZE - s[1]),
          lambda a, b: a[2] == b[2], "sites", lambda s: (s[0], s[1]), DEPOT_SIZE / 2.0)


def check_objects(m, rep):
    """HQ footprints, nodes and masts sit on open ground and do not overlap."""
    for i in range(2):
        tx, ty = m.hq_tl(i)
        for y in range(ty - 1, ty + HQ_SIZE + 1):
            for x in range(tx - 1, tx + HQ_SIZE + 1):
                foot = tx <= x < tx + HQ_SIZE and ty <= y < ty + HQ_SIZE
                if not m.inside(x, y):
                    rep.check(not foot, "HQ %d footprint off the map at (%d,%d)" % (i, x, y))
                    if m.v2 and not foot:
                        rep.err("HQ %d ring off the map at (%d,%d)" % (i, x, y))
                    continue
                t = m.idx(x, y)
                if foot or m.v2:
                    what = "footprint" if foot else "ring"
                    rep.check(m.tile(x, y) != "#", "HQ %d %s on terrain at (%d,%d)" % (i, what, x, y))
                    rep.check(t not in m.node_tiles, "HQ %d %s on a node at (%d,%d)" % (i, what, x, y))
                    rep.check(t not in m.mast_tiles, "HQ %d %s on a mast at (%d,%d)" % (i, what, x, y))
    for r in m.nodes:
        if m.inside(r["x"], r["y"]):
            rep.check(m.tile(r["x"], r["y"]) != "#", "node (%d,%d) on terrain" % (r["x"], r["y"]))
    for (x, y) in m.masts:
        if not rep.check(m.inside(x, y), "mast (%d,%d) off the map" % (x, y)):
            continue
        rep.check(m.tile(x, y) == ".", "mast (%d,%d) must be on plain ground '.'" % (x, y))
        rep.check(m.idx(x, y) not in m.node_tiles, "mast (%d,%d) on a node" % (x, y))


def check_reachability(m, rep, out):
    """BFS from HQ 0 (8-connected, no corner cutting) over open tiles."""
    tx, ty = m.hq_tl(0)
    src = m.open_ring(tx, ty, HQ_SIZE, HQ_SIZE)
    seen = [False] * (m.W * m.H)
    q = deque()
    for s in src:
        seen[s] = True
        q.append(s)
    while q:
        t = q.popleft()
        for n, _ in m.neighbours(t):
            if not seen[n]:
                seen[n] = True
                q.append(n)
    out["reach"] = seen
    tx1, ty1 = m.hq_tl(1)
    rep.check(any(seen[t] for t in m.open_ring(tx1, ty1, HQ_SIZE, HQ_SIZE)), "start 1 is not reachable from start 0")
    need = MIN_NODE_FREE_NEIGHBOURS if m.v2 else 1
    worst = 9
    for r in m.nodes:
        x, y = r["x"], r["y"]
        n = sum(1 for t in m.ring(x, y, 1, 1) if seen[t])
        worst = min(worst, n)
        rep.check(n >= need, "node (%d,%d) has %d reachable neighbour tiles (need %d)" % (x, y, n, need))
    out["node_min_free"] = worst if m.nodes else None
    for (x, y, kind) in m.sites:
        for yy in range(y, y + DEPOT_SIZE):
            for xx in range(x, x + DEPOT_SIZE):
                if m.inside(xx, yy) and not seen[m.idx(xx, yy)]:
                    rep.err("site %s (%d,%d): footprint tile (%d,%d) is not reachable" % (kind, x, y, xx, yy))
    for (x, y) in m.masts:
        for t in m.ring(x, y, 1, 1):
            if not seen[t]:
                rep.err("mast (%d,%d): neighbour (%d,%d) is blocked or unreachable" % (x, y, t % m.W, t // m.W))
    pockets = [t for t in range(m.W * m.H) if not m.blocked[t] and not seen[t]]
    if pockets:
        rep.err("%d open tiles cannot be reached from the starts, e.g. %s"
                % (len(pockets), [(t % m.W, t // m.W) for t in pockets[:6]]))


def classify_nodes(m, rep):
    """Assign each node to its nearest site (depot centre); returns {site index: [node index]}."""
    groups = {k: [] for k in range(len(m.sites))}
    if not m.sites:
        return groups
    for i, r in enumerate(m.nodes):
        c = node_centre(r)
        best = min(range(len(m.sites)), key=lambda k: (euclid(c, Map.site_centre(m.sites[k])), k))
        groups[best].append(i)
    return groups


def check_v2_layout(m, rep, out):
    W, H = m.W, m.H
    cfg = PER_MAP.get(m.name, {})
    if "size" in cfg:
        rep.check((W, H) == cfg["size"], "%s must be %dx%d" % (m.name, cfg["size"][0], cfg["size"][1]))
    # --- sites per side
    side_sites = {0: [], 1: []}
    for k, s in enumerate(m.sites):
        side_sites[k % 2].append(k)
    for side in (0, 1):
        kinds = [m.sites[k][2] for k in side_sites[side]]
        lo, hi = cfg.get("thirds", (2, 3))
        rep.check(kinds.count("home") == 1, "side %d needs exactly 1 home site" % side)
        rep.check(kinds.count("natural") == 1, "side %d needs exactly 1 natural site" % side)
        rep.check(lo <= kinds.count("third") <= hi, "side %d needs %d-%d third sites, has %d" % (side, lo, hi, kinds.count("third")))
        rep.check(kinds.count("centre") == 1, "side %d needs exactly 1 centre site" % side)
    # --- masts
    rep.check(len(m.masts) in (4, 6), "%d masts (need 4 or 6)" % len(m.masts))
    for (x, y) in m.masts:
        for t in m.ring(x, y, 1, 1):
            xx, yy = t % W, t // W
            rep.check(not m.blocked[t], "mast (%d,%d): neighbour (%d,%d) is not open" % (x, y, xx, yy))
        for i in range(2):
            tx, ty = m.hq_tl(i)
            rep.check(not (tx - 2 <= x < tx + HQ_SIZE + 2 and ty - 2 <= y < ty + HQ_SIZE + 2),
                      "mast (%d,%d) crowds HQ %d" % (x, y, i))
    # --- site free space: 3x3 footprint + 1 ring open, no node/mast/HQ, sites apart
    rects = []
    for k, (x, y, kind) in enumerate(m.sites):
        label = "site %d %s (%d,%d)" % (k, kind, x, y)
        if not rep.check(x >= 1 and y >= 1 and x + DEPOT_SIZE + 1 <= W and y + DEPOT_SIZE + 1 <= H,
                         "%s: footprint + ring leaves the map" % label):
            continue
        for yy in range(y - 1, y + DEPOT_SIZE + 1):
            for xx in range(x - 1, x + DEPOT_SIZE + 1):
                t = m.idx(xx, yy)
                rep.check(m.tile(xx, yy) in ".~", "%s: (%d,%d) is terrain" % (label, xx, yy))
                rep.check(t not in m.node_tiles, "%s: touches node (%d,%d)" % (label, xx, yy))
                rep.check(t not in m.mast_tiles, "%s: touches mast (%d,%d)" % (label, xx, yy))
                rep.check(t not in m.hq_tiles, "%s: touches an HQ at (%d,%d)" % (label, xx, yy))
        rects.append((x - 1, y - 1, x + DEPOT_SIZE, y + DEPOT_SIZE, k))
    for a in range(len(rects)):
        for b in range(a + 1, len(rects)):
            ax0, ay0, ax1, ay1, ka = rects[a]
            bx0, by0, bx1, by1, kb = rects[b]
            if ax0 <= bx1 and bx0 <= ax1 and ay0 <= by1 and by0 <= ay1:
                rep.err("sites %d and %d overlap (footprint + ring)" % (ka, kb))
    # --- node groups: counts, amounts, yields, distances, base radius
    groups = classify_nodes(m, rep)
    spec = {"home": HOME_NODES, "natural": NATURAL_NODES, "third": THIRD_NODES, "centre": CENTRE_NODES}
    totals = {0: 0, 1: 0}
    for k, (x, y, kind) in enumerate(m.sites):
        side = k % 2
        g = groups[k]
        n, amt, yp = spec[kind]
        rep.check(len(g) == n, "site %d %s (%d,%d): %d nodes nearest to it, expected %d" % (k, kind, x, y, len(g), n))
        for i in g:
            r = m.nodes[i]
            rep.check(int(r["amount"]) == amt and int(r.get("yield_pct", 100)) == yp,
                      "node (%d,%d) at a %s site: amount %s yield %s, expected %d at %d%%"
                      % (r["x"], r["y"], kind, r["amount"], r.get("yield_pct", 100), amt, yp))
            rep.check(("yield_pct" in r) == (yp != 100), "node (%d,%d): give yield_pct only when it is not 100" % (r["x"], r["y"]))
            totals[side] += int(r["amount"])
        sc = Map.site_centre(m.sites[k])
        hq = m.hq_centre(side)
        dist_hq = euclid(sc, hq)
        if kind == "home":
            # the HQ is the home drop-off; the home site is a spare depot spot that reads as
            # taken from tick 0. Measured depot centre to HQ centre: the only mirror-symmetric
            # choice (a site's x,y corner maps to the far corner of its mirror).
            rep.check(dist_hq <= TAKEN_RADIUS, "home site %d: depot centre %.1f tiles from its HQ (max %d)" % (k, dist_hq, TAKEN_RADIUS))
            for i in g:
                dn = euclid(node_centre(m.nodes[i]), hq)
                rep.check(HOME_NODE_DIST[0] <= dn <= HOME_NODE_DIST[1],
                          "home node (%d,%d) is %.2f tiles from HQ %d (want %.0f-%.0f)" % (m.nodes[i]["x"], m.nodes[i]["y"], dn, side, HOME_NODE_DIST[0], HOME_NODE_DIST[1]))
        else:
            for i in range(2):
                rep.check(euclid(sc, m.hq_centre(i)) > TAKEN_RADIUS, "site %d %s is within %d tiles of HQ %d" % (k, kind, TAKEN_RADIUS, i))
            for i in g:
                dn = euclid(node_centre(m.nodes[i]), sc)
                rep.check(dn <= BASE_RADIUS - 2, "node (%d,%d) is %.1f tiles from its %s depot (max %d)" % (m.nodes[i]["x"], m.nodes[i]["y"], dn, kind, BASE_RADIUS - 2))
        if kind == "natural":
            rep.check(NATURAL_DIST[0] <= dist_hq <= NATURAL_DIST[1], "natural site %d is %.1f tiles from HQ %d (want %.0f-%.0f)" % (k, dist_hq, side, NATURAL_DIST[0], NATURAL_DIST[1]))
        if kind == "third":
            rep.check(THIRD_DIST[0] <= dist_hq <= THIRD_DIST[1], "third site %d is %.1f tiles from HQ %d (want %.0f-%.0f)" % (k, dist_hq, side, THIRD_DIST[0], THIRD_DIST[1]))
        if kind == "centre":
            for i in g:
                dm = euclid(node_centre(m.nodes[i]), (W / 2.0, H / 2.0))
                rep.check(dm <= CENTRE_NODE_FROM_MID, "centre node (%d,%d) is %.1f tiles from the map centre (max %.0f)" % (m.nodes[i]["x"], m.nodes[i]["y"], dm, CENTRE_NODE_FROM_MID))
        # base radius: a drop-off here counts only its own group's nodes (both centre nodes
        # may count at a centre site, which is shared)
        own = set(g)
        if kind == "centre":
            # the rich pair is shared: the other centre node may also be in range
            own |= set(i for kk in groups if m.sites[kk][2] == "centre" for i in groups[kk])
        # (drop-off centre, must every node of this group be within the base radius of it?)
        centres = [(sc, kind != "home")]
        if kind == "home":
            centres.append((hq, True))
        for c, need_own in centres:
            for i, r in enumerate(m.nodes):
                dn = euclid(node_centre(r), c)
                if i in own:
                    if need_own and i in g:
                        rep.check(dn <= BASE_RADIUS, "node (%d,%d) is %.1f tiles from its %s drop-off (base radius %d)" % (r["x"], r["y"], dn, kind, BASE_RADIUS))
                else:
                    rep.check(dn > BASE_RADIUS, "foreign node (%d,%d) is within %d tiles of the %s site %d" % (r["x"], r["y"], BASE_RADIUS, kind, k))
    rep.check(totals[0] == totals[1], "node totals differ per side: %s" % totals)
    out["totals"] = totals
    out["groups"] = groups


def sim_build_spots(m, p, explored, bw=DEPOT_SIZE, bh=DEPOT_SIZE, n=3):
    """sim.gd _build_spots(p, hq, bw, bh, n) at tick 0."""
    W, H = m.W, m.H
    tx_hq, ty_hq = m.hq_tl(p)
    cx = tx_hq + HQ_SIZE // 2
    cy = ty_hq + HQ_SIZE // 2
    dirx = 1 if cx < W // 2 else -1
    diry = 1 if cy < H // 2 else -1
    outl = []
    for r in range(4, 13):
        for k in range(-r, r + 1):
            for side in range(2):
                if side == 0:
                    tx = cx + dirx * r - (bw // 2)
                    ty = cy + k * diry - (bh // 2)
                else:
                    tx = cx + k * dirx - (bw // 2)
                    ty = cy + diry * r - (bh // 2)
                if tx < 1 or ty < 1 or tx + bw + 1 > W or ty + bh + 1 > H:
                    continue
                ok = True
                for yy in range(ty - 1, ty + bh + 1):
                    for xx in range(tx - 1, tx + bw + 1):
                        kk = yy * W + xx
                        if m.blocked[kk] or not explored[kk]:
                            ok = False
                            break
                    if not ok:
                        break
                if ok:
                    if not any(abs(s[0] - tx) < bw + 1 and abs(s[1] - ty) < bh + 1 for s in outl):
                        outl.append((tx, ty))
                        if len(outl) >= n:
                            return outl
    return outl


def hq_explored(m, p):
    """Tiles explored at tick 0 by the HQ alone (sim.gd _update_fog / _circle)."""
    W, H = m.W, m.H
    ex = [False] * (W * H)
    sx, sy = m.starts[p]
    # _tile_of_p: player 1 rounds an exact tile boundary down to the previous tile
    cx, cy = int(sx), int(sy)
    if p == 1:
        cx, cy = cx - 1, cy - 1
    r = HQ_VISION
    for dy in range(-r, r + 1):
        hw = 0
        while (hw + 1) * (hw + 1) + dy * dy <= r * r + r:
            hw += 1
        yy = cy + dy
        if 0 <= yy < H:
            for xx in range(max(cx - hw, 0), min(cx + hw, W - 1) + 1):
                ex[yy * W + xx] = True
    return ex


def turret_spots(m, centre, own_rect):
    """Greedy count of disjoint open 2x2 spots whose centre is within ANCHOR_RADIUS of `centre`."""
    W, H = m.W, m.H
    used = set()
    count = 0
    ox0, oy0, ox1, oy1 = own_rect
    r = ANCHOR_RADIUS + 1
    for ty in range(int(centre[1]) - r, int(centre[1]) + r):
        for tx in range(int(centre[0]) - r, int(centre[0]) + r):
            if tx < 0 or ty < 0 or tx + TURRET_SIZE > W or ty + TURRET_SIZE > H:
                continue
            if euclid((tx + 1.0, ty + 1.0), centre) > ANCHOR_RADIUS:
                continue
            tiles = [(tx + a) + (ty + b) * W for a in range(2) for b in range(2)]
            ok = True
            for t in tiles:
                x, y = t % W, t // W
                if m.blocked[t] or t in used or (ox0 <= x <= ox1 and oy0 <= y <= oy1):
                    ok = False
                    break
            if ok:
                used.update(tiles)
                count += 1
    return count


def check_room(m, rep, out):
    full = [True] * (m.W * m.H)
    spots = {}
    for p in range(2):
        start = sim_build_spots(m, p, hq_explored(m, p))
        anytime = sim_build_spots(m, p, full)
        spots[p] = (len(start), len(anytime))
        rep.check(len(start) >= MIN_BUILD_SPOTS, "HQ %d: only %d build spots (3x3 + walkway) at tick 0" % (p, len(start)))
        rep.check(len(anytime) >= MIN_BUILD_SPOTS, "HQ %d: only %d build spots (3x3 + walkway)" % (p, len(anytime)))
    out["build_spots"] = spots
    tur = {}
    for p in range(2):
        tx, ty = m.hq_tl(p)
        n = turret_spots(m, m.hq_centre(p), (tx, ty, tx + HQ_SIZE - 1, ty + HQ_SIZE - 1))
        tur["hq%d" % p] = n
        rep.check(n >= MIN_TURRET_SPOTS, "HQ %d: room for only %d turrets within %d tiles" % (p, n, ANCHOR_RADIUS))
    for k, (x, y, kind) in enumerate(m.sites):
        n = turret_spots(m, Map.site_centre(m.sites[k]), (x, y, x + DEPOT_SIZE - 1, y + DEPOT_SIZE - 1))
        tur[k] = n
        rep.check(n >= MIN_TURRET_SPOTS, "site %d %s: room for only %d turrets within %d tiles" % (k, kind, n, ANCHOR_RADIUS))
    out["turrets"] = tur


def check_chokes(m, rep, out, enforce):
    """Terrain passages are at least CHOKE_MIN tiles wide:
    (a) every open tile lies in some fully open 3x3 square,
    (b) the 3x3 squares form one connected space (a 3-wide blob can slide everywhere),
    (c) separate terrain obstacles (and the map border) are at least 3 tiles apart (euclidean gap)."""
    W, H = m.W, m.H
    terr = m.terrain
    n = CHOKE_MIN
    problems = []
    valid = set()
    for y in range(H - n + 1):
        for x in range(W - n + 1):
            if all(not terr[(y + b) * W + x + a] for a in range(n) for b in range(n)):
                valid.add((x, y))
    uncovered = []
    for y in range(H):
        for x in range(W):
            if terr[y * W + x]:
                continue
            if not any((x - a, y - b) in valid for a in range(n) for b in range(n)):
                uncovered.append((x, y))
    if uncovered:
        problems.append("%d open tiles are in a passage narrower than %d, e.g. %s" % (len(uncovered), n, uncovered[:6]))
    comps = 0
    seen = set()
    for v in sorted(valid):
        if v in seen:
            continue
        comps += 1
        q = deque([v])
        seen.add(v)
        while q:
            cx, cy = q.popleft()
            for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1)):
                nv = (cx + dx, cy + dy)
                if nv in valid and nv not in seen:
                    seen.add(nv)
                    q.append(nv)
    if comps != 1:
        problems.append("a %dx%d blob cannot reach everywhere (%d separate areas)" % (n, n, comps))
    # (c) obstacle components (8-connected); ones touching the border merge into it (id 0)
    comp = [-1] * (W * H)
    cid = 0
    for t in range(W * H):
        if not terr[t] or comp[t] >= 0:
            continue
        cid += 1
        q = deque([t])
        comp[t] = cid
        members = [t]
        while q:
            u = q.popleft()
            ux, uy = u % W, u // W
            for dx in (-1, 0, 1):
                for dy in (-1, 0, 1):
                    vx, vy = ux + dx, uy + dy
                    if 0 <= vx < W and 0 <= vy < H:
                        v = vy * W + vx
                        if terr[v] and comp[v] < 0:
                            comp[v] = cid
                            q.append(v)
                            members.append(v)
        if any(u % W in (0, W - 1) or u // W in (0, H - 1) for u in members):
            for u in members:
                comp[u] = 0
    narrow = []
    for t in range(W * H):
        if not terr[t]:
            continue
        x, y = t % W, t // W
        c = comp[t]
        if c != 0:
            for g in (x, y, W - 1 - x, H - 1 - y):
                if g < n:
                    narrow.append(((x, y), "border", g))
        for dy in range(-n, n + 1):
            for dx in range(-n, n + 1):
                ox, oy = x + dx, y + dy
                if not (0 <= ox < W and 0 <= oy < H):
                    continue
                o = oy * W + ox
                if not terr[o] or comp[o] == c or o < t:
                    continue
                gx, gy = max(0, abs(dx) - 1), max(0, abs(dy) - 1)
                if gx * gx + gy * gy < n * n:
                    narrow.append(((x, y), (ox, oy), round(math.hypot(gx, gy), 2)))
    if narrow:
        problems.append("%d obstacle pairs closer than %d tiles, e.g. %s" % (len(narrow), n, narrow[:4]))
    out["chokes"] = "ok" if not problems else "narrow"
    for p in problems:
        if enforce:
            rep.err("choke: " + p)
        else:
            rep.info.append("choke (not enforced for v1): " + p)


def check_widths(m, rep, out):
    """Approach width of each non-home site: the min vertex cut between the site and the enemy
    HQ, not counting routes through the own main. The own main is every tile nearer (by path)
    to the own HQ than to both the site and the enemy HQ. The natural must sit behind a 3-4
    tile choke; thirds are in the open."""
    widths = {}
    hq_d = out["hq_dist"]
    for k, (x, y, kind) in enumerate(m.sites):
        if kind == "home":
            continue
        side = k % 2
        foot = [m.idx(xx, yy) for yy in range(y, y + DEPOT_SIZE) for xx in range(x, x + DEPOT_SIZE)]
        dsite = m.dijkstra(foot)
        own, enemy = hq_d[side], hq_d[1 - side]
        removed = [t for t in range(m.W * m.H) if own[t] < dsite[t] and own[t] < enemy[t]]
        etx, ety = m.hq_tl(1 - side)
        w = min_vertex_cut(m, foot, m.ring(etx, ety, HQ_SIZE, HQ_SIZE), removed)
        widths[k] = w
        if kind == "natural":
            rep.check(NATURAL_WIDTH[0] <= w <= NATURAL_WIDTH[1],
                      "natural site %d: approach width %d (must sit behind a %d-%d tile choke)" % (k, w, NATURAL_WIDTH[0], NATURAL_WIDTH[1]))
        elif kind == "third":
            rep.check(w >= THIRD_MIN_WIDTH, "third site %d: approach width %d (thirds are in the open: >= %d)" % (k, w, THIRD_MIN_WIDTH))
    out["widths"] = widths
    t0x, t0y = m.hq_tl(0)
    t1x, t1y = m.hq_tl(1)
    out["start_cut"] = min_vertex_cut(m, m.ring(t0x, t0y, HQ_SIZE, HQ_SIZE), m.ring(t1x, t1y, HQ_SIZE, HQ_SIZE))
    cfg = PER_MAP.get(m.name, {})
    if "crossings" in cfg:
        lo, hi = cfg["crossings"]
        rep.check(lo <= out["start_cut"] <= hi, "%s: the crossings between the sides total %d tiles (want %d-%d: 3 bridges of 3-4)" % (m.name, out["start_cut"], lo, hi))


def unit_start_tile(m, p):
    """The HQ ring tile nearest the map centre (where the first worker spawns)."""
    tx, ty = m.hq_tl(p)
    cxm, cym = m.W / 2.0, m.H / 2.0
    best = None
    for t in m.open_ring(tx, ty, HQ_SIZE, HQ_SIZE):
        x, y = t % m.W, t // m.W
        d = (x + 0.5 - cxm) ** 2 + (y + 0.5 - cym) ** 2
        key = (d, (m.W * m.H - 1 - t) if p == 1 else t)
        if best is None or key < best[0]:
            best = (key, t)
    return best[1]


def check_astar(m, rep, out):
    """The sim gives up after SIM_MAX_EXPAND A* expansions and walks to the closest tile found,
    so every key route must resolve inside that budget."""
    W = m.W
    worst = (0, None)
    fails = []
    targets = []
    for i in range(2):
        tx, ty = m.hq_tl(i)
        targets.append(("HQ%d" % i, (tx - 1, ty - 1, tx + HQ_SIZE, ty + HQ_SIZE)))
    for k, (x, y, kind) in enumerate(m.sites):
        targets.append(("site%d" % k, (x - 1, y - 1, x + DEPOT_SIZE, y + DEPOT_SIZE)))
    for (x, y) in m.masts:
        targets.append(("mast(%d,%d)" % (x, y), (x - 1, y - 1, x + 1, y + 1)))
    for r in m.nodes:
        targets.append(("node(%d,%d)" % (r["x"], r["y"]), (r["x"] - 1, r["y"] - 1, r["x"] + 1, r["y"] + 1)))
    sources = []
    for p in range(2):
        sources.append(("HQ%d" % p, p, unit_start_tile(m, p)))
    for k, (x, y, kind) in enumerate(m.sites):
        sources.append(("site%d" % k, k % 2, m.idx(x + 1, y + 1)))
    for (sname, p, st) in sources:
        for (tname, rect) in targets:
            if sname == tname:
                continue
            if not sname.startswith("HQ") and not tname.startswith("HQ"):
                continue    # site sources only path to the HQs
            ok, exp, _ = sim_astar(m, st % W, st // W, rect, p == 1)
            if exp > worst[0]:
                worst = (exp, "%s->%s" % (sname, tname))
            if not ok:
                fails.append("%s->%s" % (sname, tname))
    out["astar"] = worst
    if fails:
        rep.err("A* needs more than %d expansions (the sim would stop short) on %d routes, e.g. %s"
                % (SIM_MAX_EXPAND, len(fails), fails[:5]))


def check_map(path):
    rep = Report()
    out = {}
    try:
        with open(path) as f:
            d = json.load(f)
        m = Map(path, d)
    except (OSError, ValueError, KeyError, TypeError) as e:
        rep.err("cannot load: %s" % e)
        return None, rep, out
    try:
        check_format(m, rep)
        if rep.errors:
            return m, rep, out
        m.build_blocked()
        check_symmetry(m, rep)
        check_objects(m, rep)
        check_reachability(m, rep, out)
        out["hq_dist"] = [m.dijkstra(m.open_ring(*m.hq_tl(i), HQ_SIZE, HQ_SIZE)) for i in range(2)]
        tx1, ty1 = m.hq_tl(1)
        out["rush"] = min([out["hq_dist"][0][t] for t in m.ring(tx1, ty1, HQ_SIZE, HQ_SIZE)] + [float("inf")])
        check_chokes(m, rep, out, enforce=m.v2)
        if m.v2:
            check_v2_layout(m, rep, out)
            check_room(m, rep, out)
            check_widths(m, rep, out)
            check_astar(m, rep, out)
            cfg = PER_MAP.get(m.name, {})
            if "min_rush" in cfg:
                rep.check(out["rush"] / 10.0 > cfg["min_rush"], "%s: rush path %.1f tiles (want > %.0f)" % (m.name, out["rush"] / 10.0, cfg["min_rush"]))
        out["complete"] = True
    except (KeyError, TypeError, ValueError, IndexError) as e:
        rep.err("malformed map (%s: %s)" % (type(e).__name__, e))
    return m, rep, out


def rect_path(m, dist, x0, y0, x1, y1):
    best = float("inf")
    for y in range(y0, y1 + 1):
        for x in range(x0, x1 + 1):
            if m.inside(x, y):
                best = min(best, dist[m.idx(x, y)])
    return best


def print_table(m, out):
    W, H = m.W, m.H
    print("  rush path HQ0->HQ1: %s tiles (straight line %.1f)" % (fmt_path(out.get("rush")), euclid(m.hq_centre(0), m.hq_centre(1))))
    if "start_cut" in out:
        print("  narrowest separation of the two starts: %d tiles; terrain chokes: %s; fewest free tiles around a node: %s"
              % (out["start_cut"], out.get("chokes"), out.get("node_min_free")))
    if "astar" in out:
        print("  sim A* worst case: %d expansions (%s), budget %d" % (out["astar"][0], out["astar"][1], SIM_MAX_EXPAND))
    if "build_spots" in out:
        print("  HQ build spots (tick 0 / explored): %s;  turret room HQ0/HQ1: %d/%d"
              % ("  ".join("p%d %d/%d" % (p, a, b) for p, (a, b) in sorted(out["build_spots"].items())),
                 out["turrets"]["hq0"], out["turrets"]["hq1"]))
    hd = out["hq_dist"]
    if not m.v2:
        for side in (0, 1):
            nodes = [r for r in m.nodes if euclid(node_centre(r), m.hq_centre(side)) < euclid(node_centre(r), m.hq_centre(1 - side))]
            print("  side %d: %d nodes nearer it, %d brass" % (side, len(nodes), sum(int(r["amount"]) for r in nodes)))
        return
    print("  %-4s %-8s %-9s %5s %6s %6s %5s %6s %s" % ("side", "kind", "site", "nodes", "brass", "path", "euclid", "width", "turrets"))
    for k, (x, y, kind) in enumerate(m.sites):
        side = k % 2
        g = out["groups"].get(k, [])
        p = rect_path(m, hd[side], x - 1, y - 1, x + DEPOT_SIZE, y + DEPOT_SIZE)
        e = euclid(Map.site_centre(m.sites[k]), m.hq_centre(side))
        w = out["widths"].get(k)
        print("  %-4d %-8s %-9s %5d %6d %6s %6.1f %5s %6s"
              % (side, kind, "(%d,%d)" % (x, y), len(g), sum(int(m.nodes[i]["amount"]) for i in g), fmt_path(p), e,
                 "-" if w is None else (">=%d" % w if w >= CUT_CAP else str(w)), out["turrets"].get(k)))
    for (x, y) in m.masts:
        p0 = rect_path(m, hd[0], x - 1, y - 1, x + 1, y + 1)
        p1 = rect_path(m, hd[1], x - 1, y - 1, x + 1, y + 1)
        print("  mast (%d,%d): path from HQ0 %s, from HQ1 %s" % (x, y, fmt_path(p0), fmt_path(p1)))
    print("  brass per side: side 0 %d, side 1 %d" % (out["totals"][0], out["totals"][1]))


def render(m):
    W, H = m.W, m.H
    grid = [list(r) for r in m.rows]
    for (x, y, kind) in m.sites:
        for yy in range(y, y + DEPOT_SIZE):
            for xx in range(x, x + DEPOT_SIZE):
                if m.inside(xx, yy):
                    grid[yy][xx] = "S"
    for i in range(2):
        tx, ty = m.hq_tl(i)
        for yy in range(ty, ty + HQ_SIZE):
            for xx in range(tx, tx + HQ_SIZE):
                if m.inside(xx, yy):
                    grid[yy][xx] = "H"
    for r in m.nodes:
        grid[r["y"]][r["x"]] = "$"
    for (x, y) in m.masts:
        grid[y][x] = "M"
    print("    " + "".join(str(x // 10) if x % 10 == 0 else " " for x in range(W)))
    print("    " + "".join(str(x % 10) for x in range(W)))
    for y in range(H):
        print("%3d " % y + "".join(grid[y]))
    print("    H start (HQ)  $ brass node  M mast  S site (depot spot)  # blocked  ~ decoration")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("files", nargs="*", help="map JSON files (default: every *.json in %s)" % HERE)
    ap.add_argument("--render", action="store_true", help="also print each map as ASCII")
    args = ap.parse_args()
    files = args.files or sorted(glob.glob(os.path.join(HERE, "*.json")))
    failed = 0
    for path in files:
        m, rep, out = check_map(path)
        name = m.name if m else os.path.basename(path)
        status = "OK" if not rep.errors else "FAIL (%d)" % len(rep.errors)
        size = "%dx%d %s" % (m.W, m.H, "v2" if m.v2 else "v1") if m else "?"
        print("== %s (%s): %s" % (name, size, status))
        if m and out.get("complete"):
            print_table(m, out)
        for line in rep.info:
            print("  note: " + line)
        for e in rep.errors:
            print("  ERROR: " + e)
        if args.render and m:
            render(m)
        if rep.errors:
            failed += 1
        print()
    print("%d of %d maps passed" % (len(files) - failed, len(files)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
