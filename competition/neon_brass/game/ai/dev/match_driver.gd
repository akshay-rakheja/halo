extends RefCounted
## Minimal decision scheduler for AI-lane dev/tests (the real one is runner/match_runner.gd).
## Follows spec §8 for scripted bots: cost 0, commands applied immediately, next
## decision after the returned wait. Works with FakeWorld or the real Sim (duck-typed:
## submit/step/observe/winner/tick).

const Factory = preload("res://ai/controller_factory.gd")


## Returns {"winner", "ticks", "decisions":[n0,n1], "commands":[n0,n1], "rejected":[n0,n1], "errors":{code:n}}
static func run(world: Object, controllers: Array, max_ticks: int, on_decision: Callable = Callable()) -> Dictionary:
	var ready := [0, 0]
	var decisions := [0, 0]
	var n_cmds := [0, 0]
	var n_rej := [0, 0]
	var errors := {}
	while world.tick < max_ticks and world.winner() < 0:
		for p in 2:
			if world.tick < ready[p]:
				continue
			var obs: Dictionary = world.observe(p)
			var d: Dictionary = await controllers[p].decide(obs, {"tick": world.tick, "last_cost": {"ms": 0, "ticks": 0}, "time_mode": "fixed"})
			decisions[p] += 1
			var wait := 1
			for c in d.commands:
				if c.tool == "wait":
					wait = int(c.ticks)
					continue
				n_cmds[p] += 1
				var r: Dictionary = world.submit(p, c)
				if not r.ok:
					n_rej[p] += 1
					errors[r.error] = int(errors.get(r.error, 0)) + 1
			if on_decision.is_valid():
				on_decision.call(p, obs, d)
			ready[p] = world.tick + max(1, wait)
		world.step()
	return {"winner": world.winner(), "ticks": world.tick, "decisions": decisions,
		"commands": n_cmds, "rejected": n_rej, "errors": errors}
