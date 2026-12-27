# Contributing

Read [TigerStyle for skills-zig](docs/engineering/TIGER_STYLE.md) before making
Zig changes. It is the normative engineering contract for new and materially
changed code.

Use Zig 0.17.1. See the [migration notes](docs/engineering/ZIG_017.md) for
the supported platforms, build modes, and dependency qualification.

Before opening a pull request, run the relevant application tests and these
repository checks:

```bash
zig fmt --check <changed-zig-files>
zig test tools/tiger_style/main.zig
zig run tools/tiger_style/main.zig -- audit-diff --base <base> --head <head>
```

From a clean commit, run the exact CI gate:

```bash
zig run tools/tiger_style/main.zig -- audit-commit --head HEAD
```

For a single file or uncommitted work, run:

```bash
zig run tools/tiger_style/main.zig -- audit-files path/to/file.zig
```

Pull requests must explain why the design is correct, which limits apply, how
invalid states are rejected, and what evidence proves the error paths. Follow
the independent release contract in `docs/release/README.md` for shipped CLI
changes.
