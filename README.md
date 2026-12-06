# dsh-ohos-patch

让 `@deepseek-ai/dsh` 在 HarmonyOS / OpenHarmony (arm64) 上可用。

**简体中文** · [English](./README.en.md)

## 安装

```sh
npm i -g @deepseek-ai/dsh
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh
```

## 参数

| 参数 | 作用 |
| --- | --- |
| （无） | 打补丁，幂等 |
| `--check` | 只看状态，不改文件 |
| `--verify` | 只跑验证 |
| `--unpatch` | 按 `.orig` 备份回滚 |

```sh
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh -s -- --check
```

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `DSH_PREFIX` | `~/.local` | npm 全局前缀 |
| `DSH_NODE` | 自动探测 | node 可执行文件 |
| `DSH_PATCH_CACHE` | `~/.cache/dsh-ohos-patch` | 下载缓存 |
| `PTY_PORT_VERSION` | `1.1.0-beta.4` | `@ohos-ports/node-pty` 版本 |
| `SHARP_PORT_VERSION` | 自动匹配 | `@ohos-ports/sharp` 版本 |

## 说明

- dsh 升级后补丁会被覆盖，重跑安装命令即可。
- 改动前备份 `*.orig`，`--unpatch` 可回滚。
- 仅适用于 OpenHarmony arm64。

[English version →](./README.en.md)
