"""Compare macOS Seq and Ledger builds on synthetic traces and set constraints."""

import argparse
from datetime import datetime, timedelta
import hashlib
import json
import os
from pathlib import Path
import platform
import runpy
import selectors
import signal
import stat
import subprocess
import sys
import tempfile
import time

BINARY_LIMIT = 64 << 20
FIXTURE_LIMIT = 1 << 20


def read_input(path, limit):
    def opener(name, flags):
        return os.open(name, flags | os.O_NONBLOCK)

    with open(path, "rb", opener=opener) as src:
        before = os.fstat(src.fileno())
        if not stat.S_ISREG(before.st_mode) or not 0 < before.st_size <= limit:
            raise ValueError(f"expected regular file of 1 to {limit} bytes: {path}")
        data = src.read(before.st_size + 1)
        after = os.fstat(src.fileno())
        if (len(data) != before.st_size or before.st_mtime_ns != after.st_mtime_ns
                or before.st_ctime_ns != after.st_ctime_ns or not os.path.samestat(before, path.stat())):
            raise ValueError(f"file changed during read: {path}")
        return data


def compact(value):
    return json.dumps(value, separators=(",", ":"))


def observe(definition, path, *params):
    return ["seq", "observe", "--definition", str(definition), "--path", str(path),
            *params, "--projection", "rows", "--format", "json"]


def payload_trace(path, count):
    with path.open("w") as out:
        def emit(kind, **payload):
            row = dict(timestamp="2026-07-26T10:00:00Z", type=kind, payload=payload)
            out.write(compact(row) + "\n")

        emit("session_meta", id="payload-fixture", cwd="/example")
        for i in range(count):
            turn = f"turn-{i // 8}"
            if i % 8 == 0:
                emit("event_msg", type="task_started", turn_id=turn)
                emit("event_msg", type="user_message", message=f"Inspect batch {i // 8}.")
            emit("response_item", type="function_call", name="exec_command",
                 arguments=compact(dict(cmd=f"cat src/unit{i}.zig")), call_id=f"call-{i}")
            line = f'pub const field{i:04d} = "fixture"; // sample source file contents\n'
            body = line * (32768 // (len(compact(line)) - 2))
            emit("response_item", type="function_call_output", call_id=f"call-{i}",
                 output="Process exited with code 0\nOutput:\n" + body)
            if i % 8 == 7:
                emit("event_msg", type="agent_message", message=f"Checked batch {i // 8}.")
                emit("event_msg", type="task_complete", turn_id=turn)


def payload_cases(root, fixtures):
    # Retain the shared scan, distinct and left join to exercise graph execution.
    source = read_input(fixtures / "shared-filter.json", FIXTURE_LIMIT).decode()
    template = source.replace('"messages"', '"source_events"').replace("role", "event_type")
    template = template.replace('"text"', '"session_id"').replace('"user"', '"function_call_output"')
    lineage = read_input(fixtures / "lineage-observation.json", FIXTURE_LIMIT)

    def write_definition(name, definition, relation):
        definition["id"] = f"test/{name}"
        definition["bounds"].update(max_rows=10000, max_output_bytes=4 << 20, max_input_bytes=128 << 20)
        if name.endswith("-requested"):
            definition["relations"][relation]["fields"].append("payload_json")
            definition["pipeline"][-1]["fields"].append(
                dict(source=0, field="payload_json", name="payload_json", type="json", nullable=True))
            definition["projections"]["rows"]["fields"].append("payload_json")
        path = root / f"{name}.json"
        path.write_text(compact(definition))
        return path

    definitions = [write_definition(f"payload-{kind}", json.loads(template), 0)
                   for kind in ("metadata", "requested")]
    for count in (8, 256, 1024):
        trace = root / f"payload-{count}.jsonl"
        payload_trace(trace, count)
        for path in definitions if count == 8 else definitions[:1]:
            yield f"{path.stem}-{count}", observe(path, trace)
    for kind, count in (("metadata", 1024), ("requested", 8)):
        definition = json.loads(lineage)
        definition["relations"][1]["name"] = "source_events"
        definition["pipeline"][1]["relation"] = "source_events"
        path = write_definition(f"lineage-{kind}", definition, 1)
        yield f"{path.stem}-{count}", observe(path, root / f"payload-{count}.jsonl")


def turns(count, named):
    for i in range(count):
        turn = dict(turn_id=f"019f0000-{i:04x}-7a31-852e-{i * 123457:012x}")
        explicit = turn if named else {}
        yield dict(type="task_started", **turn)
        yield dict(type="user_message", message=f"Inspect unit {i} and verify changes.", **explicit)
        message = f"Verified unit {i}." if i != count - 1 else f"Final checkpoint passed for unit {i}."
        yield dict(type="agent_message", message=message, **explicit)
        yield dict(type="task_complete", **turn)


def write_events(path, events):
    start = datetime(2026, 8, 1, 10)
    with path.open("w") as out:
        def emit(i, kind, payload):
            ts = (start + timedelta(seconds=i)).isoformat() + "Z"
            out.write(compact(dict(timestamp=ts, type=kind, payload=payload)) + "\n")

        emit(0, "session_meta", dict(id="synthetic-turns", cwd="/synthetic/repo", model="gpt-test"))
        for i, payload in enumerate(events, 1):
            emit(i, "event_msg", payload)


def turn_cases(root, fixtures, write_trace):
    definition = root / "message-observation.json"
    definition.write_bytes(read_input(fixtures / definition.name, FIXTURE_LIMIT))
    for n in (32, 512, 2048, 8192):
        path = root / f"explicit-ids-{n}.jsonl"
        write_events(path, turns(n, True))
        yield f"seq-explicit-{n}", observe(definition, path, "--param", "needle=Final checkpoint")
    path = root / "boundary-ids-8192.jsonl"
    write_events(path, turns(8192, False))
    yield "seq-boundary-8192", observe(definition, path, "--param", "needle=Final checkpoint")
    path = root / "mixed-turn-ids.jsonl"
    write_events(path, [
        dict(type="user_message", message="Synthetic prompt"),
        dict(type="task_started", turn_id="repeat"),
        dict(type="user_message", message="First prompt", turn_id="repeat"),
        dict(type="task_started", turn_id="late"),
        dict(type="task_started", turn_id="repeat"),
        dict(type="user_message", message="Second prompt", turn_id="unknown"),
        dict(type="agent_message", message="First answer", turn_id="repeat"),
        dict(type="task_complete", turn_id="repeat"),
        dict(type="agent_message", message="Late answer", turn_id="late"),
        dict(type="agent_message", message="Synthetic answer", turn_id="turn-1"),
        dict(type="task_complete", turn_id="turn-1"),
    ])
    os.utime(path, (1785580000, 1785580000))  # Keep unfinished turns past the freshness cutoff.
    yield "seq-mixed-ids", ["seq", "turns", "--path", str(path), "--format", "json"]
    path = root / "tool-heavy-512.jsonl"
    write_trace(path, 512)
    yield "seq-tool-heavy-512", observe(definition, path, "--param", "needle=Verified unit 511.")


def set_cases(root):
    def case(op, name, left, right):
        definition = root / f"set-rule-{op}.json"
        definition.write_text(compact({
            "schema": "ledger-artifact-definition/v1", "id": f"example/{op}", "owner": "example",
            "requires": {"abi": "ledger-artifact-abi/v1", "operators": [op]},
            "inputs": {"record": {"codec": "json", "max_bytes": 1 << 20}},
            "canonicalization": {}, "shape": {},
            "constraints": {"laws": [[op, {"left": "/include", "right": "/exclude"}]]},
            "identity": {}, "storage": {"kind": "pure"}, "operations": {}, "projections": {},
            "bounds": {"max_input_bytes": 1 << 20, "max_store_bytes": 1 << 20,
                       "max_records": 16384, "max_output_bytes": 4096,
                       "max_diagnostics": 4, "max_reducer_states": 1},
        }) + "\n")
        record = root / f"set-input-{name}.json"
        record.write_text(compact(dict(include=left, exclude=right)) + "\n")
        return name, ["ledger", "validate", "--definition", str(definition),
                      "--input", f"record={record}", "--format", "json"]

    ids = [f"record-{i:08d}" for i in range(16384)]
    for n in (32, 512, 2048, 4096):
        yield case("disjoint", f"disjoint-{n}", ids[:n], ids[n:2 * n])
        yield case("set-equality", f"set-equality-{n}", ids[:n], ids[:n][::-1])
    yield case("subset", "subset-2048-of-4096", ids[:2048], ids[:4096][::-1])
    yield case("superset", "superset-4096-of-2048", ids[:4096][::-1], ids[:2048])
    yield case("set-equality", "equal-duplicates", ids[:64] * 2, ids[63::-1])
    yield case("disjoint", "disjoint-empty", [], ids[:64])
    mixed = [False, None, 2, ["abc"], {"x": "alpha"}, *ids[:64]]
    yield case("set-equality", "equal-mixed", mixed, mixed[::-1])
    yield case("disjoint", "disjoint-mixed", mixed, [True, 3, "abc", *ids[64:128]])
    yield case("subset", "subset-16-first-of-16384", [ids[0]] * 16, ids)


def capture(argv, timeout, limit, env):
    def remaining():
        left = deadline - time.monotonic()
        if left <= 0:
            raise subprocess.TimeoutExpired(argv, timeout)
        return left

    stdout, stderr = bytearray(), bytearray()
    deadline = time.monotonic() + timeout
    with subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          bufsize=0) as child:
        try:
            with selectors.DefaultSelector() as ready:
                ready.register(child.stdout, selectors.EVENT_READ, stdout)
                ready.register(child.stderr, selectors.EVENT_READ, stderr)
                while ready.get_map():
                    for key, _ in ready.select(remaining()):
                        room = limit - len(key.data)
                        chunk = os.read(key.fd, min(65536, room + 1))
                        if len(chunk) > room:
                            raise ValueError(f"{argv[:2]} exceeded {limit} bytes on one stream")
                        if chunk:
                            key.data.extend(chunk)
                        else:
                            ready.unregister(key.fd)
            status = child.wait(timeout=remaining())
        except BaseException:
            child.kill()
            raise
    result = subprocess.CompletedProcess(argv, status, bytes(stdout), bytes(stderr))
    result.check_returncode()
    return result


def check_versions(roots, bins, timeout, env):
    versions = {}
    for side, path in bins.items():
        versions[side] = {}
        for app in ("seq", "ledger"):
            expected = read_input(roots[side] / "apps" / app / "VERSION", 128).decode().strip()
            result = capture([path / app, "--version"], timeout, 4 << 10, env[side])
            if not expected or result.stdout.decode().strip() != expected:
                raise ValueError(f"{side} {app} version mismatch, expected {expected}")
            versions[side][app] = expected
    return versions


def check_case(name, argv, versions, bins, env, common, warm):
    pair = []
    for side, path in bins.items():
        result = capture([path / argv[0], *argv[1:]], common["TIMEOUT"], 8 << 20, env[side])
        body = json.loads(result.stdout)
        if warm is not None:
            stats = body["stats" if argv[1] == "observe" else "compile_stats"]
            if stats["cache_write_failed"] or (warm and not stats["cache_hit"]):
                raise ValueError(f"{name} {side} cache warmup failed")
        if argv[1] == "observe":
            expected = 1
            if name.startswith("payload-"):
                count = int(name.split("-")[-1])
                expected += 2 * count + 4 * (count // 8)
            elif name.startswith("lineage-"):
                expected = int(name.split("-")[-1]) // 8
            if body["seq_version"] != versions[side]["seq"] or len(body["data"]["rows"]) != expected:
                raise ValueError(f"{name} wrong Seq version or row count")
        if argv[1] == "validate" and not body["valid"]:
            raise ValueError(f"{name} rejected input")
        pair.append((common["stable_output"](argv, result.stdout), result.stderr))
    if pair[0] != pair[1]:
        raise ValueError(f"{name} output mismatch")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ("--base", "--candidate", "--output"):
        parser.add_argument(flag, type=Path, required=True)
    parser.add_argument("--rounds", type=int, default=21)
    args = parser.parse_args()
    if sys.platform != "darwin" or not 1 <= args.rounds <= 101:
        parser.error("use macOS (wait4 reports bytes) and 1 to 101 paired rounds")
    roots = {"baseline": args.base.resolve(), "candidate": args.candidate.resolve()}
    sources = {side: root / "zig-out/bin" for side, root in roots.items()}
    common = runpy.run_path(str(Path(__file__).resolve().parents[1] / "seq-ledger/measure.py"))
    signal.signal(signal.SIGALRM, common["deadline"])

    def hashes(bins):
        return {side: {app: hashlib.sha256(read_input(path / app, BINARY_LIMIT)).hexdigest()
                       for app in ("seq", "ledger")} for side, path in bins.items()}

    report = dict(macOS=platform.mac_ver()[0], arch=platform.machine(), rounds=args.rounds,
                  binaries_sha256=hashes(sources))
    with tempfile.TemporaryDirectory() as tmp:
        work = Path(tmp).resolve()
        bins = {side: work / side / "bin" for side in roots}
        for side, path in bins.items():
            path.mkdir(parents=True)
            for app in report["binaries_sha256"][side]:
                (path / app).write_bytes(read_input(sources[side] / app, BINARY_LIMIT))
                (path / app).chmod(0o500)
        if hashes(bins) != report["binaries_sha256"]:
            raise ValueError("binaries changed during copy")
        env = {side: dict(HOME=str(work), SEQ_CACHE_DIR=str(work / side / "seq"),
                          LEDGER_CACHE_DIR=str(work / side / "ledger")) for side in bins}
        versions = check_versions(roots, bins, common["TIMEOUT"], env)
        fixtures = roots["baseline"] / "apps/seq/src/v1/fixtures"
        cases = [*payload_cases(work, fixtures), *turn_cases(work, fixtures, common["write_trace"]),
                 *set_cases(work)]
        samples = {name: [] for name, _ in cases}
        for name, argv in cases:
            for warm in (False, True) if argv[1] in ("observe", "validate") else (None,):
                check_case(name, argv, versions, bins, env, common, warm)
        for i in range(args.rounds):
            order = list(bins)[::-1] if i % 2 else list(bins)
            for name, argv in cases:
                samples[name].append({
                    side: common["measure"]([str(bins[side] / argv[0]), *argv[1:]], env[side])
                    for side in order
                })
            cases = cases[1:] + cases[:1]
    if hashes(sources) != report["binaries_sha256"]:
        raise ValueError("binaries changed during measurement")
    common["summarize"](samples)
    for name, pairs in samples.items():
        report[name] = {f"{side}_{metric}": [pair[side][metric] for pair in pairs]
                        for side in bins for metric in ("wall_ns", "rss_bytes")}
    lines = [f"  {compact(key)}: {compact(value)}" for key, value in report.items()]
    args.output.write_text("{\n" + ",\n".join(lines) + "\n}\n")


if __name__ == "__main__":
    main()
