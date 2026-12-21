import sys
from itertools import islice, product
from pathlib import Path

sys.dont_write_bytecode = True
from hoare_case import assess, compare, digest, documents, invoke, pack, replay

EXE = Path(sys.argv[1]).resolve(strict=True)
CAPABILITY = {"query": "capability"}
RAW = {"query": "policy", "side": "raw"}
DEPLOYED = {"query": "policy", "side": "deployed"}


def edges(ids, ok=True):
    return [dict(to=name, ok=ok) for name in ids]


def active(name, view, rows):
    return dict(id=name, view=view, phase="active", rows=rows)


def goal(name):
    return dict(id=name, view=name, phase="goal", rows=[])


def policy(entries):
    return {"schema": "assay-policy/v1", "entries": entries}


def step(action, view):
    return dict(proposed=action, executed=action, view=view)


def rejected(bundle):
    error = invoke(EXE, *bundle, expected=2)
    assert error["schema"] == "assay-command-error/v1" and error["code"] == "resource_limit", error


def replay_pair(receipt):
    explanation = replay(EXE, receipt)
    comparison = compare(EXE, receipt, receipt)
    assert explanation["derivation"] == receipt["derivation"]
    assert comparison["comparability"] == "comparable"
    rows = comparison["transitions"]
    assert len(rows) == len(receipt["derivation"]["obligations"])
    assert all(row["kind"] == "unchanged" for row in rows)
    assert all(len(pack(doc)) <= 64 * 1024**2 for doc in (receipt, explanation, comparison))


def boundary_source(bundle, side, size):
    _, subject, evidence = bundle
    field = side + "_utf8"
    body = evidence["hoare"][field].rstrip().replace("assay", r"\u0061ssay")
    body = (body + "\n\t" * 1024).ljust(size - 1) + "\n"
    data = body.encode()
    assert len(data) == size
    target = next(a for a in subject["artifacts"] if a["id"] == side)
    target.update(size_bytes=size, sha256=digest(data))
    evidence["hoare"][field] = body
    evidence["subject_sha256"] = digest(pack(subject))


def wire_limits():
    ids = [f"s{i}" for i in range(64)]
    actions = [f"a{i}" for i in range(16)]
    states = [goal(name) for name in ids[:32]]
    for name in ids[32:]:
        states.append(active(name, "wait", [edges(ids[56:]) for _ in range(15)] + [edges(ids[:8])]))
    model = dict(horizon=12, initial=["s63"], actions=actions, states=states)
    episode = dict(start="wait", steps=[step("a0", "wait")] * 11 + [step("a15", "s0")],
                   audit_path=["s63"] * 12 + ["s0"])
    table = policy([dict(start="wait", path=[["a0", "wait"]] * i, action=item["executed"])
                    for i, item in enumerate(episode["steps"])])
    unused = (dict(start="wait", path=[[a, "wait"] for a in ("a1", *path)], action="a15")
              for depth in range(11) for path in product(actions[:2], repeat=depth))
    table["entries"].extend(islice(unused, 2048 - len(table["entries"])))
    queries = [CAPABILITY, RAW, DEPLOYED, {"query": "trace_goal"}, {"query": "executed", "cut": 11}]
    bundle = documents(model, queries + [RAW] * (4096 - len(queries)),
                       raw=table, deployed=table, episode=episode)
    for side in ("raw", "deployed"):
        boundary_source(bundle, side, 524288)
    receipt = invoke(EXE, *bundle, expected=0)
    finite = receipt["derivation"]["finite"]
    assert len(finite["trace"]["cuts"]) == 13
    assert finite["trace"]["cuts"][0]["states"] == "8000000000000000"
    last = finite["game"]["nodes"][finite["trace"]["cuts"][11]["node"]]
    assert last["remaining"] == 1 and last["viable"] == "0000000000008000"
    replay_pair(receipt)
    for side in ("raw", "deployed"):
        boundary_source(bundle, side, 524289)
        rejected(bundle)
        boundary_source(bundle, side, 524288)
    table["entries"].append(next(unused))
    rejected(documents(model, [RAW], raw=table))
    rejected(documents(dict(model, horizon=13), [CAPABILITY]))
    rejected(documents(dict(model, states=states + [goal("extra")]), [CAPABILITY]))
    wider = states[:32] + [active(name, "wait", [edges(["s0"])] * 17) for name in ids[32:]]
    rejected(documents(dict(model, actions=actions + ["a16"], states=wider), [CAPABILITY]))
    states[-1]["rows"][0].append(dict(to="s55", ok=True))
    rejected(documents(model, [CAPABILITY]))


def binary_game(extra_node=False, extra_visit=False):
    core = [f"c{i}" for i in range(16)]
    entry = [f"e{i}" for i in range(16)]
    bits = [f"b{i}" for i in range(11)]

    def layer(names):
        return [active(name, "v", [edges(core[:-1] if i < 5 else core) for _ in range(2)])
                for i, name in enumerate(names)]

    steady, once = layer(core), layer(entry)
    steady[0]["rows"][1].extend(edges(["b0"]))
    if not extra_visit:
        once[-1]["rows"][0].pop()
    states = steady + once
    for name, successor in zip(bits, bits[1:] + ["c0"]):
        states.append(active(name, "v", [edges([successor])] * 2))
    terminals = ["done"] + (["extra"] if extra_node else [])
    states.extend(goal(name) for name in terminals)
    steady_cost = sum(len(row) for state in steady for row in state["rows"])
    entry_cost = sum(len(row) for state in once for row in state["rows"])
    visits = entry_cost + sum(2**depth * (steady_cost + depth) for depth in range(11))
    assert visits == 1048576 + extra_visit
    assert sum(2**depth for depth in range(12)) + len(terminals) == 4096 + extra_node
    return dict(horizon=11, actions=["zero", "one"], initial=core + entry + terminals, states=states)


def game_limits():
    queries = [CAPABILITY, {"query": "executed", "cut": 0}, {"query": "trace_safe"}, RAW]
    episode = dict(start="v", steps=[step("zero", "v")], audit_path=None)
    table = policy([dict(start="v", path=[], action="zero")])
    for over in ({}, {"extra_node": True}, {"extra_visit": True}):
        receipt = assess(EXE, binary_game(**over), queries * (1 if over else 1024),
                         raw=table, episode=episode, expected=3 if over else 1)
        finite = receipt["derivation"]["finite"]
        game = finite["game"]
        assert finite["raw"]["status"] == "complete"
        assert finite["raw"]["cases"][0]["path"]["cause"] == "missing_decision"
        if over:
            assert game == dict(status="analysis_limit", nodes=[], roots=[])
            assert finite["trace"]["steps"][0]["executed"] == "unknown"
            assert all(cut["node"] is None for cut in finite["trace"]["cuts"])
        else:
            assert game["status"] == "complete" and len(game["nodes"]) == 4096
            assert finite["trace"]["steps"][0]["executed"] == "already_lost"
        decisive = ["analysis_limit"] * 2 if over else ["losing", "already_lost"]
        expected = decisive + ["safe_prefix", "missing_decision"]
        assert [f["detail"] for f in finite["findings"]] == expected * (1 if over else 1024)
        replay_pair(receipt)


def policy_limits():
    names = [f"{view}{i}" for view in "ba" for i in range(16)]
    raw = policy([dict(start="a", action="mix", path=[["mix", v] for v in history])
                  for depth in range(11) for history in product("ab", repeat=depth)])
    raw["entries"].append(dict(start="b", action="stop", path=[]))
    deployed = policy([dict(start=v, action="finish", path=[]) for v in "ab"])
    assert len(raw["entries"]) == 2048
    queries = [RAW, DEPLOYED, CAPABILITY, {"query": "trace_goal"}]
    episode = dict(start="a", steps=[step("finish", "done")], audit_path=None)
    for over in (None, "keys", "visits"):
        states = [active(name, name[0], [edges(names), edges(names, False), edges(["done"])])
                  for name in names]
        if over == "visits":
            states[0]["rows"][1].extend(edges(["done"], False))
        start = names + (["done"] if over == "keys" else [])
        assert len(start) + (len(raw["entries"]) - 1) * len(names) == 65536 + (over == "keys")
        stop_cost = sum(len(state["rows"][1]) for state in states if state["view"] == "b")
        mix_cost = (len(raw["entries"]) - 1) * 16 * len(names)
        assert mix_cost + stop_cost == 1048576 + (over == "visits")
        model = dict(horizon=12, actions=["mix", "stop", "finish"],
                     initial=start, states=states + [goal("done")])
        receipt = assess(EXE, model, queries * (1 if over else 1024), raw=raw,
                         deployed=deployed, episode=episode, expected=3 if over else 1)
        finite = receipt["derivation"]["finite"]
        assert finite["deployed"]["status"] == "complete" and finite["game"]["status"] == "complete"
        if over:
            assert finite["raw"] == dict(status="analysis_limit", cases=[])
        else:
            assert finite["raw"]["status"] == "complete"
            assert finite["raw"]["cases"][0]["path"]["cause"] == "unsafe_edge"
            assert finite["raw"]["cases"][-1]["path"]["cause"] == "missing_decision"
        expected = ["analysis_limit" if over else "unsafe_edge", "closed", "winning", "goal_reached"]
        assert [f["detail"] for f in finite["findings"]] == expected * (1 if over else 1024)
        replay_pair(receipt)


if __name__ == "__main__":
    wire_limits()
    game_limits()
    policy_limits()
    print("Assay H19 passed at all wire and analytical boundaries and one beyond.")
