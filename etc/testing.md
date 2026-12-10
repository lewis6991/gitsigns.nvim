# Testing Guidelines

Read this file before broad test changes, CI debugging, or test-heavy work.

## Main Commands

- In the sandbox, always raise the file descriptor limit before functional
  tests: `ulimit -n 1024; make test ...`
- `ulimit -n 1024; make test [FILTER=pattern]`: run the functional suite with
  the default Neovim target.
- `ulimit -n 1024; make test-all`: run the suite against Neovim 0.12, 0.13,
  and nightly. Use `make test-012`, `make test-013`, or `make test-nightly` to
  select one version.
- `make build`: format Lua sources and regenerate docs before committing.
- `make doc` / `make doc-check`: regenerate help docs and fail on drift.
- `make emmylua-check`: run the optional static analysis pass.

## Test Selection

- Add or update tests for risky, non-obvious, or broad changes.
- Small localized fixes can skip dedicated regression coverage when existing
  tests already cover the behavior well enough.
- When Neovim internals are touched, run `make test-all`.
- Keep tests deterministic by guarding optional Git features.
