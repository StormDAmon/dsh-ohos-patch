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
| `--janitor` | 列出可回收的 `dsh-*` 临时目录（只读） |
| `--janitor --yes` | 按清单删除（阈值 24h） |
| `--janitor --yes --empty-only` | 只删空目录，非空的记为 `HOLD` 保留 |

| 环境变量 | 默认值 | 说明 |
| --- | --- | --- |
| `DSH_PREFIX` | `~/.local` | npm 全局前缀 |
| `DSH_NODE` | 自动探测 | node 可执行文件 |
| `DSH_PATCH_CACHE` | `~/.cache/dsh-ohos-patch` | 下载缓存 |
| `PTY_PORT_VERSION` | `1.1.0-beta.4` | `@ohos-ports/node-pty` 版本 |
| `SHARP_PORT_VERSION` | 自动匹配 | `@ohos-ports/sharp` 版本 |
| `DSH_JANITOR_AGE_HOURS` | `24` | janitor 的 mtime 阈值（小时） |
| `DSH_JANITOR_ROOTS` | `$HOME:/tmp` | janitor 扫描的根目录（冒号分隔） |

补丁共 10 项：require-builtin JS 兼容层、dsh 入口 `--expose-internals`、node-pty 预编译、sharp 端口包、凭据权限豁免、flock 纯 JS 兜底、会话日志 link 发布兜底、资源协议键纯字符串解析、spill 信任判定归一化适配、终端进程检查（前台进程组 / 标准输入等待）。

另有两件与「临时目录」相关的事，和补丁 9 是配套的：

- **TMPDIR 兜底（补丁 2 写进 `dsh` 包装脚本）**：hishell 等终端会把 `TMPDIR=$HOME` 注入子进程，dsh 里所有 `mkdtemp(join(tmpdir(), …))` 于是全落在家目录。包装脚本按 `DSH_TMPDIR` > 继承的 `TMPDIR`（非家目录且可写）> `/tmp` > `~/.cache/dsh-tmp` 的顺序改指，任何入口启动 dsh 都生效。
- **janitor（`--janitor`）**：`dsh-subprocess-*` 与 `dsh-workspace-changes-*` 上游没有启动期 sweep（前者只有「退出且目录为空」才 rmdir，后者只有 `dispose()` 才 rm），进程被 kill 就永久残留。janitor 只匹配精确名 `^dsh-(spill|subprocess|workspace-changes|flock)-[A-Za-z0-9]{6}$` 与固定名 `dsh-screen-hls`，跳过仍被任何活进程占用的目录（扫 `/proc/<pid>/fd`、`cwd`、`maps`、`environ`），只删 mtime 早于阈值的。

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
| `DSH_TMPDIR` | `/tmp` | 临时目录；`=inherit` 表示不干预终端注入的 `TMPDIR` |

易启动脚本做的事：

1. 定位 node（`DSH_NODE` → `PATH` → `~/.harmonybrew/bin` → `/usr/bin` → `/usr/local/bin`）；
2. 把 pnpm 装进 `DSH_PREFIX`，入口换成自包含包装（不依赖 `PATH` 里有 node，也不依赖 `#!/usr/bin/env node`）；
3. 把 `$DSH_PREFIX/bin` 写进 `.zshrc` / `.bashrc` / `.profile`，并给 `dsh` 包装脚本前置 `PATH`，使图形界面 / 精简 `PATH` 启动的 dsh 也能解析到 pnpm；
4. 以钉住的 node + `--expose-internals` 拉起 dsh，并把 `DSH_NODE` / `PATH` / `TMPDIR` 传给整个进程树。

## 说明

- 需先安装 `@deepseek-ai/dsh`（`npm i -g @deepseek-ai/dsh`）。
- dsh 升级会覆盖补丁：重跑安装命令里的补丁步骤；升级也会重建 `$PREFIX/bin/dsh`，再跑一次 `dsh-ohos-start.sh --setup` 即可恢复 PATH 前置。
- 改动前备份 `*.orig`，`--unpatch` 可回滚。
- 仅适用于 OpenHarmony arm64。
- 插件面板报「无法获取插件信息 … `spawn pnpm ENOENT`」表示插件管理找不到 pnpm，跑一次 `dsh-ohos-start.sh --setup` 即可。
- 右侧 Sidebar 预览文件时显示「文件资源服务不可用」：ArkWeb 把 `dsh-resource://file/…` 这类非特殊 scheme 解析成 opaque path，`new URL().hostname` 是空串，客户端于是认为「没有 file 协议的提供者」。补丁 8 把协议键改成纯字符串解析，打完刷新页面即可。
- 家目录堆 `dsh-spill-*` / `dsh-workspace-changes-*` / `dsh-subprocess-*`：本机文件系统把新建目录归一化成 `2771`（`chmod 700` 无效）、`uid` 与 `process.geteuid()` 也不等，`/tmp` 又没有 sticky 位，于是 spill 的 sweep 把每个历史 root 都判成 unsafe 跳过（日志里一堆 `spill-local: skipped unsafe root …`），而另外两类目录根本没有 sweep。补丁 9 用一次性能力探测顶替写死的 `uid`/权限位比较，TMPDIR 兜底把新目录挪出家目录，历史残留用 `--janitor` 收。安全边界仍保留：人人可写且非 sticky 的祖先目录照样拒绝。
- 打开 Web 终端就报 `subprocess-local: terminal inspection is unsupported on platform openharmony`：上游 `createProcessInspector()` 只认 linux / darwin / win32，而且它依赖的三样内核设施在本机都不成立 —— `/proc/<pid>/stat` 的 `tty_nr`/`tpgid` 恒为 0（拿不到前台进程组，Ctrl-C 与 `inspectForeground` 失效）、`/proc/<pid>/task/<tid>/syscall` 与 `/proc/<pid>/mem` 不可读（`isStdinWaiting` 恒 false，前端等不到「该敲字了」）、大量 `/proc/<pid>/stat` 对本用户进程也 EACCES（`snapshot().complete` 恒 false）。补丁 10 仍复用 `LinuxProcessInspector`，但用本机真正拿得到的证据重建这三件事：前台进程组由 shell 的等待点（等作业时 `do_rt_sigsuspend`，回提示符时 `schedule`）＋会话内最新进程组推断，标准输入等待改用 `/proc/<pid>/wchan`（`schedule` = 阻塞在终端 `read(0)`，`sleep` 是 `SLEEP`）并叠加「同组 + stdin 同终端设备」两道约束，完整性只把「本该属于我、却读不到」算漏读。后台作业不会被误判为前台，`sleep`/忙循环也不会被误判为等输入。
- 历史版本里补丁脚本曾顺带配置 shell PATH、安装 pnpm；现已拆到 `dsh-ohos-start.sh`，补丁脚本只打补丁。

[English version →](./README.en.md)
