# Split-repo to monorepo migration notes

These notes describe the original migration. CAS and Lift have since been
retired. Their paths and commands apply only to historical checkouts.
The pre-retirement CAS baseline was `d92e5e3cf10c203c4515af534aa489195ff7c5db`.

## Goal

Consolidate `seq`, `lift`, and `cas` into one source monorepo to share Zig internals while preserving independent binary releases.

## Mapped paths

- `seq/` -> `apps/seq/`
- `lift/` -> `apps/lift/`
- `cas/` -> `apps/cas/`
- shared helpers -> `libs/core/src/`

## Shared helpers introduced

- `libs/core/src/json_helpers.zig`
- `libs/core/src/io_helpers.zig`
- `libs/core/src/path_helpers.zig`

## Import boundary rule

- For code that depends on shared libraries, avoid deep relative imports from script entrypoints.
- Use named module imports (for example `@import("core_io")`) and wire them in `build.zig` imports per executable.
- Build workflows should call `zig build` steps that provide the module graph instead of raw `zig build-exe` file invocations.

## Independent release guarantees

- Separate tag namespaces (`seq-v*`, `lift-v*`, `cas-v*`)
- Separate release workflows
- Separate artifacts per CLI
- Separate tap maintenance flow

## Validation baseline

- `zig build build-seq -Doptimize=fast`
- `zig build build-lift -Doptimize=fast`
- `zig build build-cas -Doptimize=fast`
- `cd apps/seq && zig build test`
- workflow YAML parse check with `PyYAML`
