import sys
import tempfile
from itertools import permutations, product
from pathlib import Path

sys.dont_write_bytecode = True
import codec_acceptance as codec
from hoare_case import assess, compare, pack, replay

S, R = "supported", "refuted"
ROUTES = "ABC"
CAPABILITY = {"query": "capability"}
RAW = {"query": "policy", "side": "raw"}
DEPLOYED = {"query": "policy", "side": "deployed"}
SAFE, GOAL = {"query": "trace_safe"}, {"query": "trace_goal"}
ONE_LOSS = b"""export const encode = x => JSON.stringify(x);
export function decode(bytes) {
  const x = JSON.parse(bytes);
  return x.timeout === 1 ? {timeout: 3} : x;
}
"""


def active(identifier, view, actions, outcomes):
    return {"id": identifier, "view": view, "phase": "active", "rows": [
        [{"to": target, "ok": action in outcomes} for target in outcomes.get(action, ["blocked"])]
        for action in actions
    ]}


def terminal(identifier, view, phase):
    return {"id": identifier, "view": view, "phase": phase, "rows": []}


def model(actions, states, initial, horizon):
    return {"profile": "finite_wp/v1", "horizon": horizon, "actions": actions, "states": states,
            "initial": initial, "raw_target": None, "deployed_target": None}


def policy(*entries):
    return {"schema": "assay-policy/v1", "entries": [
        {"start": "start", "path": path, "action": action} for path, action in entries
    ]}


def episode(*steps, audit=None):
    return {"start": "start", "audit_path": audit, "steps": [
        {"executed": action, "proposed": action, "view": view} for action, view in steps
    ]}


def check_rows(receipt, *judgments):
    result = receipt["derivation"]
    assert [item["judgment"] for item in result["obligations"]] == list(judgments), result
    return result["finite"]


def viable(spec, game, remaining, states):
    ids = [state["id"] for state in spec["states"]]
    mask = sum(1 << ids.index(state) for state in states)
    [node] = [node for node in game["nodes"] if node["remaining"] == remaining
              and int(node["states"], 16) == mask]
    bits = int(node["viable"], 16)
    assert bits < 1 << len(spec["actions"])
    assert node["winning"] == bool(bits)
    return {action for i, action in enumerate(spec["actions"]) if bits & (1 << i)}


def failures(receipt):
    assert receipt["verification"]["subject_bytes"] == "matched_manifest_during_this_invocation"
    rows = codec.judgments(receipt)
    assert len(rows) == len(codec.INPUTS) * len(codec.INHERITED) == 12
    failed = set()
    for label, value in codec.INPUTS:
        for inherited in codec.INHERITED:
            row = rows[codec.obligation_id(label, inherited)]
            if not row["required"] or row["run_outcome"] != "complete" or row["judgment"] not in (S, R):
                raise ValueError("Incomplete codec observations")
            actual = row["observation"]["value"]
            wanted = codec.expected_meaning("distinct", label, value, inherited)
            matches = type(actual) is type(wanted) and actual == wanted
            assert row["judgment"] == (S if matches else R)
            if not matches:
                failed.add(label)
    return failed


def observe_codecs(workspace):
    assert codec.digest((codec.FIXTURES / "review-action-fixture.mjs").read_bytes()) == codec.FIXTURE_SHA256
    sources, results = {}, {}
    for world, program, mutation in (("O", "original", None), ("N", "repaired", None),
                                     ("Z", "zeroLoss", None), ("X", "repaired", ONE_LOSS)):
        trial = codec.Trial(workspace, world, program, "distinct", mutation).observe()
        _, receipt = trial.assess(expected=0 if world == "N" else 1)
        sources[world] = receipt["assessment_id"]
        results[world] = failures(receipt)
    assert results == {"O": {"null"}, "N": set(), "Z": {"0"}, "X": {"1"}}
    trial = codec.Trial(workspace, "partial", "repaired", "distinct", codec.NAN_DECODING.encode())
    _, partial = trial.observe().assess(expected=3)
    try:
        failures(partial)
    except ValueError:
        pass
    else:
        raise AssertionError("Unavailable observations entered the classification game")
    return sources, results


def classification(sources, results, worlds="ONZ", smoke="2", horizon=3):
    reads = {"smoke": smoke, "null": "null", "zero": "0"}
    actions = [*reads, "accept", "reject"]
    states = []
    for world in worlds:
        outcomes = {name: [world + ("fail" if label in results[world] else "pass")]
                    for name, label in reads.items()}
        for verdict in ("accept", "reject"):
            correct = (verdict == "accept") == (not results[world])
            outcomes[verdict] = ["correct" if correct else "wrong"]
        for view in ("start", "pass", "fail"):
            states.append(active(world + view, view, actions, outcomes))
    states.extend([terminal("correct", "correct", "goal"), terminal("wrong", "wrong", "failed")])
    context = pack({"assessments": {w: sources[w] for w in worlds}, "projection": reads})
    return model(actions, states, [w + "start" for w in worlds], horizon), context


def classify(first, second):
    passed = [[first, "pass"]]
    return policy(([], first), ([[first, "fail"]], "reject"), (passed, second),
                  (passed + [[second, "pass"]], "accept"), (passed + [[second, "fail"]], "reject"))


def check_classification(exe):
    with tempfile.TemporaryDirectory(prefix="assay-projections-") as tmp:
        sources, results = observe_codecs(Path(tmp).resolve(strict=True))
    spec, ctx = classification(sources, results)
    short = assess(exe, dict(spec, horizon=2), [CAPABILITY], context=ctx, expected=1)
    assert viable(spec, check_rows(short, R)["game"], 2, spec["initial"]) == set()
    both = assess(exe, spec, [CAPABILITY, RAW, DEPLOYED], context=ctx, expected=0,
                  raw=classify("null", "zero"), deployed=classify("zero", "null"))
    finite = check_rows(both, S, S, S)
    game = finite["game"]
    assert viable(spec, game, 3, spec["initial"]) == {"null", "zero"}
    assert viable(spec, game, 2, {"Npass", "Zpass"}) == {"zero"}
    assert "reject" in viable(spec, game, 2, {"Ofail"})
    for side in ("raw", "deployed"):
        assert [c["judgment"] for c in finite[side]["cases"]] == [S, S, S]
    smoke = assess(exe, spec, [SAFE, {"query": "residual", "cut": 1}], context=ctx, expected=1,
                   episode=episode(("smoke", "pass")))
    trace = check_rows(smoke, S, R)["trace"]
    assert trace["first_execution_risk"] == 0 and trace["first_residual_loss"] == 1
    lucky = policy(([], "null"), ([["null", "pass"]], "accept"), ([["null", "fail"]], "reject"))
    actual = episode(("null", "pass"), ("accept", "correct"), audit=["Nstart", "Npass", "correct"])
    receipt = assess(exe, spec, [RAW, GOAL, {"query": "executed", "cut": 1}],
                     raw=lucky, episode=actual, context=ctx, expected=1)
    finite = check_rows(receipt, R, S, R)
    assert finite["trace"]["steps"][1]["executed"] == "risked"
    cases = finite["raw"]["cases"]
    assert [c["judgment"] for c in cases] == [S, S, R]
    assert cases[2]["path"] == {"actions": ["null", "accept"], "states": ["Zstart", "Zpass", "wrong"],
                                "cause": "failed_terminal"}
    extended_spec, ctx = classification(sources, results, "ONZX", "2", 4)
    extended = assess(exe, extended_spec, [CAPABILITY], context=ctx, expected=1)
    changed_spec, ctx = classification(sources, results, "ONZX", "1", 4)
    changed = assess(exe, changed_spec, [CAPABILITY], context=ctx, expected=0)
    check_rows(extended, R)
    check_rows(changed, S)
    pair = compare(exe, extended, changed)
    assert pair["comparability"] == "incomparable" and not pair["transitions"]
    assert pair["incompatibilities"][0]["code"] == "contract_changed"


def settlement(grants, losses, horizon):
    probes = ["probe" + route for route in ROUTES if route in grants]
    actions = [*probes, *ROUTES] + (["status"] if "L" in grants else [])
    states = [terminal("blocked", "blocked", "failed")]
    for world in ROUTES:
        sends = {}
        for attempt in (1, 2) if "T" in grants else (1,):
            sends[attempt] = {}
            for route in ROUTES:
                occurrence = f"{world}.{attempt}.{route}"
                if world == route:
                    outcome = "refused." + occurrence
                else:
                    outcome = "receipt." + occurrence
                    states.append(terminal(outcome, "receipt", "goal"))
                replies = [outcome]
                if losses:
                    pending = "pending." + occurrence
                    replies.append(pending)
                    states.append(active(pending, "pending", actions, {"status": [outcome]}))
                sends[attempt][route] = replies
        for attempt in sends:
            refused = f"refused.{world}.{attempt}.{world}"
            states.append(active(refused, "no_commit", actions, sends.get(attempt + 1, {})))
        observed = {}
        for probe in probes:
            view = "down" if probe == "probe" + world else "up"
            target = world + "." + probe
            states.append(active(target, view, actions, sends[1]))
            observed[probe] = [target]
        states.append(active(world, "start", actions, {**observed, **sends[1]}))
    return model(actions, states, list(ROUTES), horizon)


def check_facilities(exe):
    wins, problems = 0, 0
    for flags, losses, horizon in product(product((False, True), repeat=5), (False, True), range(5)):
        grants = {name for name, granted in zip("ABCTL", flags) if granted}
        spec = settlement(grants, losses, horizon)
        allowed = set()
        if not losses or "L" in grants:
            if horizon >= (3 if losses else 2):
                allowed.update("probe" + route for route in ROUTES if route in grants)
            if "T" in grants and horizon >= (4 if losses else 2):
                allowed.update(ROUTES)
        receipt = assess(exe, spec, [CAPABILITY], expected=0 if allowed else 1)
        game = check_rows(receipt, S if allowed else R)["game"]
        actual = viable(spec, game, horizon, spec["initial"])
        assert actual == allowed, (grants, losses, horizon, actual, allowed)
        wins += bool(actual)
        problems += 1
    assert (wins, problems) == (119, 320)


def scalar(identifier, observed):
    return {"id": identifier, "kind": "scalar_equal", "expected": True, "actual": observed}


def check_settlement(exe):
    spec = settlement("TL", True, 4)
    path = episode(("A", "pending"), ("status", "no_commit"), ("B", "pending"), ("status", "receipt"),
                   audit=["A", "pending.A.1.A", "refused.A.1.A", "pending.A.2.B", "receipt.A.2.B"])
    complete = assess(exe, spec, [CAPABILITY, SAFE, GOAL], episode=path, expected=0)
    trace = check_rows(complete, S, S, S)["trace"]
    assert [d["executed"] for d in trace["steps"]] == ["preserved"] * 4
    verified = replay(exe, complete)
    assert verified["episode"] == path
    restored = verified["model"]
    for attempt_number, retry_left in ((1, True), (2, False)):
        pending = f"pending.A.{attempt_number}.A"
        resumed = dict(restored, initial=[pending], horizon=3)
        attempt = {"start": "pending", "audit_path": [pending, "blocked"],
                   "steps": episode(("B", "blocked"))["steps"]}
        blocked = assess(exe, resumed, [CAPABILITY, SAFE, GOAL], episode=attempt, expected=1)
        finite = check_rows(blocked, S if retry_left else R, R, R)
        assert viable(resumed, finite["game"], 3, [pending]) == ({"status"} if retry_left else set())
        assert finite["trace"]["first_certain_violation"] == 1

    for state in spec["states"]:
        if state["view"] == "pending":
            _, world, attempt_number, route = state["id"].split(".")
            result = "refused" if world == route else "receipt"
            status = state["rows"][spec["actions"].index("status")]
            assert status == [{"to": f"{result}.{world}.{attempt_number}.{route}", "ok": True}]
            status.append({"to": state["id"], "ok": True})
    check_rows(assess(exe, spec, [CAPABILITY], expected=1), R)

    admitted = {world + route: ["pending", "no_commit" if route == world else "receipt"]
                for world, route in product(ROUTES, repeat=2)}
    for losses in (False, True):
        contract = settlement("T", losses, 4)
        views = {state["id"]: state["view"] for state in contract["states"]}
        reactions = {state["id"] + action: {views[edge["to"]] for edge in row}
                     for state in contract["states"] if state["view"] == "start"
                     for action, row in zip(contract["actions"], state["rows"])}
        faithful = all(set(replies) == reactions[key] for key, replies in admitted.items())
        receipt = assess(exe, contract, [CAPABILITY, scalar("replies", faithful)],
                         context=pack({"owner_replies": admitted}), expected=1)
        check_rows(receipt, R if losses else S, S if losses else R)


def successful_route(table, world):
    path = []
    for _ in range(2):
        [route] = [e["action"] for e in table["entries"] if e["start"] == "start" and e["path"] == path]
        if route != world:
            return route
        path.append([route, "no_commit"])
    return None


def check_pairs(exe):
    spec = settlement("T", False, 2)
    policies = {order: policy(([], order[0]), ([[order[0], "no_commit"]], order[1]))
                for order in permutations(ROUTES, 2)}
    for table in policies.values():
        check_rows(assess(exe, spec, [RAW], raw=table, expected=0), S)

    goals, changed = 0, 0
    context = pack({"shared_refusal": list(ROUTES), "observations": ["goal", "successful_route"]})
    for left, right in product(policies, repeat=2):
        rows, expected = [], [S, S]
        for world in ROUTES:
            a, b = (successful_route(policies[order], world) for order in (left, right))
            rows.extend([scalar("goal." + world, a is not None and b is not None),
                         scalar("route." + world, a == b)])
            expected_routes = {next(r for r in order if r != world) for order in (left, right)}
            expected.extend([S, S if len(expected_routes) == 1 else R])
        pair = assess(exe, spec, [RAW, DEPLOYED, *rows], raw=policies[left], deployed=policies[right],
                      context=context, expected=1 if R in expected else 0)
        check_rows(pair, *expected)
        judgments = pair["derivation"]["obligations"][2:]
        goals += sum(item["judgment"] == S for item in judgments[::2])
        changed += sum(item["judgment"] == R for item in judgments[1::2])
    assert (goals, changed) == (108, 54)


def main():
    exe = Path(sys.argv[1]).resolve(strict=True)
    codec.configure(exe, Path(__file__).resolve().parents[1] / "fixtures" / "codec")
    check_classification(exe)
    check_facilities(exe)
    check_settlement(exe)
    check_pairs(exe)
    print("Assay projected codecs, 119/320 settlement wins and 54/108 route differences passed.")


if __name__ == "__main__":
    main()
