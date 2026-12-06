# dsh-ohos-patch

A patch script that makes `@deepseek-ai/dsh` work on HarmonyOS / OpenHarmony (arm64).

[简体中文](./README.md) · **English**

## Why

`@deepseek-ai/dsh` ships native modules with prebuilds only for darwin / linux / win32. On OpenHarmony a plain `npm i -g` yields a CLI that won't start. This script applies the minimum set of edits to fix that.

## Requirements

| Item | Notes |
| --- | --- |
| Platform | HarmonyOS / OpenHarmony, arm64 |
| Shell | `sh` / POSIX |
| Deps | `@deepseek-ai/dsh`, `node`, `npm` installed (`curl` for online install) |
| Permissions | Write access to the npm global prefix (don't mix `sudo`) |

## Usage

```sh
# install dsh first (skip if already installed)
npm i -g @deepseek-ai/dsh
```

Throughout, `$URL` stands for the script location:

```sh
URL=https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh
```

### Online install (recommended)

No clone needed — fetch and run in one shot:

```sh
curl -fsSL $URL | sh
```

Pass flags through `sh -s --`:

```sh
curl -fsSL $URL | sh -s -- --check     # report status, no writes
curl -fsSL $URL | sh -s -- --verify    # verification only
curl -fsSL $URL | sh -s -- --unpatch   # roll back from .orig backups
curl -fsSL $URL | sh -s -- --help      # help
```

Pin to a tag or commit (behaviour changes over time; lock it for repeatable runs):

```sh
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/<tag>/dsh-ohos-patch.sh | sh
```

Prefer to review before running:

```sh
curl -fsSL $URL -o ~/.cache/dsh-ohos-patch.sh
sh ~/.cache/dsh-ohos-patch.sh --check   # status first
sh ~/.cache/dsh-ohos-patch.sh           # then patch
```

### Local clone

```sh
git clone git@github.com:StormDAmon/dsh-ohos-patch.git
cd dsh-ohos-patch
./dsh-ohos-patch.sh
```

Upgrading dsh overwrites the patches — just re-run the same `curl` command.

## Patches

| # | Target | Action |
| --- | --- | --- |
| 1 | `node-addon-require-builtin` | Replace with a pure-JS shim falling back to `require()` (needs `--expose-internals`) |
| 2 | `dsh` entrypoint | Replace with a wrapper injecting `--expose-internals`; original symlink kept as `dsh.bin-link` |
| 3 | `node-pty` | Drop in `openharmony-arm64/pty.node` from `@ohos-ports/node-pty` |
| 4 | `sharp` | Swap for `@ohos-ports/sharp`, auto-matched to the installed sharp version |
| 5 | `dsh-credentials-local` | Bypass the mode-bit check (the ohos sandbox normalizes `600` to `660`), warn once |
| 6 | shell PATH | Append `~/.local/bin` to `.zshrc` / `.bashrc` / `.profile` |

## Environment variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `DSH_PREFIX` | `~/.local` | npm global prefix |
| `DSH_NODE` | auto-detected | node binary |
| `DSH_PATCH_CACHE` | `~/.cache/dsh-ohos-patch` | download cache |
| `PTY_PORT_VERSION` | `1.1.0-beta.4` | `@ohos-ports/node-pty` version |
| `SHARP_PORT_VERSION` | auto-matched | `@ohos-ports/sharp` version |

For online installs, put them in front of `sh`:

```sh
curl -fsSL $URL | DSH_PREFIX="$HOME/.local" sh
```

## Notes

- Every modified file is backed up as `*.orig`; run `--check` anytime to re-verify status.
- Patch 5 is anchor-based injection. If upstream changes its implementation, the script reports "anchor miss" and needs manual review.
- The pty binary (patch 3) and PATH lines (patch 6) survive `--unpatch`; both are harmless.
- Piped execution is supported: child processes never consume stdin, so `curl | sh` behaves exactly like a local run.
- Verified only on a local OpenHarmony arm64 device. Do not use elsewhere.

[中文版 →](./README.md)
