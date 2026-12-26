"""Compare two macOS bin directories on synthetic Seq traces and bound Ledger logs."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import signal
import statistics
import subprocess
import sys
import tempfile
import time

TIMEOUT = 30


def compact(value):
    return json.dumps(value, separators=(",", ":"))


def write_trace(path, count):
    with path.open("w") as out:
        def emit(kind, **payload):
            row = dict(timestamp="2026-08-01T10:00:01Z", type=kind, payload=payload)
            out.write(compact(row) + "\n")

        emit("session_meta", id="synthetic-example", cwd="/synthetic/repo")
        for i in range(count):
            emit("event_msg", type="task_started", turn_id=f"t-{i}")
            emit("event_msg", type="user_message", message=f"Inspect unit {i} and verify changes.")
            for j in range(6):
                call = f"call-{i}-{j}"
                emit("response_item", type="function_call", name="exec_command",
                     arguments=compact(dict(cmd=f"cat unit{j}.zig")), call_id=call)
                line = f'pub const field{i} = "unit {j}"; // source file contents\n'
                emit("response_item", type="function_call_output", call_id=call,
                     output="Process exited with code 0\nOutput:\n" + line * (100 + j * 16))
            emit("event_msg", type="agent_message", message=f"Verified unit {i}.")
            emit("event_msg", type="task_complete", turn_id=f"t-{i}")


def seq_cases(root, definitions):
    for count in (32, 512):
        path = root / f"turns-{count}.jsonl"
        write_trace(path, count)
        args = ["--path", str(path), "--format", "json"]
        yield f"turns-{count}", ["seq", "turns", *args]
        yield f"tools-{count}", ["seq", "tool-lifecycle", "--limit", "20", *args]
        for name, source, projection, params in (
            ("brief", "session-brief", "turns", []),
            ("messages", "message-search", "rows", ["--param", "needle=unit",
                                                    "--param", "exclude_session_id="]),
        ):
            yield f"{name}-{count}", [
                "seq", "observe", "--definition", str(definitions / f"{source}.json"),
                "--projection", projection, *params, *args,
            ]


def ledger_cases(root, baseline, env):
    project = Path(__file__).resolve().parents[4]
    fixture = project / "apps/ledger/src/v1/fixtures/event-definition.json"
    definition = json.loads(fixture.read_bytes())
    definition["storage"]["slots"]["events"]["max_bytes"] = 64 << 20
    definition["bounds"].update(
        max_store_bytes=64 << 20, max_records=200000, max_output_bytes=1 << 20,
    )
    limited = root / "events.json"
    limited.write_text(compact(definition))
    definition["bounds"]["max_output_bytes"] = 64 << 20
    definition["projections"]["all"]["pipeline"][1]["count"] = 160000
    export = root / "export.json"
    export.write_text(compact(definition) + "\n")
    for count, width in ((16384, 0), (65536, 512), (131072, 128)):
        for source in (limited, export):
            repo = root / f"{source.stem}-{count}"
            path = repo / ".ledger/example/events.jsonl"
            path.parent.mkdir(parents=True)
            with path.open("w") as out:
                for i in range(count):
                    kind = f"event {i} " + "record content " * (width // 15) if width else "one"
                    out.write(compact(dict(kind=kind, value=i if width else 1)) + "\n")
            store = ["--definition", str(source), "--repo", str(repo)]
            subprocess.run([baseline / "ledger", "transact", *store, "--operation", "bind-existing",
                            "--format", "json"], env=env, check=True,
                           stdout=subprocess.DEVNULL, timeout=TIMEOUT)
            if source == limited:
                yield f"doctor-{count}", ["ledger", "doctor", *store, "--format", "json"]
                for name in ("all", "latest"):
                    yield f"{name}-{count}", [
                        "ledger", "project", *store, "--projection", name, "--format", "json",
                    ]
            else:
                for fmt in ("json", "text", "jsonl", "table", "markdown"):
                    yield f"export-{fmt}-{count}", [
                        "ledger", "project", *store, "--projection", "all", "--format", fmt,
                    ]


def stable_output(argv, raw):
    # The fixture payloads never contain these metadata keys. Preserve all other
    # bytes, including numeric spellings and object member order.
    if argv[1] == "observe":
        obj = json.loads(raw)
        stats = obj["stats"]
        if stats["output_bytes"] != len(raw.removesuffix(b"\n")):
            raise ValueError("Seq reported the wrong serialized length")
        mask = dict(seq_version=obj["seq_version"], as_of_ms=obj["context"]["as_of_ms"],
                    execution_ns=stats["execution_ns"], output_bytes=stats["output_bytes"])
    elif argv[0] == "ledger" and argv[-1] == "json":
        stats = json.loads(raw)["compile_stats"]
        mask = {}
    else:
        return raw
    mask.update(cache_hit=stats["cache_hit"], compile_ns=stats["compile_ns"])
    for key, value in mask.items():
        token = compact({key: value})[1:-1].encode()
        if raw.count(token) != 1:
            raise ValueError(f"expected a single metadata field {key}")
        raw = raw.replace(token, f'"{key}":null'.encode(), 1)
    return raw


def check_pair(name, argv, before, after):
    before = stable_output(argv, before)
    after = stable_output(argv, after)
    if not before or before != after:
        raise ValueError(f"{name} output mismatch")


def deadline(signum, frame):
    raise TimeoutError("benchmark command exceeded its deadline")


def measure(argv, env):
    redirect = [(os.POSIX_SPAWN_OPEN, 1, os.devnull, os.O_WRONLY, 0)]
    start = time.monotonic_ns()
    pid = os.posix_spawn(argv[0], argv, env, file_actions=redirect)
    signal.alarm(TIMEOUT)
    try:
        _, status, usage = os.wait4(pid, 0)
    except TimeoutError:
        if not os.waitpid(pid, os.WNOHANG)[0]:
            os.kill(pid, signal.SIGKILL)
            os.waitpid(pid, 0)
        raise
    finally:
        signal.alarm(0)
    elapsed = time.monotonic_ns() - start
    if status or usage.ru_maxrss <= 0:
        raise RuntimeError(f"invalid sample {argv} status={status} rss={usage.ru_maxrss}")
    return {"wall_ns": elapsed, "rss_bytes": usage.ru_maxrss}


def suite_rounds(cases, samples, app):
    # A sequential run of each command once. RSS is a high-water mark, never a sum.
    groups = [samples[name] for name, argv in cases if argv[0] == app]
    return [{
        side: {
            "wall_ns": sum(pair[side]["wall_ns"] for pair in batch),
            "rss_bytes": max(pair[side]["rss_bytes"] for pair in batch),
        } for side in ("baseline", "candidate")
    } for batch in zip(*groups, strict=True)]


def summarize(samples):
    for name, pairs in samples.items():
        columns = [f"{name:24}"]
        for metric, scale, unit in (("wall_ns", 1e6, "ms"), ("rss_bytes", 2**20, "MiB")):
            medians = {}
            for side in ("baseline", "candidate"):
                values = [pair[side][metric] for pair in pairs]
                median = medians[side] = statistics.median(values)
                span = f"[{min(values) / scale:.2f}, {max(values) / scale:.2f}]"
                columns.append(f"{median / scale:.2f} {span}")
            reduction = 100 * (1 - medians["candidate"] / medians["baseline"])
            columns.append(f"{unit} {reduction:+.1f}%")
        print("  ".join(columns))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("baseline", "candidate", "seq_definitions", "output"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--only", choices=("seq", "ledger"))
    parser.add_argument("--rounds", type=int, default=11)
    args = parser.parse_args()
    if sys.platform != "darwin" or not 1 <= args.rounds <= 101:
        parser.error("use macOS (wait4 reports bytes) and 1 to 101 paired rounds")
    bins = {"baseline": args.baseline.resolve(), "candidate": args.candidate.resolve()}
    signal.signal(signal.SIGALRM, deadline)
    apps = [args.only] if args.only else ["seq", "ledger"]
    hashes = {side: {app: hashlib.sha256((path / app).read_bytes()).hexdigest() for app in apps}
              for side, path in bins.items()}
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp).resolve()
        envs = {side: dict(os.environ, SEQ_CACHE_DIR=str(root / side / "seq"),
                           LEDGER_CACHE_DIR=str(root / side / "ledger")) for side in bins}
        cases = []
        if "seq" in apps:
            cases.extend(seq_cases(root, args.seq_definitions.resolve()))
        if "ledger" in apps:
            cases.extend(ledger_cases(root, bins["baseline"], envs["baseline"]))
        inputs = {Path(arg).name: hashlib.sha256(Path(arg).read_bytes()).hexdigest()
                  for _, argv in cases for arg in argv if arg.endswith((".json", ".jsonl"))}
        for path in sorted(root.glob("events-*/.ledger/example/events.jsonl")):
            inputs[path.parents[2].name + ".jsonl"] = hashlib.sha256(path.read_bytes()).hexdigest()
        samples = {name: [] for name, _ in cases}
        for name, argv in cases:
            pair = [subprocess.check_output([path / argv[0], *argv[1:]], env=envs[side],
                                            timeout=TIMEOUT)
                    for side, path in bins.items()]
            check_pair(name, argv, *pair)
        del pair
        for i in range(args.rounds):
            order = list(bins)[::-1] if i % 2 else list(bins)
            for name, argv in cases:
                samples[name].append({
                    side: measure([str(bins[side] / argv[0]), *argv[1:]], envs[side])
                    for side in order
                })
            cases = cases[1:] + cases[:1]
    for app in apps:
        samples[app + "-suite"] = suite_rounds(cases, samples, app)
    summarize(samples)
    report = dict(macOS=platform.mac_ver()[0], arch=platform.machine(), binaries_sha256=hashes,
                  inputs_sha256=inputs, rounds=args.rounds)
    # Keep the raw data in round order, one case per line.
    for name, pairs in samples.items():
        report[name] = {
            f"{side}_{metric}": [pair[side][metric] for pair in pairs]
            for side in bins for metric in ("wall_ns", "rss_bytes")
        }
    lines = [f"  {compact(key)}: {compact(value)}" for key, value in report.items()]
    args.output.write_text("{\n" + ",\n".join(lines) + "\n}\n")


if __name__ == "__main__":
    main()
