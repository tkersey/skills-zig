import hashlib
import json
import subprocess
import tempfile
from pathlib import Path


def pack(obj):
    return json.dumps(obj, separators=(",", ":"), sort_keys=True, ensure_ascii=False).encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def documents(model, queries, *, raw=None, deployed=None, episode=None, context=b"finite controls"):
    producer = Path(__file__).read_bytes()
    artifacts = []

    def artifact(name, role, data):
        artifacts.append(dict(id=name, role=role, path=name + ".bin",
                              sha256=digest(data), size_bytes=len(data)))

    artifact("ctx", "context", context)
    artifact("writer", "evaluator", producer)
    game = {"profile": "finite_wp/v1", **model}
    payload = dict(run_id="trial", episode=episode)
    for side, table in (("raw", raw), ("deployed", deployed)):
        game[side + "_target"] = None if table is None else side
        data = pack(table) if table is not None else None
        if data is not None:
            artifact(side, "target", data)
        payload[side + "_utf8"] = data.decode() if data is not None else None
    if raw is None and deployed is None:
        artifact("target", "target", b"synthetic")
    subject = dict(schema="assay-subject/v1", id="trial", context_artifact="ctx", artifacts=artifacts)
    evaluator = dict(id="extract", artifact_id="writer", sha256=digest(producer),
                     method="Serialize the supplied synthetic model and evidence.")
    obligations, records = [], []
    for i, query in enumerate(queries):
        check = {"kind": "finite_wp", **query}
        name = check.pop("id", f"q{i}")
        observation = (dict(kind="scalar", value=check.pop("actual"))
                       if check["kind"] == "scalar_equal" else dict(kind="finite_wp"))
        obligations.append(dict(id=name, required=True, statement=name, scope="fixture",
                                basis="structural", evaluator_id="extract",
                                decisive_when=dict(supported="complete_run", refuted="observation"),
                                check=check))
        records.append(dict(obligation_id=name, run_id="trial", status="observed",
                            observation=observation, artifact_ids=[]))
    contract = dict(schema="assay-contract/v2", id="fixture", scope="finite protocol",
                    claim_kind="procedure", context_sha256=digest(context),
                    evaluators=[evaluator], obligations=obligations, hoare=game)
    run = dict(id="trial", evaluator_id="extract", evaluator_sha256=digest(producer),
               outcome="complete", reason="")
    evidence = dict(schema="assay-evidence/v2", contract_sha256=digest(pack(contract)),
                    subject_sha256=digest(pack(subject)), context_sha256=digest(context),
                    runs=[run], records=records, artifacts=[], hoare=payload)
    return contract, subject, evidence


def execute(exe, command, inputs, expected):
    with tempfile.TemporaryDirectory() as root:
        args = [exe, command]
        for flag, document in inputs.items():
            path = Path(root) / (flag + ".json")
            path.write_bytes(document if isinstance(document, bytes) else pack(document))
            args.extend(["--" + flag, path])
        result = subprocess.run(args, capture_output=True, timeout=30)
    accepted = (0, 1, 3) if expected is None else (expected,)
    assert result.returncode in accepted and not result.stderr, (
        command, result.returncode, result.stdout[:1024], result.stderr[:1024])
    value = json.loads(result.stdout)
    if command == "assess" and result.returncode != 2:
        assert result.returncode == {"supported": 0, "refuted": 1, "unresolved": 3}[
            value["derivation"]["overall"]]
    return value


def invoke(exe, contract, subject, evidence, *, expected=None):
    return execute(exe, "assess", dict(contract=contract, subject=subject, evidence=evidence), expected)


def assess(exe, model, queries, *, expected=None, **kwargs):
    return invoke(exe, *documents(model, queries, **kwargs), expected=expected)


def replay(exe, receipt, *, expected=0):
    return execute(exe, "explain", dict(assessment=receipt), expected)


def compare(exe, baseline, candidate, *, expected=0):
    return execute(exe, "compare", dict(baseline=baseline, candidate=candidate), expected)
