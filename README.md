# dsh-ohos-patch

让 `@deepseek-ai/dsh` 在 HarmonyOS / OpenHarmony (arm64) 上跑起来的补丁脚本。

**简体中文** · [English](./README.en.md)

## 背景

`@deepseek-ai/dsh` 依赖若干仅发布 darwin / linux / win32 预编译产物的原生模块，在 OpenHarmony 上直接 `npm i -g` 后无法启动。本脚本做最小改动，使其可用。

## 要求

| 项 | 说明 |
| --- | --- |
| 平台 | HarmonyOS / OpenHarmony, arm64 |
| Shell | `sh` / POSIX |
| 依赖 | 已安装 `@deepseek-ai/dsh`、`node`、`npm`（在线安装另需 `curl`） |
| 权限 | 对 npm 全局目录有写权限（不要用 `sudo` 混跑） |

## 用法

```sh
# 先装 dsh（已装可跳过）
npm i -g @deepseek-ai/dsh
```

下文用 `$URL` 指代脚本地址：

```sh
URL=https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh
```

### 在线安装（推荐）

不克隆仓库，`curl` 取到脚本直接执行：

```sh
curl -fsSL $URL | sh
```

其他模式用 `sh -s --` 把参数传给脚本：

```sh
curl -fsSL $URL | sh -s -- --check     # 只看状态，不改文件
curl -fsSL $URL | sh -s -- --verify    # 只跑验证
curl -fsSL $URL | sh -s -- --unpatch   # 按 .orig 备份回滚
curl -fsSL $URL | sh -s -- --help      # 帮助
```

固定到某个 tag 或 commit（脚本行为会变，建议生产环境锁版本）：

```sh
curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/<tag>/dsh-ohos-patch.sh | sh
```

不放心管道执行时，先落盘审阅再跑：

```sh
curl -fsSL $URL -o ~/.cache/dsh-ohos-patch.sh
sh ~/.cache/dsh-ohos-patch.sh --check   # 先看状态
sh ~/.cache/dsh-ohos-patch.sh           # 再打补丁
```

### 本地仓库

```sh
git clone git@github.com:StormDAmon/dsh-ohos-patch.git
cd dsh-ohos-patch
./dsh-ohos-patch.sh
```

dsh 升级后会覆盖补丁，重跑一次即可（同一条 `curl` 命令）。

## 补丁清单

| # | 目标 | 做法 |
| --- | --- | --- |
| 1 | `node-addon-require-builtin` | 替换为纯 JS 兼容层，回落 `require()`（需 `--expose-internals`） |
| 2 | `dsh` 入口 | 换成包装脚本，注入 `--expose-internals`，原软链存为 `dsh.bin-link` |
| 3 | `node-pty` | 从 `@ohos-ports/node-pty` 取 `openharmony-arm64/pty.node` |
| 4 | `sharp` | 整体替换为 `@ohos-ports/sharp`，自动匹配当前 sharp 版本 |
| 5 | `dsh-credentials-local` | 跳过权限位校验（ohos 沙箱会把 `600` 归一化为 `660`），告警一次 |
| 6 | shell PATH | 向 `.zshrc` / `.bashrc` / `.profile` 追加 `~/.local/bin` |

## 环境变量

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `DSH_PREFIX` | `~/.local` | npm 全局前缀 |
| `DSH_NODE` | 自动探测 | node 可执行文件 |
| `DSH_PATCH_CACHE` | `~/.cache/dsh-ohos-patch` | 下载缓存目录 |
| `PTY_PORT_VERSION` | `1.1.0-beta.4` | `@ohos-ports/node-pty` 版本 |
| `SHARP_PORT_VERSION` | 自动匹配 | `@ohos-ports/sharp` 版本 |

在线安装时把变量放在 `sh` 前即可：

```sh
curl -fsSL $URL | DSH_PREFIX="$HOME/.local" sh
```

## 说明

- 所有改动前会备份为 `*.orig`，随时可用 `--check` 复核状态。
- 补丁 5 是锚点式注入，上游若改动实现会提示「锚点未命中」，需人工核对。
- 补丁 3 的二进制与补丁 6 的 PATH 配置在回滚时保留（无副作用）。
- 脚本按管道执行做了兼容（子进程不消费 stdin），`curl | sh` 与本地执行行为一致。
- 仅在本机 OpenHarmony arm64 环境验证，其他平台不要使用。

[English version →](./README.en.md)
