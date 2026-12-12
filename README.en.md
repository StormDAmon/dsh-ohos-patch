# dsh-ohos-patch

Makes `@deepseek-ai/dsh` work on HarmonyOS / OpenHarmony (arm64).

[简体中文](./README.md) · **English**

The repo ships two scripts with separate jobs:

| Script | Job |
| --- | --- |
| `dsh-ohos-patch.sh` | **Patches** — edits files inside the dsh package (and the `dsh` entry), backed up as `*.orig`, rolled back by `--unpatch`; installs nothing, touches no shell config |
| `dsh-ohos-start.sh` | **Easy start** — installs pnpm, fixes `PATH`, launches dsh with the right node; edits nothing inside the dsh package |

## Install and start

```sh
# 1) install dsh
npm i -g @deepseek-ai/dsh

# 2) apply patches
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh

# 3) prepare the launch environment (pnpm + PATH)
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-start.sh | sh -s -- --setup

# 4) start
dsh-start              # dsh web by default; usable from any new terminal
dsh-start --profile tui
```

`dsh-start` is the easy-start entry: running `dsh-ohos-start.sh --setup` from a file installs it (a symlink to the script). Piped `curl | sh` has no script path, so it is not installed — download the script and run it directly for the prepare-and-launch path.

## dsh-ohos-patch.sh (patches)

Pass flags via `sh -s --`, e.g. `... | sh -s -- --check`.

| Flag | Purpose |
| --- | --- |
| (none) | Apply patches, idempotent |
| `--check` | Report status only, no writes |
| `--verify` | Verification only |
| `--unpatch` | Roll back from `.orig` backups |
| `--janitor` | List reclaimable `dsh-*` temp dirs (read-only) |
| `--janitor --yes` | Delete the listed dirs (24h threshold) |
| `--janitor --yes --empty-only` | Delete empty dirs only; non-empty ones are reported as `HOLD` |

| Variable | Default | Purpose |
| --- | --- | --- |
| `DSH_PREFIX` | `~/.local` | npm global prefix |
| `DSH_NODE` | auto-detected | node binary |
| `DSH_PATCH_CACHE` | `~/.cache/dsh-ohos-patch` | download cache |
| `PTY_PORT_VERSION` | `1.1.0-beta.4` | `@ohos-ports/node-pty` version |
| `SHARP_PORT_VERSION` | auto-matched | `@ohos-ports/sharp` version |
| `DSH_JANITOR_AGE_HOURS` | `24` | janitor mtime threshold, in hours |
| `DSH_JANITOR_ROOTS` | `$HOME:/tmp` | roots the janitor scans (colon separated) |

Ten patches: require-builtin JS fallback, `dsh` entry with `--expose-internals`, node-pty prebuild, sharp port package, credential-mode exemption, pure-JS flock fallback, session-log link publish fallback, resource-protocol key as plain string parsing, spill trust-predicate normalization, terminal process inspection (foreground process group / stdin waiting).

Two more things belong to the temp-directory story and pair with patch 9:

- **TMPDIR fallback (written into the `dsh` wrapper by patch 2)**: hishell and similar terminals inject `TMPDIR=$HOME` into child processes, so every `mkdtemp(join(tmpdir(), ...))` in dsh lands in the home directory. The wrapper re-points it in the order `DSH_TMPDIR` > inherited `TMPDIR` (not the home dir and writable) > `/tmp` > `~/.cache/dsh-tmp`, so it applies no matter how dsh is started.
- **janitor (`--janitor`)**: `dsh-subprocess-*` and `dsh-workspace-changes-*` have no startup sweep upstream (the former rmdirs only on exit when empty, the latter only via `dispose()`), so a killed process leaks them forever. The janitor matches exact names (`dsh-(spill|subprocess|workspace-changes|flock)-` plus six alphanumerics) and the fixed name `dsh-screen-hls`, skips anything still held by a live process (`/proc/<pid>/fd`, `cwd`, `maps`, `environ`), and deletes only entries older than the threshold.

## dsh-ohos-start.sh (easy start)

| Flag | Purpose |
| --- | --- |
| (none) | Prepare the environment, then boot `dsh web` |
| `--setup` | Prepare the environment only (pnpm, PATH, dsh-start entry) |
| `--check` | Report environment status only, no writes |
| `--clean` | Undo this script's environment changes (the pnpm package itself is kept) |
| anything else | Passed through to dsh unchanged; put the profile first, e.g. `web --no-open --port 3098` |

| Variable | Default | Purpose |
| --- | --- | --- |
| `DSH_PREFIX` | `~/.local` | npm global prefix (pnpm lives here) |
| `DSH_NODE` | auto-detected | node binary |
| `PNPM_VERSION` | `10` | pnpm version for plugin management |
| `DSH_TMPDIR` | `/tmp` | temp dir; `=inherit` leaves the terminal-injected `TMPDIR` alone |

What it does:

1. Resolves node (`DSH_NODE` → `PATH` → `~/.harmonybrew/bin` → `/usr/bin` → `/usr/local/bin`).
2. Installs pnpm into `DSH_PREFIX` and replaces its entry with a self-contained wrapper (no dependency on `PATH` or `#!/usr/bin/env node`).
3. Appends `$DSH_PREFIX/bin` to `.zshrc` / `.bashrc` / `.profile` and prepends `PATH` inside the `dsh` wrapper, so a dsh launched from a GUI or a minimal `PATH` can still resolve pnpm.
4. Boots dsh with the pinned node and `--expose-internals`, exporting `DSH_NODE` / `PATH` / `TMPDIR` to the whole process tree.

## Notes

- Requires `@deepseek-ai/dsh` first (`npm i -g @deepseek-ai/dsh`).
- A dsh upgrade overwrites the patches — re-run the patch step; it also rebuilds `$PREFIX/bin/dsh`, so re-run `dsh-ohos-start.sh --setup` to restore the PATH prepend.
- Patched files are backed up as `*.orig`; `--unpatch` restores them.
- OpenHarmony arm64 only.
- A plugin panel error like “cannot fetch plugin info … `spawn pnpm ENOENT`” means plugin management cannot find pnpm — run `dsh-ohos-start.sh --setup` once.
- The right sidebar preview showing “The file resource service is unavailable.” happens because ArkWeb parses non-special schemes like `dsh-resource://file/…` as opaque paths, so `new URL().hostname` is empty and the client sees no provider for the `file` protocol. Patch 8 reads the protocol key from the address text instead; refresh the page after applying it.
- A home directory filling up with `dsh-spill-*` / `dsh-workspace-changes-*` / `dsh-subprocess-*`: this filesystem normalizes newly created directories to `2771` (`chmod 700` does not stick) and attributes them to a uid other than `process.geteuid()`, while `/tmp` has no sticky bit — so the spill sweep judges every historical root unsafe and skips it (the log fills with `spill-local: skipped unsafe root ...`), and the other two kinds have no sweep at all. Patch 9 replaces the hard-coded uid/mode comparison with a one-shot capability probe, the TMPDIR fallback moves new directories out of the home directory, and `--janitor` reclaims the old ones. The security boundary stays: a world-writable, non-sticky ancestor is still refused.
- Opening a web terminal fails with `subprocess-local: terminal inspection is unsupported on platform openharmony`: upstream `createProcessInspector()` only knows linux / darwin / win32, and the three kernel facilities it relies on do not hold here — `/proc/<pid>/stat` reports `tty_nr`/`tpgid` as 0 forever (no foreground process group, so Ctrl-C and `inspectForeground` break), `/proc/<pid>/task/<tid>/syscall` and `/proc/<pid>/mem` are unreadable (`isStdinWaiting` is always false, so the UI never learns it can type), and many `/proc/<pid>/stat` reads fail with EACCES even for this user's own processes (`snapshot().complete` never becomes true). Patch 10 keeps `LinuxProcessInspector` but rebuilds those three answers from what this kernel actually exposes: the foreground group is inferred from the shell's wait point (`do_rt_sigsuspend` while waiting for a job, `schedule` back at the prompt) plus the newest process group in the session, stdin waiting uses `/proc/<pid>/wchan` (`schedule` = blocked on the terminal's `read(0)`, `sleep` shows `SLEEP`) guarded by “same group + same terminal device”, and completeness only counts a row that should be ours but cannot be read. Background jobs are never mistaken for foreground, and `sleep`/busy loops are never mistaken for waiting on input.
- Earlier versions configured shell PATH and installed pnpm from the patch script; that now lives in `dsh-ohos-start.sh` so the patch script only patches.

[中文版 →](./README.md)
