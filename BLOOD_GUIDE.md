# Working on Pocket in Blood

Start with `AGENTS.md`. Check `git status -sb` and `blood --version` (Pocket pins
0.0.22). Read `blood guide`, `blood guide ownership`, `blood guide effects`, and
`blood guide traps` before editing. Use `blood guide list` to find focused help:
`ui`, `ffi`, `testing`, `concurrency`, `std`, and `perf` are useful here.
Check signatures and callers with `blood show SYMBOL --sig` and
`blood show SYMBOL --callers` in the package that defines the symbol.

## Follow the existing data flow

- The desktop combines shared `src/*.blood` with `ui/src/*.blood` in the
  `pocket` namespace. See `ui/build.sh` for exactly which files are staged.
  `src/library.blood` defines tracks and playlists. `src/browse.blood` maps
  scoped IDs to library indices. Persist IDs, never transient indices.
- UI: draw from state using `pkg/ui`. Emit a `UiMsg`, route it in
  `ui/src/shell.blood`, and mutate state in a focused action function.
  `queue_view.blood` and `queue.blood` show this split. Use stable view keys,
  especially for duplicate songs. Keep drawing free of file and network I/O.
  Test gestures with `ui.Scene`, `ui.FakeShell`, and `input_with` as in
  `ui/src/queue_tests.blood`.
- Workers: define a typed `WorkerRequest` in `ui/src/session.blood`, serialize
  only in `connection.blood`, and match replies to outstanding nonzero request
  IDs. See `remote.blood` for cancellation and superseded requests. Keep the
  Collection, playback queue, and device review independent.
- Plex: `plex/src/` owns protocol rules. `plex/main.m` and `plex/worker.inc`
  adapt native services and worker I/O. Validate scoped IDs before requests.
  Never log tokens, URLs with credentials, personal library contents or PINs.
  Never replay an ambiguous non-idempotent write automatically.
- Keep effects explicit. Arguments borrow by default; `mut` and `move` appear
  at both the declaration and call. End a borrow before mutating its owner.
  Move large vectors where ownership changes. `let` bindings are mutable.
  Use `needs` for services and `fails` for recoverable errors. See
  `ui/src/session.blood` and `session_tests.blood` for bounded reads, atomic
  persistence, and `provide { std.sys.MemFs }` tests.
- Use `native/build.sh` for shared C declarations and `plex/build.sh` for the
  Plex package's generated header. Do not hand-edit generated files.

## Isolate builds

Agree on file ownership and interfaces before parallel work. Each agent
builds in its own disposable directory. From the repo root, this tests the
desktop without opening a window or replacing the app:

```bash
(
  set -eu
  work=$(mktemp -d "${TMPDIR:-/tmp}/Pocket-check.XXXXXXXX")
  trap 'rm -rf "$work"' EXIT
  mkdir "$work/src"
  cp ui/package.blood ui/package.lock "$work/"
  for f in src/*.blood; do
    case "$f" in *_tests.blood) continue ;; esac
    cp "$f" "$work/src/"
  done
  cp ui/src/*.blood ui/src/{Keychain,About,PlaylistInput,Player,AirPlay,ResourceLoader,NowPlaying}.m "$work/src/"
  cd "$work"
  export MACOSX_DEPLOYMENT_TARGET=26.0
  blood check
  blood lint
  blood test --release --guard
)
```

For package work, copy the package sources and required sibling dependencies
to a fresh directory, excluding `.blood` and build outputs. Run `blood check`,
`blood lint`, and `blood test --release --guard` where the package has tests.
For the Plex worker, also run `python3 plex/test.py` in an isolated checkout
with its mock fixtures. Report commands, failures and untested cases.
Only the integration agent stages and commits during parallel work.

The conductor runs `./verify.sh` for releases. Use mocked sessions, silent
audio and disposable device fixtures. Do not enable visible tests locally,
write to a real Plex library, or run a physical sync as part of verification.
