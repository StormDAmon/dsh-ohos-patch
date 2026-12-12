# dsh-ohos-patch

让 `@deepseek-ai/dsh` 在 HarmonyOS / OpenHarmony (arm64) 上可用。

**简体中文** · [English](./README.en.md)

仓库有两个脚本，职责分开：

| 脚本 | 职责 |
| --- | --- |
| `dsh-ohos-patch.sh` | **补丁**：只改 dsh 包内文件（含 dsh 入口），`*.orig` 备份、`--unpatch` 回滚；不装软件、不改 shell 配置 |
| `dsh-ohos-start.sh` | **易启动**：装 pnpm、配 PATH、用正确的 node 拉起 dsh；不改 dsh 包内文件 |

## 安装与启动

```sh
# 1) 装 dsh
npm i -g @deepseek-ai/dsh

# 2) 打补丁
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh

# 3) 准备启动环境（pnpm + PATH）
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-start.sh | sh -s -- --setup

# 4) 启动
dsh-start              # 默认 dsh web；之后新开终端也可直接用
dsh-start --profile tui
```

`dsh-start` 是易启动脚本的入口：以文件方式运行 `dsh-ohos-start.sh --setup` 时会自动装好（软链到脚本本身）；`curl | sh` 方式没有脚本路径，不会装，建议把脚本落盘后使用（直接运行即“准备 + 启动”一条龙）。

## dsh-ohos-patch.sh（补丁）

参数通过 `sh -s --` 传入，如 `... | sh -s -- --check`。

| 参数 | 作用 |
| --- | --- |
| （无） | 打补丁，幂等 |
| `--check` | 只看状态，不改文件 |
| `--verify` | 只跑验证 |
| `--unpatch` | 按 `.orig` 备份回滚 |

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `DSH_PREFIX` | `~/.local` | npm 全局前缀 |
| `DSH_NODE` | 自动探测 | node 可执行文件 |
| `DSH_PATCH_CACHE` | `~/.cache/dsh-ohos-patch` | 下载缓存 |
| `PTY_PORT_VERSION` | `1.1.0-beta.4` | `@ohos-ports/node-pty` 版本 |
| `SHARP_PORT_VERSION` | 自动匹配 | `@ohos-ports/sharp` 版本 |

补丁共 8 项：require-builtin JS 兼容层、dsh 入口 `--expose-internals`、node-pty 预编译、sharp 端口包、凭据权限豁免、flock 纯 JS 兜底、会话日志 link 发布兜底、资源协议键纯字符串解析。

## dsh-ohos-start.sh（易启动）

| 参数 | 作用 |
| --- | --- |
| （无） | 准备环境并启动 `dsh web` |
| `--setup` | 只准备环境（pnpm、PATH、dsh-start 入口） |
| `--check` | 只报告环境状态，不改文件 |
| `--clean` | 撤销本脚本的环境改动（pnpm 包本体保留） |
| 其余参数 | 原样透传给 dsh，profile 写在最前，如 `web --no-open --port 3098` |

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `DSH_PREFIX` | `~/.local` | npm 全局前缀（pnpm 装在这里） |
| `DSH_NODE` | 自动探测 | node 可执行文件 |
| `PNPM_VERSION` | `10` | 插件管理依赖的 pnpm 版本 |

易启动脚本做的事：

1. 定位 node（`DSH_NODE` → `PATH` → `~/.harmonybrew/bin` → `/usr/bin` → `/usr/local/bin`）；
2. 把 pnpm 装进 `DSH_PREFIX`，入口换成自包含包装（不依赖 `PATH` 里有 node，也不依赖 `#!/usr/bin/env node`）；
3. 把 `$DSH_PREFIX/bin` 写进 `.zshrc` / `.bashrc` / `.profile`，并给 `dsh` 包装脚本前置 `PATH`，使图形界面 / 精简 `PATH` 启动的 dsh 也能解析到 pnpm；
4. 以钉住的 node + `--expose-internals` 拉起 dsh，并把 `DSH_NODE` / `PATH` 传给整个进程树。

## 说明

- 需先安装 `@deepseek-ai/dsh`（`npm i -g @deepseek-ai/dsh`）。
- dsh 升级会覆盖补丁：重跑安装命令里的补丁步骤；升级也会重建 `$PREFIX/bin/dsh`，再跑一次 `dsh-ohos-start.sh --setup` 即可恢复 PATH 前置。
- 改动前备份 `*.orig`，`--unpatch` 可回滚。
- 仅适用于 OpenHarmony arm64。
- 插件面板报「无法获取插件信息 … `spawn pnpm ENOENT`」表示插件管理找不到 pnpm，跑一次 `dsh-ohos-start.sh --setup` 即可。
- 右侧 Sidebar 预览文件时显示「文件资源服务不可用」：ArkWeb 把 `dsh-resource://file/…` 这类非特殊 scheme 解析成 opaque path，`new URL().hostname` 是空串，客户端于是认为「没有 file 协议的提供者」。补丁 8 把协议键改成纯字符串解析，打完刷新页面即可。
- 历史版本里补丁脚本曾顺带配置 shell PATH、安装 pnpm；现已拆到 `dsh-ohos-start.sh`，补丁脚本只打补丁。

[English version →](./README.en.md)
