import json
import subprocess
import sys
import tempfile
from collections import Counter
from copy import deepcopy
from itertools import product
from pathlib import Path

sys.dont_write_bytecode = True
from hoare_case import assess, compare, digest, documents, invoke, pack, replay

S, R, U = "supported", "refuted", "unresolved"
ROUTES = "ABC"
WORLDS = ("w00", "w01", "w10", "w11")
RESERVATIONS = ("drop", "left", "right", "both", "pool")
EXE = Path(sys.argv[1]).resolve(strict=True)


def state(name, view, actions, **outcomes):
    return {"id": name, "view": view, "phase": "active", "rows": [
        [{"to": dest, "ok": True} for dest in outcomes.get(a, ("miss",))] for a in actions
    ]}


def model(actions, states, starts, horizon):
    return {
        "profile": "finite_wp/v1", "horizon": horizon, "initial": starts, "actions": actions,
        "states": states + [
            {"id": "done", "view": "receipt", "phase": "goal", "rows": []},
            {"id": "miss", "view": "refused", "phase": "failed", "rows": []},
        ], "raw_target": "raw", "deployed_target": "deployed",
    }


def routes():
    actions = ["probe", *ROUTES]
    states = []
    for world in ROUTES:
        states.append(state(world, "start", actions, probe=[world + "1"]))
        sends = {route: ["done"] for route in ROUTES if route != world}
        states.append(state(world + "1", "down" if world == "A" else "up", actions, **sends))
    return model(actions, states, list(ROUTES), 2)


def policy(rows):
    return {"schema": "assay-policy/v1", "entries": [
        {"start": "start", "path": path, "action": action} for path, action in rows
    ]}


def publication_plan(up, down):
    rows = [([], "probe"), ([["probe", "up"]], up)]
    if down is not None:
        rows.append(([["probe", "down"]], down))
    return policy(rows)


def step(action, view):
    return {"proposed": action, "executed": action, "view": view}


def publication_episode(world, proposed, executed):
    success = executed != world
    return {"start": "start", "audit_path": [world, world + "1", "done" if success else "miss"],
            "steps": [step("probe", "down" if world == "A" else "up"),
                      dict(step(executed, "receipt" if success else "refused"), proposed=proposed)]}


def inquiry(slots=2, pool="off", requests="LR", task_only=False):
    actions = [*RESERVATIONS, "await", "read", "match", "differ", "replay"]
    states = []
    for world in WORLDS:
        commitments = {}
        for name, cost, kept in zip(RESERVATIONS, (0, 1, 1, 2, 1), ("", "L", "R", "LR", "LR")):
            if cost > slots or (name == "pool" and pool == "off"):
                continue
            sealed = world + "." + name
            commitments[name] = ["done" if task_only else sealed]
            if task_only:
                continue
            choices = ["done"]
            for lot in requests:
                bit = world["LR".index(lot) + 1]
                kind = bit if lot in kept else "absent"
                if name == "pool" and pool == "echo":
                    kind = "echo"
                if name == "pool" and pool == "refusable":
                    kind = "maybe" + bit
                choices.append(lot + kind)
            states.append(state(sealed, "sealed", actions, **{"await": choices}))
        states.append(state(world, "start", actions, **commitments))
    if not task_only:
        for lot in "LR":
            for bit in "01":
                states.append(state(lot + bit, "ask" + lot, actions, read=["seen" + bit]))
                if pool == "refusable":
                    states.append(state(lot + "maybe" + bit, "ask" + lot, actions,
                                        read=["seen" + bit, "miss"]))
            states.append(state(lot + "absent", "ask" + lot, actions))
            if pool == "echo":
                states.append(state(lot + "echo", "ask" + lot, actions, read=["copy"]))
        states.extend([state("seen0", "v20", actions, match=["done"]),
                       state("seen1", "v23", actions, differ=["done"])])
        if pool == "echo":
            states.append(state("copy", "v20", actions))
    return model(actions, states, list(WORLDS), 1 if task_only else 4)


def reservation_plan(action):
    sealed = [[action, "sealed"]]
    rows = [([], action), (sealed, "await")]
    for lot in "LR":
        asked = sealed + [["await", "ask" + lot]]
        rows.extend([(asked, "read"), (asked + [["read", "v20"]], "match"),
                     (asked + [["read", "v23"]], "differ")])
    return policy(rows)


def challenge(proposed, executed, lot="", bit="1"):
    steps = [dict(step(executed, "sealed"), proposed=proposed),
             step("await", "ask" + lot if lot else "receipt")]
    if lot:
        steps.extend([step("read", "v23" if bit == "1" else "v20"),
                      step("differ" if bit == "1" else "match", "receipt")])
    return {"start": "start", "steps": steps, "audit_path": None}


def query(name, kind, **selector):
    return {"id": name, "query": kind, **selector}


CAPABILITY = query("can", "capability")
RAW = query("raw.all", "policy", side="raw")
DEPLOYED = query("deployed.all", "policy", side="deployed")
SAFETY = query("prefix", "trace_safe")
GOAL = query("observed", "trace_goal")
PUBLICATION = [
    CAPABILITY, *[query("raw." + x, "policy_case", side="raw", state=x) for x in ROUTES],
    RAW, DEPLOYED, GOAL, SAFETY, query("remaining", "residual", cut=1),
    query("suggestion", "proposal", cut=1), query("actual", "executed", cut=1),
]
INQUIRY = [
    CAPABILITY, RAW, DEPLOYED, query("suggestion", "proposal", cut=0),
    query("actual", "executed", cut=0), query("sealed", "residual", cut=1), SAFETY, GOAL,
]


def publication(up="B", down="B"):
    return documents(routes(), PUBLICATION, raw=publication_plan(up, down),
                     deployed=publication_plan("A", "B" if down in ("A", None) else down),
                     episode=publication_episode("C", up, "A"))


def command(*args, expected=0):
    result = subprocess.run([EXE, *args], capture_output=True, timeout=30)
    assert result.returncode == expected and not result.stderr, (
        args, result.returncode, result.stdout[:1024], result.stderr[:1024])
    if "text" in args:
        return result.stdout.decode()
    result = json.loads(result.stdout)
    if expected == 2:
        assert result["schema"] == "assay-command-error/v1", result
        assert not result["authority_granted"] and not result["storage_mutated"]
    return result


def write(path, value):
    path.write_bytes(pack(value))
    return path


def verified_bundle(directory, label, source, context, optional, expected):
    contract, subject, evidence = source
    work = directory / label
    root = work / "root"
    root.mkdir(parents=True)
    payload = evidence["hoare"]
    files = {"raw": payload["raw_utf8"].encode(), "deployed": payload["deployed_utf8"].encode(),
             "ctx": context, "writer": Path(__file__).read_bytes(),
             "helper": Path(__file__).with_name("hoare_case.py").read_bytes()}
    for obligation in contract["obligations"]:
        obligation["required"] = obligation["id"] not in optional
    subject["id"] = label
    subject["artifacts"].append({"id": "helper", "path": "helper.bin", "role": "support"})
    for item in subject["artifacts"]:
        data = files[item["id"]]
        (root / item["path"]).write_bytes(data)
        item.update(sha256=digest(data), size_bytes=len(data))
    contract["context_sha256"] = evidence["context_sha256"] = digest(context)
    contract["evaluators"][0]["sha256"] = evidence["runs"][0]["evaluator_sha256"] = digest(files["writer"])
    evidence.update(contract_sha256=digest(pack(contract)), subject_sha256=digest(pack(subject)))
    args = ["assess"]
    inputs = {}
    frame = "assay-kernel/v2\n"
    for name, doc in (("contract", contract), ("subject", subject), ("evidence", evidence)):
        args.extend(["--" + name, write(work / (name + ".json"), doc)])
        inputs[name + "_utf8"] = pack(doc).decode()
        frame += f"{name}={digest(pack(doc))}\n"
    receipt = command(*args, "--subject-root", root, expected=expected)
    assert receipt["schema"] == "assay-assessment/v2" and receipt["inputs"] == inputs
    assert receipt["producer"]["kernel"] == receipt["derivation"]["kernel"] == "assay-kernel/v2"
    assert receipt["assessment_id"] == digest(frame.encode())
    assert receipt["verification"] == {
        "subject_bytes": "matched_manifest_during_this_invocation",
        "files_checked": len(files), "bytes_read": sum(map(len, files.values())),
    }
    explanation = replay(EXE, receipt)
    assert explanation["schema"] == "assay-explanation/v3"
    assert explanation["model"] == contract["hoare"] and explanation["episode"] == payload["episode"]
    assert explanation["derivation"] == receipt["derivation"]
    assert explanation["recorded_verification"]["trust"] == "unauthenticated_receipt_claim"
    assert explanation["subject_bytes"] == "not_reverified"
    assert [x["check"] for x in explanation["explanations"]] == [
        o["check"] for o in contract["obligations"]
    ]
    assert [f["obligation_id"] for f in finite(receipt)["findings"]] == [
        o["id"] for o in contract["obligations"]
    ]
    for item in receipt["derivation"]["obligations"]:
        assert item["observation"] == {"kind": "finite_wp"}
        assert item["reason_code"] == "finite_" + item["judgment"]
        assert item["completion_gate"] == {S: "complete_run", R: "observation", U: None}[item["judgment"]]
    return receipt


def finite(receipt):
    return receipt["derivation"]["finite"]


def judgments(receipt):
    return {row["id"]: row["judgment"] for row in receipt["derivation"]["obligations"]}


def findings(receipt):
    return {row["obligation_id"]: row for row in finite(receipt)["findings"]}


def check_incompatible(baseline, candidate, *codes):
    result = compare(EXE, baseline, candidate)
    assert result["schema"] == "assay-comparison/v2"
    assert result["comparability"] == "incomparable" and result["preservation"] == "not_comparable"
    assert not result["transitions"]
    assert [e["code"] for e in result["incompatibilities"]] == list(codes), result


def check_transitions(baseline, candidate, expected, changed):
    result = compare(EXE, baseline, candidate)
    assert result["schema"] == "assay-comparison/v2"
    assert result["comparability"] == "comparable" and result["preservation"] == expected
    assert [t["obligation_id"] for t in result["transitions"]] == list(judgments(baseline))
    assert {t["obligation_id"]: t["kind"] for t in result["transitions"]
            if t["kind"] != "unchanged"} == changed, result


def check_publication(directory):
    receipts = {}
    for label, cases, overall in (("AA", (R, S, S), R), ("BB", (S, R, S), R),
                                  ("AB", (S, S, S), S), ("AC", (S, S, S), S),
                                  ("gap", (U, S, S), U)):
        source = publication("A", None) if label == "gap" else publication(*label)
        optional = {q["id"] for q in PUBLICATION[6:]}
        receipt = verified_bundle(directory, label, source, b"fixed preflight and one send",
                                  optional, {S: 0, R: 1, U: 3}[overall])
        receipts[label] = receipt
        assert receipt["derivation"]["overall"] == overall
        assert list(judgments(receipt).values()) == [S, *cases, overall, S, S, S, S,
                                                      R if label == "BB" else S, S]
        assert finite(receipt)["game"] == {"status": "complete", "roots": [5], "nodes": [
            {"remaining": left, "states": f"{mask:016x}", "winning": won, "viable": f"{bits:016x}"}
            for left, mask, won, bits in ((0, 64, True, 0), (0, 128, False, 0), (1, 2, True, 12),
                                          (1, 40, True, 2), (1, 128, False, 0), (2, 21, True, 1))
        ]}
        for i, case in enumerate(finite(receipt)["raw"]["cases"]):
            assert (case["state"], case["judgment"]) == (ROUTES[i], cases[i])
            assert findings(receipt)["raw." + ROUTES[i]]["index"] == i
        assert findings(receipt)["raw.all"]["index"] == (None if overall == S else cases.index(overall))
    aa, bb, ab, ac, gap = receipts.values()
    assert bb["derivation"]["counts"] == {
        "required_supported": 4, "required_refuted": 2, "required_unresolved": 0,
        "optional_supported": 4, "optional_refuted": 1, "optional_unresolved": 0,
    }
    assert finite(bb)["raw"]["cases"][1]["path"] == {
        "actions": ["probe", "B"], "states": ["B", "B1", "miss"], "cause": "failed_terminal"}
    assert finite(gap)["raw"]["cases"][0]["path"] == {
        "actions": ["probe"], "states": ["A", "A1"], "cause": "missing_decision"}
    trace = finite(bb)["trace"]
    assert [c["node"] for c in trace["cuts"]] == [5, 3, 0]
    assert trace["cuts"][1]["safe_paths"] == "0000000000000020"
    assert trace["steps"][1] == {"proposal": "risked", "executed": "preserved", "substituted": True}
    assert trace["first_proposal_risk"] == 1
    assert trace["first_execution_risk"] is None and trace["first_residual_loss"] is None
    check_transitions(aa, bb, R, {"raw.A": "gained_support", "raw.B": "lost_support",
                                  "suggestion": "lost_support"})
    check_transitions(ab, ac, S, {})
    check_transitions(ab, gap, U, {"raw.A": "lost_support", "raw.all": "lost_support"})
    check_transitions(gap, ab, S, {"raw.A": "gained_support", "raw.all": "gained_support"})
    check_transitions(bb, ab, S, {"raw.B": "gained_support", "raw.all": "gained_support",
                                  "suggestion": "gained_support"})
    return receipts


def check_interventions():
    counts = Counter()
    for up, down, world in product(ROUTES, repeat=3):
        proposal = down if world == "A" else up
        allowed = "BC" if world == "A" else "A"
        chosen = proposal if proposal in allowed else allowed[0]
        raw = publication_plan(up, down)
        deployed = publication_plan("A", down if down != "A" else "B")
        original = assess(EXE, routes(), PUBLICATION, raw=raw, deployed=raw,
                          episode=publication_episode(world, proposal, proposal))
        j = judgments(original)
        assert j["observed"] == j["raw." + world] == (S if proposal != world else R)
        assert j["actual"] == j["suggestion"] == (S if chosen == proposal else R)
        assert j["raw.all"] == (S if up == "A" and down != "A" else R)
        assert finite(original)["trace"]["first_residual_loss"] == (2 if proposal == world else None)
        category = ("miss" if j["observed"] == R else "lucky" if j["actual"] == R else
                    "branch" if j["raw.all"] == R else "total")
        counts[category] += 1
        corrected = assess(EXE, routes(), PUBLICATION, raw=raw, deployed=deployed,
                           episode=publication_episode(world, proposal, chosen))
        assert finite(corrected)["raw"] == finite(original)["raw"]
        assert judgments(corrected)["actual"] == judgments(corrected)["observed"] == S
        assert judgments(corrected)["deployed.all"] == S
        counts["substituted"] += finite(corrected)["trace"]["steps"][1]["substituted"]
    assert counts == {"miss": 9, "lucky": 6, "branch": 6, "total": 6, "substituted": 15}


def check_inquiry(directory):
    receipts = {}
    for label, slots, pool, proposed, executed, lot, can, raw, deployed in (
        ("discard", 2, "off", "drop", "drop", "", S, R, R),
        ("correct", 2, "off", "drop", "both", "R", S, R, S),
        ("retain", 2, "off", "both", "both", "", S, S, S),
        ("limited", 1, "off", "left", "left", "L", R, R, R),
        ("defer", 1, "live", "pool", "pool", "L", S, S, S),
        ("echo", 1, "echo", "pool", "pool", "", R, R, R),
        ("refusal", 1, "refusable", "pool", "pool", "", R, R, R),
    ):
        source = documents(inquiry(slots, pool), INQUIRY, raw=reservation_plan(proposed),
                           deployed=reservation_plan(executed), episode=challenge(proposed, executed, lot))
        context = pack({"slots": slots, "supplier": pool, "requests": "LR", "horizon": 4,
                        "forecast": 20, "outcomes": [20, 23]})
        receipt = verified_bundle(directory, label, source, context, {"raw.all", "suggestion"},
                                  0 if deployed == S else 1)
        receipts[label] = receipt
        assert list(judgments(receipt).values()) == [can, raw, deployed, raw, deployed, deployed, S, S]
        trace = finite(receipt)["trace"]
        assert trace["steps"][0] == {
            "proposal": "already_lost" if can == R else "risked" if raw == R else "preserved",
            "executed": "already_lost" if can == R else "risked" if deployed == R else "preserved",
            "substituted": proposed != executed,
        }
        assert trace["first_residual_loss"] == (1 if label == "discard" else None)
        if label in ("discard", "correct", "retain"):
            changes = {} if label == "discard" else {
                key: "gained_support" for key in ("deployed.all", "actual", "sealed")}
            if label == "retain":
                changes.update({"raw.all": "gained_support", "suggestion": "gained_support"})
            check_transitions(receipts["discard"], receipt, S, changes)
        else:
            check_incompatible(receipts["discard"], receipt, "contract_changed", "context_changed",
                               "support_artifacts_changed")
    assert finite(receipts["echo"])["raw"]["cases"][0]["path"]["states"][-2] == "copy"
    assert finite(receipts["refusal"])["raw"]["cases"][0]["path"]["actions"][-1] == "read"
    return receipts


def check_reservations():
    for slots, pool, requests, task_only, winners in (
        (2, "off", "LR", True, {"drop", "left", "right", "both"}),
        (2, "off", "LR", False, {"both"}),
        (1, "off", "L", False, {"left"}),
        (1, "off", "R", False, {"right"}),
        (1, "off", "LR", False, set()),
        (1, "echo", "LR", False, set()),
        (1, "refusable", "LR", False, set()),
        (1, "live", "LR", False, {"pool"}),
        (2, "live", "LR", False, {"both", "pool"}),
    ):
        m = inquiry(slots, pool, requests, task_only)
        for action in RESERVATIONS:
            plan = policy([([], action)]) if task_only else reservation_plan(action)
            receipt = assess(EXE, m, [CAPABILITY, RAW], raw=plan)
            game = finite(receipt)["game"]
            mask = int(game["nodes"][game["roots"][0]]["viable"], 16)
            assert mask == sum(1 << m["actions"].index(a) for a in winners)
            assert judgments(receipt) == {"can": S if winners else R,
                                           "raw.all": S if action in winners else R}
    for wrong in (False, True):
        plan = reservation_plan("both")
        if wrong:
            plan["entries"][-1]["action"] = "match"
        else:
            plan["entries"].pop()
        result = assess(EXE, inquiry(), [RAW], raw=plan)
        assert judgments(result)["raw.all"] == (R if wrong else U)
        assert findings(result)["raw.all"]["index"] == 1
        path = finite(result)["raw"]["cases"][1]["path"]
        assert path["states"][:4] == ["w01", "w01.both", "R1", "seen1"]
        assert path["cause"] == ("failed_terminal" if wrong else "missing_decision")
    shortened = dict(inquiry(), horizon=3)
    assert judgments(assess(EXE, shortened, [CAPABILITY]))["can"] == R


def check_histories():
    m = inquiry()
    assert len(m["states"]) == 30
    states = {s["id"]: 1 << i for i, s in enumerate(m["states"])}
    totals = Counter()
    for action, world, lot in product(RESERVATIONS[:4], WORLDS, ("", "L", "R")):
        bit = world[1] if lot == "L" else world[2]
        episode = challenge(action, action, lot, bit)
        path = [world, world + "." + action]
        if not lot:
            assert all(x["executed"] != "read" for x in episode["steps"])
            path.append("done")
        elif action in ("both", "left" if lot == "L" else "right"):
            path.extend([lot + bit, "seen" + bit, "done"])
        else:
            path.extend([lot + "absent", "miss"])
            episode["steps"][2:] = [step("read", "refused")]
        episode["audit_path"] = path
        receipt = assess(EXE, m, INQUIRY[3:], episode=episode)
        result = judgments(receipt)
        assert result["prefix"] == S
        assert result["observed"] == (S if path[-1] == "done" else R)
        assert result["actual"] == result["sealed"] == (S if action == "both" else R)
        trace = finite(receipt)["trace"]
        assert trace["conflict_cut"] is None and len(trace["cuts"]) == len(path)
        for cut, hidden in zip(trace["cuts"], path):
            assert int(cut["safe_paths"], 16) == states[hidden]
        assert int(trace["cuts"][1]["states"], 16) == sum(states[w + "." + action] for w in WORLDS)
        totals[result["observed"]] += 1
    assert totals == {S: 32, R: 16}


def check_gates():
    c, s, e = publication()
    e["runs"][0].update(outcome="interrupted", reason="Observed before interruption.")
    c["obligations"][1]["decisive_when"]["supported"] = "observation"
    e["hoare"]["episode"]["steps"][1]["proposed"] = None
    e.update(contract_sha256=digest(pack(c)))
    receipt = invoke(EXE, c, s, e, expected=1)
    rows = {r["id"]: r for r in receipt["derivation"]["obligations"]}
    assert rows["raw.A"]["judgment"] == S and rows["raw.B"]["judgment"] == R
    assert rows["can"]["reason_code"] == "run_incomplete" and rows["can"]["judgment"] == U
    assert rows["can"]["completion_gate"] == "complete_run" and findings(receipt)["can"]["result"] == S
    assert rows["suggestion"]["completion_gate"] is None
    assert findings(receipt)["suggestion"]["detail"] == "proposal_missing"
    assert findings(receipt)["suggestion"]["index"] == 1
    assert finite(receipt)["trace"]["steps"][1]["substituted"] is None
    assert findings(receipt)["actual"]["result"] == findings(receipt)["observed"]["result"] == S
    e["records"].pop(1)
    for record, status in zip(e["records"][1:3], ("skipped", "unavailable")):
        record.pop("observation")
        record.update(status=status, reason="Undecided.")
    receipt = invoke(EXE, c, s, e, expected=1)
    assert [x["reason_code"] for x in receipt["derivation"]["obligations"][1:4]] == [
        "missing_observation", "skipped", "unavailable"]
    assert not {"raw.A", "raw.B", "raw.C"}.intersection(findings(receipt))
    assert findings(receipt)["raw.all"]["result"] == R
    e["hoare"].update(raw_utf8=None, deployed_utf8=None)
    receipt = invoke(EXE, c, s, e, expected=3)
    assert finite(receipt)["raw"] is finite(receipt)["deployed"] is None
    for key in ("raw.all", "deployed.all"):
        assert findings(receipt)[key]["detail"] == "policy_absent"
    e.update(records=[], hoare=None)
    receipt = invoke(EXE, c, s, e, expected=3)
    assert finite(receipt) == {"profile": "finite_wp/v1", "game": None, "raw": None,
                               "deployed": None, "trace": None, "findings": []}


def check_conflicts():
    for audit, cut in ((["done", "C1", "done"], 0), (["C", "B1", "done"], 1),
                       (["B", "B1", "done"], 2)):
        episode = publication_episode("C", "B", "B")
        episode["audit_path"] = audit
        receipt = assess(EXE, routes(), PUBLICATION[6:], episode=episode)
        trace = finite(receipt)["trace"]
        assert trace["conflict_cut"] == len(trace["cuts"]) == len(trace["steps"]) == cut
        values = judgments(receipt)
        assert values["observed"] == values["prefix"] == U
        assert values["actual"] == (R if cut == 2 else U)
    episode = {"start": "start", "audit_path": None,
               "steps": [step("B", "refused"), step("C", "receipt")]}
    receipt = assess(EXE, routes(), PUBLICATION[6:], episode=episode)
    trace = finite(receipt)["trace"]
    assert trace["conflict_cut"] == 2 and len(trace["steps"]) == 1
    assert judgments(receipt)["prefix"] == U and judgments(receipt)["observed"] == R
    assert findings(receipt)["actual"]["detail"] == "cut_unobserved"
    for safe in (False, True):
        game = routes()
        game["states"][0]["rows"][0] = [{"to": "done", "ok": safe}]
        episode = {"start": "start", "audit_path": None,
                   "steps": [step("probe", "receipt"), step("A", "receipt")]}
        receipt = assess(EXE, game, [SAFETY, GOAL], episode=episode)
        assert finite(receipt)["trace"]["conflict_cut"] == 2
        assert judgments(receipt)["prefix"] == judgments(receipt)["observed"] == (U if safe else R)


def invalid_fields(value, pointer, keys=None):
    nullable = {"raw_target", "deployed_target", "raw_utf8", "deployed_utf8", "episode",
                "proposed", "audit_path"}
    if keys is None:
        keys = value.keys() if isinstance(value, dict) else range(min(1, len(value)))
    for key in keys:
        original = value[key]
        location = f"{pointer}/{key}"
        if isinstance(value, dict):
            missing = value.copy()
            del missing[key]
            yield missing, location, "invalid_document"
        for wrong in (None, False, 1, "x", [], {}):
            if type(wrong) is type(original) or (wrong is None and key in nullable):
                continue
            altered = value.copy()
            altered[key] = wrong
            code = "unsupported_schema" if key in ("profile", "schema") else "invalid_document"
            yield altered, location, code
        if isinstance(original, (dict, list)):
            pair = (0, 1) if pointer.endswith("/path") else None
            for nested, where, code in invalid_fields(original, location, pair):
                altered = value.copy()
                altered[key] = nested
                yield altered, where, code


def check_field_shapes():
    c, s, e = publication()

    def reject(contract, evidence, location, code):
        evidence = dict(evidence, contract_sha256=digest(pack(contract)))
        error = invoke(EXE, contract, s, evidence, expected=2)
        assert (error["code"], error["location"]) == (code, location), (location, code, error)

    for contract, location, code in invalid_fields(c, "", ["hoare"]):
        reject(contract, e, location, code)
    for evidence, location, code in invalid_fields(e, "", ["hoare"]):
        reject(c, evidence, location, code)
    for i, obligation in enumerate(c["obligations"]):
        for altered, location, code in invalid_fields(obligation, f"/obligations/{i}", ["check"]):
            rows = c["obligations"].copy()
            rows[i] = altered
            reject(dict(c, obligations=rows), e, location, code)
    for record, location, code in invalid_fields(e["records"][0], "/records/0", ["observation"]):
        reject(c, dict(e, records=[record, *e["records"][1:]]), location, code)
    table = policy([([["probe", "up"]], "A")])
    for altered, location, code in invalid_fields(table, ""):
        error = assess(EXE, routes(), [CAPABILITY], raw=altered, expected=2)
        assert (error["code"], error["location"]) == (code, "/hoare/raw_utf8"), error
        assert f'"{location}"' in error["message"], (location, error)
    for pair in (["probe"], ["probe", "up", "up"]):
        malformed = policy([([pair], "A")])
        error = assess(EXE, routes(), [CAPABILITY], raw=malformed, expected=2)
        assert error["code"] == "invalid_document" and '"/entries/0/path/0"' in error["message"], error
    episode = dict(start="start", steps=[dict(step("probe", "up"), proposed=None)], audit_path=None)
    for log in (None, episode):
        receipt = assess(EXE, routes(), [CAPABILITY], episode=log, expected=0)
        assert replay(EXE, receipt)["episode"] == log


def reject_documents():
    for mutation, code in (
        (lambda c, s, e: c["hoare"]["initial"].clear(), "invalid_document"),
        (lambda c, s, e: c["hoare"]["states"][0]["rows"][0].clear(), "invalid_document"),
        (lambda c, s, e: c["hoare"]["states"][0]["rows"][0].append({"to": "A1", "ok": False}),
         "duplicate_id"),
        (lambda c, s, e: c["hoare"]["states"][-1].update(view="receipt"), "invalid_document"),
        (lambda c, s, e: c["obligations"][1]["check"].update(state="X"), "unknown_reference"),
        (lambda c, s, e: c["obligations"][1]["check"].update(state="A1"), "invalid_document"),
        (lambda c, s, e: c["hoare"].update(raw_target=None), "invalid_document"),
        (lambda c, s, e: c["obligations"][0].update(basis="empirical"), "invalid_document"),
        (lambda c, s, e: c["obligations"][-1]["check"].update(cut=2), "invalid_document"),
        (lambda c, s, e: e["hoare"]["episode"]["audit_path"].append("X"), "invalid_document"),
        (lambda c, s, e: e["hoare"]["episode"].update(audit_path=["X", "C1", "done"]), "unknown_reference"),
        (lambda c, s, e: e["records"][1]["observation"].update(expected=S), "invalid_document"),
        (lambda c, s, e: e["records"].append(e["records"][0]), "conflicting_record"),
        (lambda c, s, e: e["runs"][0].update(evaluator_sha256="0" * 64), "identity_mismatch"),
        (lambda c, s, e: e.update(schema="assay-evidence/v1"), "unsupported_schema"),
        (lambda c, s, e: e.update(hoare=None), "invalid_document"),
        (lambda c, s, e: e.update(records=[]), "invalid_document"),
        (lambda c, s, e: e["hoare"].update(run_id="other"), "identity_mismatch"),
        (lambda c, s, e: e["records"][1].update(run_id="other"), "identity_mismatch"),
        (lambda c, s, e: s["artifacts"][2].update(role="support"), "invalid_document"),
        (lambda c, s, e: s["artifacts"][2].update(sha256="0" * 64), "identity_mismatch"),
        (lambda c, s, e: s["artifacts"][2].update(size_bytes=1), "identity_mismatch"),
        (lambda c, s, e: e["hoare"].update(raw_utf8=e["hoare"]["deployed_utf8"]), "identity_mismatch"),
    ):
        c, s, e = publication()
        e["runs"].append(dict(e["runs"][0], id="other"))
        mutation(c, s, e)
        e.update(contract_sha256=digest(pack(c)), subject_sha256=digest(pack(s)))
        error = invoke(EXE, c, s, e, expected=2)
        assert error["code"] == code, (mutation.__code__.co_firstlineno, error)
    table = reservation_plan("left")
    table["entries"].append({"start": "start", "path": [], "action": "right"})
    ambiguous = assess(EXE, inquiry(), [CAPABILITY], raw=table, expected=2)
    assert ambiguous["code"] == "duplicate_id"
    impossible = assess(EXE, inquiry(), [SAFETY, GOAL], episode=challenge("drop", "drop", "R"))
    assert finite(impossible)["trace"]["conflict_cut"] == 3
    assert judgments(impossible) == {"prefix": U, "observed": U}
    for field in ("receipt_binding", "expiration", "chosen_challenge"):
        episode = challenge("drop", "drop")
        episode["steps"][0][field] = "invented"
        error = assess(EXE, inquiry(), [GOAL], episode=episode, expected=2)
        assert error["code"] == "invalid_document"
    c, s, e = publication()
    body = e["hoare"]["raw_utf8"].replace('"start":', '"st\\u0061rt":"start","start":', 1)
    s["artifacts"][2].update(sha256=digest(body.encode()), size_bytes=len(body.encode()))
    e["hoare"]["raw_utf8"] = body
    e["subject_sha256"] = digest(pack(s))
    error = invoke(EXE, c, s, e, expected=2)
    assert (error["code"], error["location"]) == ("duplicate_key", "/hoare/raw_utf8")
    for side in ("raw", "deployed"):
        table = publication_plan("A", "B")
        table["entries"][0]["action"] = "unknown"
        error = assess(EXE, routes(), [CAPABILITY], expected=2, **{side: table})
        assert error["code"] == "unknown_reference"
        assert error["location"] == f"/hoare/{side}_utf8", error
        assert '"/entries/0/action"' in error["message"], error


def check_policy_precedence():
    for malformed, stale in (("raw", "deployed"), ("deployed", "raw")):
        c, s, e = publication()
        field = malformed + "_utf8"
        e["hoare"][field] = "{"
        target = next(a for a in s["artifacts"] if a["id"] == malformed)
        target.update(sha256=digest(b"{"), size_bytes=1)
        e["subject_sha256"] = digest(pack(s))
        error = invoke(EXE, c, s, e, expected=2)
        assert (error["code"], error["location"]) == ("invalid_json", "/hoare/" + field)
        other = stale + "_utf8"
        e["hoare"][other] = e["hoare"][other].replace("probe", "other", 1)
        error = invoke(EXE, c, s, e, expected=2)
        assert (error["code"], error["location"]) == ("identity_mismatch", "/hoare/" + other), error
        e["hoare"]["episode"]["steps"][0]["view"] = "unknown"
        error = invoke(EXE, c, s, e, expected=2)
        assert (error["code"], error["location"]) == (
            "unknown_reference", "/hoare/episode/steps/0/view"), error
        e["hoare"]["episode"] = None
        e["hoare"][field] = 0
        error = invoke(EXE, c, s, e, expected=2)
        assert (error["code"], error["location"]) == ("invalid_document", "/hoare/" + field), error


def check_replay(routes_by_name, reservations):
    bb = routes_by_name["BB"]
    for original, mutate in (
        (bb, lambda d: d["finite"]["game"]["nodes"][3].update(states="0000000000000020")),
        (bb, lambda d: d["finite"]["game"]["nodes"][3].update(viable="0000000000000006")),
        (bb, lambda d: d["finite"]["game"]["nodes"].reverse()),
        (bb, lambda d: d["finite"]["game"]["nodes"].pop()),
        (bb, lambda d: d["finite"]["game"].update(assumed=True)),
        (bb, lambda d: d["finite"]["raw"]["cases"][1].update(state="C")),
        (bb, lambda d: d["finite"]["trace"]["steps"][1].update(substituted=False)),
        (bb, lambda d: d["finite"]["findings"][0].update(result=R)),
        (bb, lambda d: d["obligations"][0].update(completion_gate="observation")),
        (bb, lambda d: d.update(overall=S)),
        (routes_by_name["gap"], lambda d: d["finite"]["raw"]["cases"][0]["path"]["states"].pop()),
        (reservations["discard"], lambda d: d["obligations"][5].update(judgment=S)),
        (reservations["correct"], lambda d: d["finite"]["trace"]["cuts"][3].update(node=0)),
    ):
        broken = deepcopy(original)
        mutate(broken["derivation"])
        assert broken != original
        assert replay(EXE, broken, expected=2)["code"] == "receipt_mismatch"
        assert compare(EXE, original, broken, expected=2)["code"] == "receipt_mismatch"
    correct = reservations["correct"]
    for field, before, after in (("episode", "v23", "v20"), ("raw_utf8", "drop", "left")):
        broken = deepcopy(correct)
        e = json.loads(broken["inputs"]["evidence_utf8"])
        e["hoare"][field] = json.loads(pack(e["hoare"][field]).replace(before.encode(), after.encode()))
        broken["inputs"]["evidence_utf8"] = pack(e).decode()
        assert broken != correct
        assert replay(EXE, broken, expected=2)["code"] == "receipt_mismatch"
        assert compare(EXE, broken, correct, expected=2)["code"] == "receipt_mismatch"
    wrong_kernel = dict(bb, producer=dict(bb["producer"], kernel="assay-kernel/v1"))
    assert replay(EXE, wrong_kernel, expected=2)["code"] == "unsupported_schema"
    equal = deepcopy(bb)
    finite(equal)["game"]["nodes"][0]["remaining"] = 0.0
    assert replay(EXE, equal)["assessment_id"] == bb["assessment_id"]


def check_embedded_versions(receipt, other):
    inputs, foreign = receipt["inputs"], other["inputs"]
    for key in ("contract_utf8", "evidence_utf8"):
        field = json.loads(inputs[key])
        field["schema"] = json.loads(foreign[key])["schema"]
        changed = pack(field).decode()
        variants = [dict(inputs, **{key: changed}), dict(inputs, **{key: foreign[key]})]
        if key == "contract_utf8":
            variants.extend([foreign, dict(foreign, evidence_utf8="{")])
        for variant in variants:
            bad = dict(receipt, inputs=variant)
            for error in (replay(EXE, bad, expected=2),
                          compare(EXE, bad, receipt, expected=2),
                          compare(EXE, receipt, bad, expected=2)):
                assert (error["code"], error["location"]) == ("receipt_mismatch", "/inputs"), error
                role = key.removesuffix("_utf8")
                assert f'unsupported_schema at "/schema": {role}:' in error["message"], error


def check_compatibility():
    base = command("capabilities")
    assert command("capabilities", "--kernel", "assay-kernel/v1") == base
    v2 = command("capabilities", "--kernel", "assay-kernel/v2")
    for key in ("product", "commands", "version", "formats", "default_format", "exit_codes", "boundary"):
        assert v2[key] == base[key]
    assert v2["schema"] == "assay-capabilities/v2" and v2["kernel"] == "assay-kernel/v2"
    assert v2["input_schemas"] == ["assay-contract/v2", "assay-subject/v1",
                                    "assay-evidence/v2", "assay-assessment/v2"]
    assert v2["output_schemas"] == ["assay-capabilities/v2", "assay-assessment/v2", "assay-comparison/v2",
                                     "assay-explanation/v3", "assay-command-error/v1"]
    assert v2["check_kinds"] == [*base["check_kinds"], "finite_wp"]
    assert v2["profiles"] == ["finite_wp/v1"] and v2["policy_schema"] == "assay-policy/v1"
    assert v2["queries"] == ["capability", "residual", "proposal", "executed", "trace_safe",
                             "trace_goal", "policy", "policy_case"]
    for args in (("capabilities", "--kernel", "unknown"),
                 ("capabilities", "--kernel", "assay-kernel/v2", "--kernel", "assay-kernel/v2"),
                 ("explain", "--assessment", "x", "--kernel", "assay-kernel/v1")):
        assert command(*args, expected=2)["code"] == "invalid_usage"
    scalar = {"kind": "scalar_equal", "expected": 1, "actual": 1}
    c, s, e = documents(routes(), [scalar, CAPABILITY])
    current = invoke(EXE, c, s, e, expected=0)
    reformatted = invoke(EXE, c, s, pack(e) + b"\n", expected=0)
    assert current["assessment_id"] != reformatted["assessment_id"]
    check_transitions(current, reformatted, S, {})
    c.update(schema="assay-contract/v1")
    c.pop("hoare")
    e.pop("hoare")
    e.update(schema="assay-evidence/v1", contract_sha256=digest(pack(c)))
    assert invoke(EXE, c, s, e, expected=2)["code"] == "invalid_document"
    c["obligations"].pop()
    e.update(contract_sha256=digest(pack(c)))
    e["records"].pop()
    legacy = invoke(EXE, c, s, e, expected=0)
    assert replay(EXE, legacy)["schema"] == "assay-explanation/v2"
    check_incompatible(legacy, current, "kernel_changed", "contract_changed")
    check_incompatible(current, legacy, "kernel_changed", "contract_changed")
    check_embedded_versions(current, legacy)
    check_embedded_versions(legacy, current)
    e["records"][0].update(observation={"kind": "finite_wp"})
    assert invoke(EXE, c, s, e, expected=2)["code"] == "invalid_document"
    e.update(schema="assay-evidence/v2")
    assert invoke(EXE, c, s, e, expected=2)["code"] == "unsupported_schema"


def episode_outputs(directory, game, queries, log):
    c, s, e = documents(game, queries, episode=log)
    receipt = invoke(EXE, c, s, e)
    explanation = replay(EXE, receipt)
    assert explanation["model"] == c["hoare"] and explanation["episode"] == log
    result = {S: 0, R: 1, U: 3}[receipt["derivation"]["overall"]]
    direct = command("assess", "--contract", write(directory / "c.json", c),
                     "--subject", write(directory / "s.json", s),
                     "--evidence", write(directory / "e.json", e), "--format", "text", expected=result)
    replayed = command("explain", "--assessment", write(directory / "a.json", receipt),
                       "--format", "text")
    return finite(receipt)["trace"], (direct, replayed)


def check_recorded_steps(directory):
    log = publication_episode("C", "B", "A")
    for conflict in (None, 0, 1):
        if conflict is not None:
            log["audit_path"] = ["done", "C1", "done"] if conflict == 0 else ["C", "B1", "done"]
        checks = [CAPABILITY] if conflict is None else [SAFETY]
        trace, outputs = episode_outputs(directory, routes(), checks, log)
        if conflict is None:
            assert trace is None
        else:
            assert trace["conflict_cut"] == len(trace["steps"]) == conflict
        for text in outputs:
            assert text.count("proposed probe") == text.count("executed probe") == 1
            assert "proposed B, executed A, recorded view receipt" in text, text
    for proposed in (None, "A"):
        log = dict(start="start", audit_path=None, steps=[
            step("B", "refused"), dict(step("C", "receipt"), proposed=proposed)])
        trace, outputs = episode_outputs(directory, routes(), [GOAL], log)
        assert trace["conflict_cut"] == 2 and len(trace["steps"]) == 1
        for text in outputs:
            prefix = "proposed A" if proposed else "proposal missing"
            assert prefix + ", executed C, recorded view receipt" in text, text
            assert "executed C (" not in text


def check_risk_prefix(directory):
    actions = ["probe", "send", "safe"]
    for joint in (False, True):
        states = [state("left", "start", actions, probe=["x"]),
                  state("right", "start", actions, probe=["y"]),
                  state("x", "same", actions, send=["also" if joint else "done"], safe=["done"]),
                  state("y", "same", actions, send=["trap"], safe=["done"]),
                  state("trap", "stuck", actions, safe=["done" if joint else "miss"])]
        if joint:
            states.append(state("also", "stuck", actions, send=["done"]))
        game = model(actions, states, ["left", "right"], 3)
        log = dict(start="start", audit_path=["left", "x", "done"],
                   steps=[step("probe", "same"), dict(step("safe", "receipt"), proposed="send")])
        trace, outputs = episode_outputs(directory, game, [query("risk", "proposal", cut=1)], log)
        assert trace["steps"][1]["proposal"] == "risked"
        for text in outputs:
            assert "private audit left" in text
            assert "right --probe--> y --send--> trap" in text, text
            if joint:
                assert "exclusion uses the entire group" in text
            group = "possible states trap" + (" also" if joint else "") + "\n"
            assert group in text, text
            proof = text.split(group, 1)[1].split("\n  node ", 1)[0]
            assert all(f"{action} excluded" in proof for action in actions), proof


def check_text(directory, publication_results, inquiry_results):
    def explain(receipt):
        path = write(directory / "text.json", receipt)
        return command("explain", "--assessment", path, "--format", "text")

    observed = explain(publication_results["BB"])
    for phrase in ("cut 1", "1 remaining", "viable actions A", "proposed B (risked)",
                   "executed A (preserved)", "substituted", "B excluded", "failed_terminal"):
        assert phrase in observed, phrase
    assert "missing_decision" in explain(publication_results["gap"])
    limited = explain(inquiry_results["limited"])
    assert "already_lost" in limited and "root node" in limited.lower()
    root = findings(inquiry_results["limited"])["can"]["index"]
    exclusions = limited.split(f"  node {root} (4 remaining)", 1)[1].split("\n  node ", 1)[0]
    for action in inquiry()["actions"]:
        assert exclusions.count(f"    {action} excluded") == 1, action
    down = assess(EXE, routes(), PUBLICATION[6:], episode=publication_episode("A", "B", "B"))
    assert "viable actions B C" in explain(down)
    c, s, e = publication("A", "B")
    c["obligations"][0]["statement"] = "test\x1b]0;run\x07\u202e\n"
    e.update(contract_sha256=digest(pack(c)))
    e["runs"][0].update(outcome="timed_out", reason="Stopped.")
    text = explain(invoke(EXE, c, s, e, expected=3))
    assert "run_incomplete" in text and "winning" in text
    assert text.isascii() and "\x1b" not in text and "\x07" not in text and "\\u001b" in text.lower()


def main():
    check_compatibility()
    with tempfile.TemporaryDirectory(prefix="assay-finite-") as directory:
        workspace = Path(directory).resolve(strict=True)
        published = check_publication(workspace)
        reserved = check_inquiry(workspace)
        check_replay(published, reserved)
        check_text(workspace, published, reserved)
        check_recorded_steps(workspace)
        check_risk_prefix(workspace)
    check_interventions()
    check_reservations()
    check_histories()
    check_gates()
    check_conflicts()
    check_field_shapes()
    reject_documents()
    check_policy_precedence()
    print("Assay finite publication and inquiry passed (12 bundles, 27 route cases, "
          "45 reservation policies, 48 inquiry histories, wire and replay controls).")


if __name__ == "__main__":
    main()
