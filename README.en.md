# dsh-ohos-patch

Makes `@deepseek-ai/dsh` work on HarmonyOS / OpenHarmony (arm64).

[简体中文](./README.md) · **English**

## Install

```sh
npm i -g @deepseek-ai/dsh
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh
```

## Flags

| Flag | Purpose |
| --- | --- |
| (none) | Apply patches, idempotent |
| `--check` | Report status only, no writes |
| `--verify` | Verification only |
| `--unpatch` | Roll back from `.orig` backups |

```sh
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh -s -- --check
```

## Environment variables

| Variable | Default | Purpose |
| --- | --- | --- |
| `DSH_PREFIX` | `~/.local` | npm global prefix |
| `DSH_NODE` | auto-detected | node binary |
| `DSH_PATCH_CACHE` | `~/.cache/dsh-ohos-patch` | download cache |
| `PTY_PORT_VERSION` | `1.1.0-beta.4` | `@ohos-ports/node-pty` version |
| `SHARP_PORT_VERSION` | auto-matched | `@ohos-ports/sharp` version |

## Notes

- A dsh upgrade overwrites the patches — re-run the install command.
- Patched files are backed up as `*.orig`; `--unpatch` restores them.
- OpenHarmony arm64 only.

[中文版 →](./README.md)
