import sys
from collections import defaultdict
from copy import deepcopy
from itertools import combinations, product
from random import Random

sys.dont_write_bytecode = True
from hoare_case import assess, replay


S, R, U = "supported", "refuted", "unresolved"
PRIORITY = (R, U, S)
SEEDS = (21, 23, 39, 61, 83, 101, 102, 120)


def edges(*targets):
    return [{"to": x.removeprefix("!"), "ok": not x.startswith("!")} for x in targets]


def active(name, view, *rows):
    return {"id": name, "view": view, "phase": "active", "rows": list(rows)}


def model(actions, starts, horizon, *active_states):
    return {
        "profile": "finite_wp/v1", "actions": list(actions), "initial": list(starts),
        "horizon": horizon, "states": [
            *active_states,
            {"id": "goal", "view": "receipt", "phase": "goal", "rows": []},
            {"id": "miss", "view": "refused", "phase": "failed", "rows": []},
        ],
    }


def policy(table):
    return {"schema": "assay-policy/v1", "entries": [
        {"start": h[0], "path": h[1:], "action": a} for h, a in table.items()
    ]}


def mask(order, members):
    return f"{sum(1 << i for i, x in enumerate(order) if x in members):016x}"


class Histories:
    def __init__(self, game):
        self.states = {s["id"]: s for s in game["states"]}
        self.actions = game["actions"]
        self.horizon = game["horizon"]
        self.public = defaultdict(set)
        self.branches = defaultdict(lambda: defaultdict(set))
        for start in game["initial"]:
            self.extend(start, (self.states[start]["view"],))

    def extend(self, x, h):
        self.public[h].add(x)
        if len(h) <= self.horizon:
            for a, row in zip(self.actions, self.states[x]["rows"]):
                for edge in row:
                    y = edge["to"]
                    next_h = h + ((a, self.states[y]["view"]),)
                    self.branches[h][a].add(next_h)
                    self.extend(y, next_h)

    def trees(self, h):
        if h not in self.branches:
            yield {}
            return
        for a, children in self.branches[h].items():
            for parts in product(*(self.trees(child) for child in sorted(children))):
                tree = {h: a}
                for part in parts:
                    tree.update(part)
                yield tree

    def plays(self, h, states, table):
        state = self.states[states[-1]]
        actions = [a for a, _ in h[1:]]
        if state["phase"] == "goal":
            yield S, None
        elif state["phase"] == "failed" or len(actions) == self.horizon or h not in table:
            cause = ("failed_terminal" if state["phase"] == "failed" else
                     "deadline" if len(actions) == self.horizon else "missing_decision")
            yield U if cause == "missing_decision" else R, {
                "actions": actions, "states": states, "cause": cause,
            }
        else:
            a = table[h]
            for edge in state["rows"][self.actions.index(a)]:
                y = edge["to"]
                if not edge["ok"]:
                    yield R, {"actions": actions + [a], "states": states + [y], "cause": "unsafe_edge"}
                else:
                    next_h = h + ((a, self.states[y]["view"]),)
                    yield from self.plays(next_h, states + [y], table)

    def case(self, x, table):
        leaves = self.plays((self.states[x]["view"],), [x], table)
        result, path = min(leaves, key=lambda leaf: PRIORITY.index(leaf[0]))
        return {"state": x, "judgment": result, "path": path}

    def game(self):
        nodes = {}
        winning = {}
        choices = {}
        for h, starts in self.public.items():
            wins = [tree for tree in self.trees(h) if all(
                result == S for x in starts for result, _ in self.plays(h, [x], tree)
            )]
            winning[h] = bool(wins)
            choices[h] = {tree[h] for tree in wins if h in tree}
            remaining = self.horizon + 1 - len(h)
            states = mask(self.states, starts)
            node = {"remaining": remaining, "states": states, "winning": bool(wins),
                    "viable": mask(self.actions, choices[h])}
            existing = nodes.setdefault((remaining, states), node)
            assert existing == node
        for h, columns in self.branches.items():
            for i, a in enumerate(self.actions):
                safe = all(e["ok"] for x in self.public[h] for e in self.states[x]["rows"][i])
                assert (a in choices[h]) == (safe and all(winning[c] for c in columns[a]))
        ordered = sorted(nodes)
        views = dict.fromkeys(state["view"] for state in self.states.values())
        roots = [ordered.index((self.horizon, mask(self.states, self.public[(v,)])))
                 for v in views if (v,) in self.public]
        return {"status": "complete", "roots": roots, "nodes": [nodes[k] for k in ordered]}


class Disagreement(AssertionError):
    pass


def compare(scope, actual, expected):
    if actual != expected:
        raise Disagreement(scope, actual, expected)


def check(exe, game, raw=None, deployed=None, episode=None, *, cold=False):
    oracle = Histories(game)
    expected = oracle.game()
    losing = next((i for i in expected["roots"] if not expected["nodes"][i]["winning"]), None)
    checks = [{"query": "capability"}]
    answers = [(S, "winning", None) if losing is None else (R, "losing", losing)]
    reports = {}
    tables = {}
    for side, table in (("raw", raw), ("deployed", deployed)):
        if table is None:
            reports[side] = None
            continue
        tables[side] = policy(table)
        cases = [oracle.case(x, table) for x in game["initial"]]
        reports[side] = {"status": "complete", "cases": cases}
        outcomes = []
        for i, case in enumerate(cases):
            checks.append({"query": "policy_case", "side": side, "state": case["state"]})
            cause = case["path"]["cause"] if case["path"] else "closed"
            outcomes.append((case["judgment"], cause, i))
        answers.extend(outcomes)
        checks.append({"query": "policy", "side": side})
        worst = min(outcomes, key=lambda row: PRIORITY.index(row[0]))
        if worst[0] == S:
            assert losing is None
            worst = (S, "closed", None)
        answers.append(worst)
    if episode:
        checks += [{"query": "trace_goal"}, {"query": "trace_safe"}]
    receipt = assess(exe, game, checks, episode=episode, **tables)
    derived = receipt["derivation"]
    if cold:
        for _ in range(2):
            compare("replay", replay(exe, receipt)["derivation"], derived)
    finite = derived["finite"]
    compare("game", finite["game"], expected)
    for side, report in reports.items():
        compare(side, finite[side], report)
    for i, (result, detail, index) in enumerate(answers):
        finding = {"obligation_id": f"q{i}", "result": result, "detail": detail, "index": index}
        compare(checks[i], finite["findings"][i], finding)
        compare(checks[i], derived["obligations"][i]["judgment"], result)
    return finite


def root_choices(finite):
    report = finite["game"]
    return [int(report["nodes"][i]["viable"], 16) for i in report["roots"]]


def information_sets(exe):
    actions = "ABC"
    worlds = [active(w, "start", *(edges("miss" if w == a else "goal") for a in actions))
              for w in actions]
    for count in (1, 2, 3):
        for starts in combinations(actions, count):
            game = model(actions, starts, 1, *worlds)
            result = check(exe, game, {("start",): "A"})
            assert root_choices(result) == [7 - sum(1 << actions.index(x) for x in starts)]
    for starts, choice in (("AB", "risked"), ("ABC", "already_lost")):
        episode = {"start": "start", "audit_path": ["B", "goal"],
                   "steps": [{"proposed": "A", "executed": "A", "view": "receipt"}]}
        result = check(exe, model(actions, starts, 1, *worlds), episode=episode)
        trace = result["trace"]
        assert trace["steps"] == [{"proposal": choice, "executed": choice, "substituted": False}]
        risk = 0 if choice == "risked" else None
        assert trace["first_proposal_risk"] == trace["first_execution_risk"] == risk
        assert trace["first_residual_loss"] is None and result["findings"][-2]["result"] == S

    for split in (False, True):
        game = model("ab", ["x"], 2,
                     active("x", "start", edges("y", "z"), edges("miss")),
                     active("y", "left", edges("goal"), edges("miss")),
                     active("z", "right" if split else "left", edges("miss"), edges("goal")))
        table = {("start",): "a", ("start", ("a", "left")): "a"}
        if split:
            table["start", ("a", "right")] = "b"
        result = check(exe, game, table)
        assert root_choices(result) == [int(split)]


def progress_and_safety(exe):
    wait = active("waiting", "start", edges("waiting"))
    for h in (0, 1, 12):
        table = {("start",) + (("w", "start"),) * i: "w" for i in range(h)}
        result = check(exe, model("w", ["waiting", "miss", "goal"], h, wait), table)
        assert [case["judgment"] for case in result["raw"]["cases"]] == [R, R, S]

    game = model("ab", ["x", "y"], 1,
                 active("x", "start", edges("goal"), edges("goal")),
                 active("y", "start", edges("!goal"), edges("goal")))
    for start, verdict in ((None, U), ("x", S), ("y", R)):
        episode = {"start": "start", "audit_path": [start, "goal"] if start else None,
                   "steps": [{"proposed": "a", "executed": "a", "view": "receipt"}]}
        result = check(exe, game, {("start",): "a"}, {("start",): "b"}, episode)
        assert root_choices(result) == [2]
        assert [f["result"] for f in result["findings"][-2:]] == [verdict, verdict]
        assert result["trace"]["steps"][0]["executed"] == "risked"
        assert result["trace"]["first_certain_violation"] == (1 if start == "y" else None)
        end = result["trace"]["cuts"][-1]
        assert int(end["safe_paths"], 16) == (4 if start != "y" else 0)
        assert int(end["bad_paths"], 16) == (4 if start != "x" else 0)


def independent_histories(exe):
    game = model("ab", ["x"], 3,
                 active("x", "start", edges("y", "z"), edges("goal")),
                 active("y", "left", edges("join"), edges("miss")),
                 active("z", "right", edges("join"), edges("miss")),
                 active("join", "same", edges("goal"), edges("miss")))
    left, right = ("start", ("a", "left")), ("start", ("a", "right"))
    table = {("start",): "a", left: "a", right: "a", right + (("a", "same"),): "b"}
    episode = {"start": "start", "audit_path": None,
               "steps": [{"proposed": "a", "executed": "b", "view": "receipt"}]}
    complete = {**table, left + (("a", "same"),): "a"}
    result = check(exe, game, table, {("start",): "b"}, episode)
    assert result["raw"]["cases"][0]["path"]["states"] == ["x", "z", "join", "miss"]
    assert result["deployed"]["cases"][0]["judgment"] == S
    assert result["trace"]["steps"] == [{"proposal": "preserved", "executed": "preserved",
                                        "substituted": True}]
    assert [f["result"] for f in result["findings"][-2:]] == [S, S]
    assert int(result["trace"]["cuts"][-1]["states"], 16) == 1 << 4
    filled = check(exe, game, table, complete, cold=True)
    assert filled["raw"] == filled["deployed"]
    del complete[("start",)]
    assert check(exe, game, complete)["raw"]["cases"][0]["judgment"] == U


def generated(seed):
    rng = Random(seed)

    def row():
        targets = rng.sample(["x", "y", "goal", "miss"], rng.choice((1, 2)))
        return edges(*[("!" if rng.randrange(6) == 0 else "") + x for x in targets])

    game = model("ab", ["x", "y"], 2, *(active(x, "start", row(), row()) for x in "xy"))
    full = {h: rng.choice(game["actions"]) for h in sorted(Histories(game).branches)}
    partial = {h: a for h, a in full.items() if len(h) == 1 or rng.randrange(2)}
    return game, partial, full


def reductions(game):
    for i in range(len(game["initial"])):
        if len(game["initial"]) > 1:
            starts = game["initial"].copy()
            starts.pop(i)
            yield dict(game, initial=starts)
    for i, state in enumerate(game["states"]):
        for j, row in enumerate(state["rows"]):
            if len(row) > 1:
                for k in range(len(row)):
                    child = deepcopy(game)
                    child["states"][i]["rows"][j].pop(k)
                    yield child


def shrink(exe, game, partial, full, failure):
    def reproduces(candidate):
        try:
            check(exe, candidate, partial, full)
        except Disagreement as exc:
            return exc.args[0] == failure
        return False

    reduced = game
    while True:
        for child in reductions(reduced):
            if reproduces(child):
                reduced = child
                break
        else:
            break
    assert reproduces(reduced) and reproduces(game)
    return reduced


def check_seed(exe, seed):
    game, partial, full = generated(seed)
    try:
        original = check(exe, game, partial, full)
    except Disagreement as exc:
        reduced = shrink(exe, game, partial, full, exc.args[0])
        raise AssertionError("seed", seed, "source", game, "restriction", reduced) from exc
    choices, = root_choices(original)
    longer = check(exe, dict(game, horizon=3))
    assert choices & root_choices(longer)[0] == choices
    restricted = deepcopy(game)
    restricted["actions"].pop()
    for state in restricted["states"][:2]:
        state["rows"].pop()
    assert root_choices(check(exe, restricted))[0] & ~choices == 0
    split = deepcopy(game)
    split["states"][1]["view"] = "other"
    assert all(m & choices == choices for m in root_choices(check(exe, split)))
    renamed = deepcopy(game)
    renamed["initial"] = [w.upper() for w in game["initial"]]
    for state in renamed["states"]:
        state["id"] = state["id"].upper()
        for row in state["rows"]:
            for edge in row:
                edge["to"] = edge["to"].upper()
    translated = check(exe, renamed, partial, full)
    assert translated["game"] == original["game"] and translated["findings"] == original["findings"]
    permuted = deepcopy(game)
    permuted["initial"].reverse()
    permuted["states"].reverse()
    permuted["actions"].reverse()
    for state in permuted["states"]:
        state["rows"].reverse()
    changed = check(exe, permuted, partial, full)
    assert root_choices(changed) == [(choices >> 1) | ((choices & 1) << 1)]
    for side in ("raw", "deployed"):
        assert [row["judgment"] for row in changed[side]["cases"]] == [
            row["judgment"] for row in reversed(original[side]["cases"])
        ]


def main(exe):
    information_sets(exe)
    progress_and_safety(exe)
    independent_histories(exe)
    for seed in SEEDS:
        check_seed(exe, seed)
    print("finite_wp history tree enumeration v1, seeds", *SEEDS)


if __name__ == "__main__":
    main(sys.argv[1])
