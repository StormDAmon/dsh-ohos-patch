#!/bin/sh
# dsh HarmonyOS / OpenHarmony 补丁脚本
#
# 只做补丁：只改 dsh 包内文件（以及 dsh 入口，--expose-internals 是补丁 1 的前置条件），
# 改动都有 *.orig / *.bin-link 备份，可用 --unpatch 回滚。
# 不装 pnpm、不改 shell 配置、不碰启动环境 —— 那些属于 dsh-ohos-start.sh（约启动）。
#
# 幂等：重复执行只补缺的部分，已打过的跳过。dsh 升级后重跑一次即可。
# 支持本地执行与 curl | sh 在线执行两种方式，参数用 -s -- 传递。
# 用法：
#   ./dsh-ohos-patch.sh             打补丁（已打的跳过）
#   ./dsh-ohos-patch.sh --check     只报告状态，不改任何文件
#   ./dsh-ohos-patch.sh --verify    只跑验证，不写文件
#   ./dsh-ohos-patch.sh --unpatch   按 .orig 备份回滚
#   ./dsh-ohos-patch.sh --janitor             列出可回收的 dsh-* 临时目录（只读）
#   ./dsh-ohos-patch.sh --janitor --yes       按清单删除（默认阈值 24h）
#   ./dsh-ohos-patch.sh --janitor --yes --empty-only  只删空目录，非空的一律留
#
# 在线：
#   curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh -s -- --check
#
# 环境变量：
#   DSH_PREFIX   npm 全局前缀，默认 $HOME/.local
#   DSH_NODE     node 可执行文件，默认自动探测
#   DSH_PATCH_CACHE  下载缓存目录，默认 $HOME/.cache/dsh-ohos-patch
#   DSH_JANITOR_AGE_HOURS  janitor 只删 mtime 早于该小时数的目录，默认 24
#   DSH_JANITOR_ROOTS      janitor 额外扫描的根目录（冒号分隔），默认扫 $HOME 与 tmpdir

set -e

RAW_URL=https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh

HOME_DIR=${HOME:-/storage/Users/currentUser}
PREFIX=${DSH_PREFIX:-$HOME_DIR/.local}
PKG="$PREFIX/lib/node_modules/@deepseek-ai/dsh"
NM="$PKG/node_modules"
CACHE=${DSH_PATCH_CACHE:-$HOME_DIR/.cache/dsh-ohos-patch}
BIN="$PREFIX/bin/dsh"

MODE=apply
JANITOR_YES=0
JANITOR_EMPTY_ONLY=0
WARNINGS=0
ERRORS=0

# curl | sh 时脚本没有自身路径，帮助文本不能靠 sed 读文件，内置一份。
usage() {
  cat <<'EOF'
dsh HarmonyOS / OpenHarmony 补丁脚本

用法：
  sh dsh-ohos-patch.sh             打补丁（已打的跳过）
  sh dsh-ohos-patch.sh --check     只报告状态，不改任何文件
  sh dsh-ohos-patch.sh --verify    只跑验证，不写文件
  sh dsh-ohos-patch.sh --unpatch   按 .orig 备份回滚
  sh dsh-ohos-patch.sh --janitor             列出可回收的 dsh-* 临时目录（只读）
  sh dsh-ohos-patch.sh --janitor --yes       按清单删除（默认阈值 24h）
  sh dsh-ohos-patch.sh --janitor --yes --empty-only  只删空目录，非空的一律留

在线安装：
  curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh
  curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh -s -- --check

环境准备与启动（pnpm、PATH、拉起 dsh）见同仓库的 dsh-ohos-start.sh。

环境变量：
  DSH_PREFIX         npm 全局前缀，默认 $HOME/.local
  DSH_NODE           node 可执行文件，默认自动探测
  DSH_PATCH_CACHE    下载缓存目录，默认 $HOME/.cache/dsh-ohos-patch
  PTY_PORT_VERSION   @ohos-ports/node-pty 版本，默认 1.1.0-beta.4
  SHARP_PORT_VERSION @ohos-ports/sharp 版本，默认按已装 sharp 自动匹配
  DSH_JANITOR_AGE_HOURS janitor 的 mtime 阈值（小时），默认 24
  DSH_JANITOR_ROOTS     janitor 额外扫描的根目录（冒号分隔），默认 $HOME + tmpdir
EOF
  exit 0
}

for arg in "$@"; do
  case "$arg" in
    --check) MODE=check ;;
    --verify) MODE=verify ;;
    --unpatch) MODE=unpatch ;;
    --janitor) MODE=janitor ;;
    --yes|-y) JANITOR_YES=1 ;;
    --empty-only) JANITOR_EMPTY_ONLY=1 ;;
    -h|--help) usage ;;
    *) echo "未知参数: $arg" >&2; exit 2 ;;
  esac
done

log()  { printf '%s\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
skip() { printf '  \033[90m-\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; WARNINGS=$((WARNINGS + 1)); }
die()  { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

WARNINGS=0
ERRORS=0

# ---------- 前置检查 ----------

[ -d "$PKG" ] || die "找不到 dsh 包目录: $PKG（先 npm i -g @deepseek-ai/dsh，或用 DSH_PREFIX 指定前缀）"

NODE_BIN=${DSH_NODE:-}
if [ -z "$NODE_BIN" ]; then
  NODE_BIN=$(command -v node 2>/dev/null || true)
fi
if [ -z "$NODE_BIN" ]; then
  for c in "$HOME_DIR/.harmonybrew/bin/node" /usr/bin/node /usr/local/bin/node; do
    [ -x "$c" ] && { NODE_BIN=$c; break; }
  done
fi
[ -n "$NODE_BIN" ] || die "找不到 node"

NPM_BIN=$(dirname "$NODE_BIN")/npm
[ -x "$NPM_BIN" ] || NPM_BIN=$(command -v npm 2>/dev/null || true)

DSH_VER=$("$NODE_BIN" -e "process.stdout.write(require('$PKG/package.json').version)" 2>/dev/null || echo unknown)
PLATFORM=$("$NODE_BIN" -e "process.stdout.write(process.platform + '/' + process.arch)" 2>/dev/null || echo unknown)

log "dsh      : $DSH_VER  ($PKG)"
log "node     : $NODE_BIN"
log "平台      : $PLATFORM"
log ""

if [ "$PLATFORM" != "openharmony/arm64" ]; then
  warn "当前平台不是 openharmony/arm64，补丁可能不适用"
fi

# ---------- 状态探测函数 ----------

p1_done() {
  f="$NM/node-addon-require-builtin/lib/index.js"
  [ -f "$f" ] && grep -q 'ohos 兼容层' "$f" 2>/dev/null
}

p2_done() {
  [ -f "$BIN" ] && grep -q -- '--expose-internals' "$BIN" 2>/dev/null
}

p3_done() {
  f="$NM/node-pty/prebuilds/openharmony-arm64/pty.node"
  [ -s "$f" ]
}

p4_done() {
  f="$NM/sharp/package.json"
  [ -f "$f" ] && grep -q '"@ohos-ports/sharp"' "$f" 2>/dev/null
}

p5_done() {
  f="$NM/@deepseek-ai/dsh-credentials-local/lib/index.js"
  [ -f "$f" ] && grep -q '__dshOhosCredModeWarned' "$f" 2>/dev/null
}

p6_done() {
  f="$NM/@deepseek-ai/node-addon-system/lib/flock.js"
  [ -f "$f" ] && grep -q 'dsh\.ohos\.flock' "$f" 2>/dev/null
}

p7_done() {
  f="$NM/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js"
  [ -f "$f" ] && grep -q '__dshOhosPublish' "$f" 2>/dev/null
}

p8_done() {
  f="$NM/@deepseek-ai/dsh-client-resources/lib/client.js"
  [ -f "$f" ] && grep -q '__dshOhosProtocolKey' "$f" 2>/dev/null
}

p9_done() {
  f="$NM/@deepseek-ai/dsh-spill-local/lib/index.js"
  [ -f "$f" ] && grep -q '__dshOhosTrustProbe' "$f" 2>/dev/null
}

p10_file() {
  # runner-launch-<hash>.js 的 hash 随上游构建而变，按前缀探测，别写死文件名。
  ls "$NM/@deepseek-ai/dsh-subprocess-local/lib/runner-launch-"*.js 2>/dev/null | head -1
}

p10_done() {
  f=$(p10_file)
  [ -n "$f" ] && [ -f "$f" ] && grep -q '__dshOhosForegroundPgid' "$f" 2>/dev/null
}

tmpdir_done() {
  [ -f "$BIN" ] && grep -q 'dsh-ohos-tmpdir' "$BIN" 2>/dev/null
}

status_line() {
  if "$1"; then printf '\033[32m已应用\033[0m'; else printf '\033[90m未应用\033[0m'; fi
}

if [ "$MODE" = check ]; then
  log "补丁状态:"
  log "  1 require-builtin JS 兼容层   $(status_line p1_done)"
  log "  2 dsh 入口 --expose-internals $(status_line p2_done)"
  log "  3 node-pty ohos 预编译        $(status_line p3_done)"
  log "  4 sharp ohos 端口包           $(status_line p4_done)"
  log "  5 凭据文件权限豁免            $(status_line p5_done)"
  log "  6 flock 纯 JS 兜底            $(status_line p6_done)"
  log "  7 会话日志 link 发布兜底      $(status_line p7_done)"
  log "  8 资源协议键字符串解析        $(status_line p8_done)"
  log "  9 spill 信任判定归一化适配    $(status_line p9_done)"
  log " 10 终端进程检查（前台/输入等待）$(status_line p10_done)"
  log "  + TMPDIR 兜底（dsh 包装脚本） $(status_line tmpdir_done)"
  exit 0
fi

# ---------- 回滚 ----------

if [ "$MODE" = unpatch ]; then
  log "回滚中…"
  f="$NM/node-addon-require-builtin/lib/index.js"
  [ -f "$f.orig" ] && { cp "$f.orig" "$f"; ok "require-builtin 还原"; } || skip "require-builtin 无备份"
  f="$NM/@deepseek-ai/dsh-credentials-local/lib/index.js"
  [ -f "$f.orig" ] && { cp "$f.orig" "$f"; ok "credentials 还原"; } || skip "credentials 无备份"
  f="$NM/@deepseek-ai/node-addon-system/lib/flock.js"
  [ -f "$f.orig" ] && { cp "$f.orig" "$f"; ok "flock 还原"; } || skip "flock 无备份"
  f="$NM/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js"
  [ -f "$f.orig" ] && { cp "$f.orig" "$f"; ok "session-persistence 还原"; } || skip "session-persistence 无备份"
  f="$NM/@deepseek-ai/dsh-client-resources/lib/client.js"
  [ -f "$f.orig" ] && { cp "$f.orig" "$f"; ok "client-resources 还原"; } || skip "client-resources 无备份"
  f="$NM/@deepseek-ai/dsh-spill-local/lib/index.js"
  [ -f "$f.orig" ] && { cp "$f.orig" "$f"; ok "spill-local 还原"; } || skip "spill-local 无备份"
  f=$(p10_file)
  [ -n "$f" ] && [ -f "$f.orig" ] && { cp "$f.orig" "$f"; ok "subprocess-local 还原"; } || skip "subprocess-local 无备份"
  if [ -d "$NM/.sharp-orig" ]; then
    /bin/rm -rf "$NM/sharp"; mv "$NM/.sharp-orig" "$NM/sharp"; ok "sharp 还原"
  else
    skip "sharp 无备份"
  fi
  if [ -f "$BIN.bin-link" ]; then
    /bin/rm -f "$BIN"; mv "$BIN.bin-link" "$BIN"; ok "dsh 入口还原为软链"
  else
    skip "dsh 入口无备份"
  fi
  log "回滚完成。node-pty 二进制保留（无副作用）。"
  exit 0
fi

# 下载并解包一个 npm 包到目录：fetch_pkg <spec> <dstdir>
fetch_pkg() {
  spec=$1; dstdir=$2
  [ -n "$NPM_BIN" ] || die "找不到 npm，无法下载 $spec"
  mkdir -p "$CACHE" "$dstdir"
  ( cd "$CACHE" && "$NPM_BIN" pack "$spec" --silent >/dev/null 2>&1 </dev/null ) || die "下载失败: $spec"
  tgz=$(ls -t "$CACHE"/*.tgz 2>/dev/null | head -1)
  [ -n "$tgz" ] || die "下载产物缺失: $spec"
  tar -xzf "$tgz" -C "$dstdir" </dev/null || die "解包失败: $spec"
}

# ---------- 补丁 1：require-builtin JS 兼容层 ----------

patch1() {
  log "[1/10] node-addon-require-builtin → 纯 JS 兼容层"
  d="$NM/node-addon-require-builtin"
  if [ ! -d "$d" ]; then warn "包不存在，跳过"; return; fi
  f="$d/lib/index.js"
  if p1_done; then skip "已是兼容层"; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi

  [ -f "$f.orig" ] || cp "$f" "$f.orig"

  cat > "$f" <<'JSEOF'
"use strict";
/**
 * [ohos 兼容层] 本平台无 node-addon-require-builtin 的预编译绑定
 * （上游仅发布 darwin / linux / win32，无 openharmony）。
 *
 * 原生可用则走原生；否则回落为 --expose-internals 下的 require()，
 * 与上游 `if (execArgv.includes('--expose-internals')) return req(id)` 同源。
 * require 失败仍然抛错（fail-loud）。原文件：index.js.orig
 */
Object.defineProperty(exports, "__esModule", { value: true });

const { createRequire } = require("node:module");
const node_path_1 = require("node:path");
const req = createRequire(__filename);

function tryCreateEntryApi() {
    try {
        const { createEntryApi } = require("node-addon-native-custom-loader");
        return createEntryApi(node_path_1.resolve(__dirname, ".."));
    } catch (error) {
        if (!globalThis.__dshOhosNativeFallbackWarned) {
            globalThis.__dshOhosNativeFallbackWarned = true;
            const msg = error && error.message ? String(error.message).split("\n")[0] : String(error);
            console.warn("[ohos] node-addon-require-builtin: 无本平台原生绑定，回落 require()（需 --expose-internals）。原因: " + msg);
        }
        return undefined;
    }
}

const nativeApi = tryCreateEntryApi();

function requireBuiltin(moduleId) {
    if (nativeApi !== undefined) return nativeApi.requireBuiltin(moduleId);
    return req(moduleId);
}

function isAllowedInternalId(moduleId) {
    if (nativeApi !== undefined) return nativeApi.isAllowedInternalId(moduleId);
    try { req(moduleId); return true; } catch { return false; }
}

function getBindingInfo() {
    if (nativeApi !== undefined) return nativeApi.getBindingInfo();
    return {
        backend: "expose-internals",
        via: "--expose-internals",
        abi: process.versions.modules,
        platform: process.platform + "-" + process.arch,
    };
}

exports.requireBuiltin = requireBuiltin;
exports.isAllowedInternalId = isAllowedInternalId;
exports.getBindingInfo = getBindingInfo;
exports.default = { requireBuiltin, isAllowedInternalId, getBindingInfo };
JSEOF
  ok "已写入兼容层（备份 index.js.orig）"
}

# ---------- 补丁 2：dsh 入口包装脚本 ----------

patch2() {
  log "[2/10] dsh 入口 → 包装脚本（--expose-internals + TMPDIR 兜底）"
  if p2_done; then skip "已是包装脚本"; ensure_wrapper_tmpdir; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi

  mkdir -p "$PREFIX/bin"

  if [ -f "$BIN" ] && [ ! -f "$BIN.bin-link" ]; then
    if [ -L "$BIN" ]; then
      target=$(readlink "$BIN" 2>/dev/null || true)
      if [ -n "$target" ]; then
        ln -s "$target" "$BIN.bin-link" 2>/dev/null || cp "$BIN" "$BIN.bin-link"
      else
        cp "$BIN" "$BIN.bin-link"
      fi
    else
      cp "$BIN" "$BIN.bin-link"
    fi
  fi
  /bin/rm -f "$BIN"

  {
    cat <<'SHEOF'
#!/bin/sh
# dsh 包装脚本（HarmonyOS/OpenHarmony）
# 本平台无 node-addon-require-builtin 预编译绑定，需 --expose-internals
# 让纯 JS 兼容层能 require Node 内部模块。
set -e
BIN_DIR=$(cd "$(dirname "$0")" && pwd)
DSH_JS="$BIN_DIR/../lib/node_modules/@deepseek-ai/dsh/lib/bin.js"
HOME_DIR=${HOME:-$BIN_DIR/../..}
NODE_BIN="${DSH_NODE:-$(command -v node || true)}"
if [ -z "$NODE_BIN" ]; then
  for c in "$HOME_DIR/.harmonybrew/bin/node" /usr/bin/node /usr/local/bin/node; do
    if [ -x "$c" ]; then NODE_BIN=$c; break; fi
  done
fi
[ -n "$NODE_BIN" ] || { echo "dsh: 找不到 node（可用 DSH_NODE 指定）" >&2; exit 127; }
# dsh-easy-start：[dsh-ohos-start.sh 标记] 前置自身目录，让插件管理能解析 pnpm
PATH="$BIN_DIR:$PATH"
export PATH
SHEOF
    tmpdir_block
    cat <<'SHEOF'
exec "$NODE_BIN" --expose-internals "$DSH_JS" "$@"
SHEOF
  } > "$BIN"
  chmod 750 "$BIN"
  ok "已安装包装脚本"
}

# TMPDIR 兜底块（补丁 2 写进 dsh 包装脚本；dsh-ohos-start.sh 里有一份同源实现）。
#
# 为什么要动 TMPDIR：hishell 等终端会把 TMPDIR=$HOME 注入子进程，dsh 里所有
# mkdtemp(join(tmpdir(), ...)) 于是全落在 $HOME（本机文件系统还会把新建目录
# 归一化成 2771 组可写，落盘文件 0660）。改 TMPDIR 是唯一能同时管住
# dsh-spill / dsh-subprocess / dsh-workspace-changes 三类目录的手段 ——
# 它们都只取自 os.tmpdir()，没有各自的配置项。
#
# 优先级：DSH_TMPDIR（显式指定，须可写）> 继承来的 TMPDIR（非 $HOME 且可写）
#         > /tmp > ~/.cache/dsh-tmp
# 选 /tmp 优先：/tmp 下新建目录拿到的是真 0700、uid 也正常，落盘文件不会被
# 同组应用读到；~/.cache/dsh-tmp 仍会被归一化成 2771，只作兜底。
tmpdir_block() {
  cat <<'SHEOF'
# dsh-ohos-tmpdir：临时目录改指专用位置（本行是标记，勿手改）
case ${DSH_TMPDIR:-} in
  "") ;;
  *) [ -d "$DSH_TMPDIR" ] && [ -w "$DSH_TMPDIR" ] && TMPDIR=$DSH_TMPDIR ;;
esac
case ${TMPDIR:-} in
  ""|"$HOME_DIR"|"$HOME_DIR/"|/) TMPDIR= ;;
  *) { [ -d "$TMPDIR" ] && [ -w "$TMPDIR" ]; } || TMPDIR= ;;
esac
if [ -z "${TMPDIR:-}" ]; then
  if [ -d /tmp ] && [ -w /tmp ]; then
    TMPDIR=/tmp
  else
    TMPDIR="$HOME_DIR/.cache/dsh-tmp"
    mkdir -p "$TMPDIR" 2>/dev/null || TMPDIR=
  fi
fi
if [ -n "${TMPDIR:-}" ]; then export TMPDIR; fi
SHEOF
}

# 老包装脚本没有 TMPDIR 块时补上（不动 dsh-ohos-start.sh 插入的 PATH 行）。
ensure_wrapper_tmpdir() {
  [ -f "$BIN" ] || return 0
  grep -q 'dsh-ohos-tmpdir' "$BIN" 2>/dev/null && return 0
  tmp="$BIN.tmpdir-$$"
  block="$CACHE/tmpdir-block-$$.sh"
  mkdir -p "$CACHE"
  tmpdir_block > "$block"
  if TMPDIR_BLOCK="$block" "$NODE_BIN" - "$BIN" "$tmp" <<'JSEOF'
const fs = require('node:fs')
const [src, dst] = process.argv.slice(2)
const block = fs.readFileSync(process.env.TMPDIR_BLOCK, 'utf8').replace(/\n+$/, '\n')
const lines = fs.readFileSync(src, 'utf8').split('\n')
let at = -1
for (let i = 0; i < lines.length; i++) {
  if (/^\s*exec\s/.test(lines[i])) { at = i; break }
}
if (at < 0) process.exit(3)
lines.splice(at, 0, block.replace(/\n$/, ''))
fs.writeFileSync(dst, lines.join('\n'))
JSEOF
  then
    chmod 750 "$tmp" && mv "$tmp" "$BIN" && ok "已在 dsh 包装脚本补上 TMPDIR 兜底"
  else
    /bin/rm -f "$tmp" "$block"
    warn "dsh 包装脚本里找不到 exec 行，未能补 TMPDIR 兜底"
  fi
  /bin/rm -f "$block"
}

# ---------- 补丁 3：node-pty ohos 预编译 ----------

patch3() {
  log "[3/10] node-pty → 补 openharmony-arm64 预编译"
  d="$NM/node-pty"
  if [ ! -d "$d" ]; then warn "node-pty 不存在，跳过"; return; fi
  if p3_done; then skip "二进制已在位"; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi

  v=${PTY_PORT_VERSION:-1.1.0-beta.4}
  tmp="$CACHE/pty-$$"
  /bin/rm -rf "$tmp"
  fetch_pkg "@ohos-ports/node-pty@$v" "$tmp"
  src="$tmp/package/prebuilds/openharmony-arm64/pty.node"
  [ -f "$src" ] || { warn "端口包内没有 openharmony-arm64/pty.node"; return; }
  mkdir -p "$d/prebuilds/openharmony-arm64"
  cp "$src" "$d/prebuilds/openharmony-arm64/pty.node"
  chmod 750 "$d/prebuilds/openharmony-arm64/pty.node"
  /bin/rm -rf "$tmp"
  ok "已补入 pty.node（@ohos-ports/node-pty@$v）"
}

# ---------- 补丁 4：sharp 换 ohos 端口包 ----------

patch4() {
  log "[4/10] sharp → @ohos-ports 端口包"
  d="$NM/sharp"
  if [ ! -d "$d" ] && [ ! -d "$NM/.sharp-orig" ]; then warn "sharp 不存在，跳过"; return; fi
  if p4_done; then skip "已是端口包"; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi
  [ -n "$NPM_BIN" ] || { warn "无 npm，跳过"; return; }

  cur=$("$NODE_BIN" -e "process.stdout.write(require('$d/package.json').version)" 2>/dev/null || echo "")
  want=${SHARP_PORT_VERSION:-}
  if [ -z "$want" ]; then
    want=$("$NPM_BIN" view @ohos-ports/sharp versions --json 2>/dev/null </dev/null | "$NODE_BIN" -e "
      let s='';process.stdin.on('data',d=>s+=d).on('end',()=>{
        let arr=[];try{arr=JSON.parse(s)}catch{}
        if(!Array.isArray(arr))arr=[arr];
        const cur=process.argv[1];
        const hit=arr.filter(v=>v.startsWith(cur+'-')).pop();
        process.stdout.write(hit||'');
      })" "$cur" 2>/dev/null || true)
  fi
  if [ -z "$want" ]; then
    warn "找不到与 sharp@$cur 匹配的端口版本（可用 SHARP_PORT_VERSION 指定），跳过"
    return
  fi

  tmp="$CACHE/sharp-$$"
  /bin/rm -rf "$tmp"
  mkdir -p "$tmp"
  ( cd "$tmp" && "$NPM_BIN" install --ignore-scripts --no-audit --no-fund "@ohos-ports/sharp@$want" >/dev/null 2>&1 </dev/null ) \
    || { warn "安装 @ohos-ports/sharp@$want 失败，跳过"; return; }

  [ -d "$tmp/node_modules/@ohos-ports/sharp" ] || { warn "端口包结构异常，跳过"; return; }

  if [ ! -d "$NM/.sharp-orig" ]; then
    [ -d "$d" ] && mv "$d" "$NM/.sharp-orig"
  else
    /bin/rm -rf "$d"
  fi
  cp -r "$tmp/node_modules/@ohos-ports/sharp" "$d"
  mkdir -p "$NM/@ohos-ports"
  for p in "$tmp"/node_modules/@ohos-ports/*; do
    n=$(basename "$p")
    [ "$n" = sharp ] && continue
    /bin/rm -rf "$NM/@ohos-ports/$n"
    cp -r "$p" "$NM/@ohos-ports/$n"
  done
  /bin/rm -rf "$tmp"
  ok "已替换为 @ohos-ports/sharp@$want（原包备份 .sharp-orig）"
}

# ---------- 补丁 5：凭据文件权限豁免 ----------

patch5() {
  log "[5/10] dsh-credentials-local → 权限归一化豁免"
  f="$NM/@deepseek-ai/dsh-credentials-local/lib/index.js"
  if [ ! -f "$f" ]; then warn "credentials 插件不存在，跳过"; return; fi
  if p5_done; then skip "已豁免"; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi

  [ -f "$f.orig" ] || cp "$f" "$f.orig"

  if "$NODE_BIN" - "$f" <<'JSEOF'
const fs = require('fs')
const p = process.argv[2]
let s = fs.readFileSync(p, 'utf8')
if (s.includes('__dshOhosCredModeWarned')) { process.exit(0) }
const anchor = '\tif (process.platform === "win32") return;\n\tif ((mode & GROUP_OTHER_BITS) === 0) return;'
const inject = [
  '\tif (process.platform === "win32") return;',
  '\t/* [ohos] HarmonyOS 沙箱把权限位归一化（chmod 600 落盘仍为 660），无法收紧到仅属主可读。',
  '\t   此平台跳过校验并告警一次。 */',
  '\tif (process.platform === "openharmony") {',
  '\t\tif ((mode & GROUP_OTHER_BITS) !== 0 && !globalThis.__dshOhosCredModeWarned) {',
  '\t\t\tglobalThis.__dshOhosCredModeWarned = true;',
  '\t\t\tconsole.warn(`[ohos] ${filename} 权限为 ${(mode & 511).toString(8)}（系统归一化），继续启动`);',
  '\t\t}',
  '\t\treturn;',
  '\t}',
  '\tif ((mode & GROUP_OTHER_BITS) === 0) return;'
].join('\n')
if (!s.includes(anchor)) {
  console.error('ANCHOR_MISS')
  process.exit(3)
}
s = s.replace(anchor, inject)
fs.writeFileSync(p, s)
JSEOF
  then
    ok "已插入豁免（备份 index.js.orig）"
  else
    warn "锚点未命中（上游可能改了实现），需人工核对 $f"
  fi
}

# ---------- 补丁 6：flock 纯 JS 兜底 ----------

patch6() {
  log "[6/10] node-addon-system flock → 纯 JS 兜底"
  d="$NM/@deepseek-ai/node-addon-system"
  if [ ! -d "$d" ]; then warn "包不存在，跳过"; return; fi
  f="$d/lib/flock.js"
  if [ ! -f "$f" ]; then warn "flock.js 不存在，跳过"; return; fi
  if p6_done; then skip "已是兜底实现"; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi

  [ -f "$f.orig" ] || cp "$f" "$f.orig"

  cat > "$f" <<'JSEOF'
/**
 * [ohos flock] HarmonyOS / OpenHarmony 兜底实现。
 *
 * 上游在非 linux/darwin 平台直接抛 ERR_FLOCK_UNSUPPORTED_PLATFORM，
 * 因为 @deepseek-ai/node-addon-system 只发布 darwin/linux 预编译 addon。
 * 本机内核 flock(2) 实际可用（util-linux / python fcntl 实测通过），
 * 缺的只是 openharmony-arm64 的 .node，且本机无 clang/make 无法自行编译。
 *
 * 故用 O_EXCL 侧车文件实现同语义的跨进程排他锁：
 *   - `<session.lock>.ohos-lock` 原子创建即持锁，EEXIST 即竞争；
 *   - 持锁进程崩溃后由 pid 存活检测回收（kill(pid,0) === ESRCH）；
 *   - fd 关闭后由 300ms 轮询 fstat 的 dev/ino 校验回收，fd 被复用时不会误删；
 *   - 同进程重复获取按引用计数放行（与上游 browser worker 的单进程豁免同源）；
 *   - 无法解析 fd 路径或侧车文件不可写时降级为放行，避免锁机制本身阻断 dsh。
 *
 * 与原生实现的已知差异：SIGKILL 后的回收依赖 pid 存活检测，不依赖内核回收；
 * pid 回绕复用理论上会误判为存活（沙箱 pid 空间下概率极低）。
 * 原文件：flock.js.orig
 */
import { createRequire } from 'node:module';
import { dirname, join } from 'node:path';
import { getSystemErrorName } from 'node:util';
import { fstatSync, readFileSync, readlinkSync, unlinkSync, writeFileSync } from 'node:fs';

const OHOS_LOCK_SUFFIX = '.ohos-lock';
const OHOS_REAP_MS = 300;
const ohosHeld = new Map();
let ohosWarned = false;

function ohosWarn(message) {
    if (ohosWarned) return;
    ohosWarned = true;
    console.warn('[ohos] flock 兜底: ' + message);
}

/** Resolve the path behind an open descriptor. */
function ohosFdPath(fd) {
    try {
        return readlinkSync('/proc/self/fd/' + fd);
    } catch {
        return undefined;
    }
}

/** Whether a sidecar is owned by a live foreign process. */
function ohosIsLive(side) {
    let raw;
    try {
        raw = readFileSync(side, 'utf8').trim();
    } catch (error) {
        return error && error.code === 'ENOENT' ? false : true;
    }
    const pid = Number.parseInt(raw, 10);
    if (!Number.isFinite(pid) || pid <= 0) return false;
    if (pid === process.pid) return false;
    try {
        process.kill(pid, 0);
        return true;
    } catch (error) {
        return !(error && error.code === 'ESRCH');
    }
}

function ohosRelease(side) {
    const record = ohosHeld.get(side);
    if (!record) return;
    ohosHeld.delete(side);
    if (record.timer) clearInterval(record.timer);
    try {
        unlinkSync(side);
    } catch {
        /* already gone */
    }
}

function ohosReap(side, record) {
    let alive = false;
    try {
        const stat = fstatSync(record.fd);
        alive = stat.dev === record.dev && stat.ino === record.ino;
    } catch {
        alive = false;
    }
    if (alive) return;
    /* The descriptor backing the lease is gone: the holder released it. */
    if (record.count > 1) return;
    ohosRelease(side);
}

function ohosInstallExitHook() {
    const key = Symbol.for('dsh.ohos.flock.exit');
    if (globalThis[key]) return;
    globalThis[key] = true;
    process.once('exit', () => {
        for (const side of [...ohosHeld.keys()]) {
            try {
                unlinkSync(side);
            } catch {
                /* best effort */
            }
        }
    });
}

/** @returns true when the lock is held, false when a foreign holder exists. */
function ohosAcquire(fd) {
    const target = ohosFdPath(fd);
    if (target === undefined) {
        ohosWarn('无法解析 fd 路径，跳过跨进程排他');
        return true;
    }
    const side = target + OHOS_LOCK_SUFFIX;
    const existing = ohosHeld.get(side);
    if (existing) {
        existing.count += 1;
        return true;
    }
    for (let attempt = 0; attempt < 3; attempt += 1) {
        try {
            writeFileSync(side, String(process.pid), { flag: 'wx', mode: 0o600 });
        } catch (error) {
            const code = error && error.code;
            if (code === 'EEXIST') {
                if (ohosIsLive(side)) return false;
                try {
                    unlinkSync(side);
                } catch {
                    /* raced with another reaper */
                }
                continue;
            }
            ohosWarn('侧车文件不可写（' + code + '），跳过跨进程排他');
            return true;
        }
        const stat = fstatSync(fd);
        const record = { count: 1, fd, dev: stat.dev, ino: stat.ino, timer: null };
        record.timer = setInterval(() => ohosReap(side, record), OHOS_REAP_MS);
        if (typeof record.timer.unref === 'function') record.timer.unref();
        ohosHeld.set(side, record);
        ohosInstallExitHook();
        return true;
    }
    return false;
}

let binding;
function loadBinding() {
    if (binding)
        return binding;
    const { platform, arch } = process;
    if (platform !== 'linux' && platform !== 'darwin') {
        throw Object.assign(new Error(`flock is not supported on ${platform}-${arch}`), {
            code: 'ERR_FLOCK_UNSUPPORTED_PLATFORM',
            syscall: 'flock',
        });
    }
    let filename = 'system.node';
    if (platform === 'linux') {
        // Node's report types omit the libc field supplied by Linux reports.
        const report = process.report.getReport();
        filename = join(report.header.glibcVersionRuntime ? 'glibc' : 'musl', filename);
    }
    const require = createRequire(import.meta.url);
    const manifest = require.resolve(`@deepseek-ai/node-addon-system-${platform}-${arch}/package.json`);
    binding = require(join(dirname(manifest), 'bin', filename));
    return binding;
}

/**
 * Attempt an exclusive, nonblocking lock on the caller's descriptor.
 * @param fd - Open file descriptor to lock; ownership remains with the caller.
 */
export async function tryLockExclusive(fd) {
    if (process.platform === 'openharmony') {
        if (!ohosAcquire(fd)) {
            throw Object.assign(new Error('EAGAIN: flock failed'), {
                code: 'EAGAIN',
                errno: -11,
                syscall: 'flock',
            });
        }
        return;
    }
    const errno = await new Promise((resolve) => {
        loadBinding().tryLock(fd, resolve);
    });
    if (errno === 0)
        return;
    const code = getSystemErrorName(-errno);
    throw Object.assign(new Error(`${code}: flock failed`), {
        code,
        errno,
        syscall: 'flock',
    });
}
JSEOF
  ok "已写入 JS 兜底（备份 flock.js.orig）"
}

# ---------- 补丁 7：会话日志 link 发布兜底 ----------

patch7() {
  log "[7/10] session-persistence → link 发布退化为 rename"
  f="$NM/@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js"
  if [ ! -f "$f" ]; then warn "session-persistence 不存在，跳过"; return; fi
  if p7_done; then skip "已是 rename 兜底"; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi

  [ -f "$f.orig" ] || cp "$f" "$f.orig"

  if "$NODE_BIN" - "$f" <<'JSEOF'
const fs = require('fs')
const p = process.argv[2]
let s = fs.readFileSync(p, 'utf8')
if (s.includes('__dshOhosPublish')) process.exit(0)

const targets = [
  ['await internals.fs.link(staged, currentPath);', 'await __dshOhosPublish(staged, currentPath);'],
  ['await link(tmp, finalPath);', 'await __dshOhosPublish(tmp, finalPath);'],
]
let hit = 0
for (const [from, to] of targets) {
  if (!s.includes(from)) continue
  s = s.split(from).join(to)
  hit += 1
}
if (hit === 0) {
  console.error('ANCHOR_MISS')
  process.exit(3)
}

/* 函数声明会提升，追加到文件尾即可被前面的调用点使用。 */
s += `
/**
 * [ohos publish] HarmonyOS 沙箱拒绝 link(2)（EPERM），而会话日志需要
 * "原子发布且不覆盖已存在文件" 的语义。此处先用 link 保留原行为，
 * 不可用时退化为存在性检查 + 同目录 rename（rename 在同目录内原子）。
 * 竞态窗口仅剩检查与 rename 之间，单写入方（lease 已保证）下不会触发。
 */
async function __dshOhosPublish(from, to) {
	const fsp = await import('node:fs/promises');
	try {
		await fsp.link(from, to);
		return;
	} catch (error) {
		const code = error?.code;
		const unsupported = code === 'EPERM' || code === 'EACCES' || code === 'ENOTSUP' || code === 'EOPNOTSUPP' || code === 'ENOSYS' || code === 'EXDEV';
		if (!unsupported) throw error;
	}
	let exists = true;
	try {
		await fsp.access(to);
	} catch {
		exists = false;
	}
	if (exists) {
		const error = new Error('EEXIST: file already exists, link ' + from + ' -> ' + to);
		error.code = 'EEXIST';
		error.errno = -17;
		error.syscall = 'link';
		throw error;
	}
	await fsp.rename(from, to);
}
`
fs.writeFileSync(p, s)
JSEOF
  then
    ok "已注入 link→rename 兜底（备份 index.js.orig）"
  else
    warn "锚点未命中（上游可能改了实现），需人工核对 $f"
  fi
}

# ---------- 补丁 8：资源协议键改纯字符串解析 ----------
#
# 症状：右侧 Sidebar 打开任何文件，预览一律显示「文件资源服务不可用」。
#
# 根因：client-resources 用 `new URL(address).hostname` 当资源协议键。
# ArkWeb（HarmonyOS 的 WebView）按规范把**非特殊 scheme** 解析成 opaque path：
# `new URL('dsh-resource://file/…')` 的 protocol 是 `dsh-resource:`，但 hostname /
# host 都是空串（authority 留在 pathname 里）。于是每个 file 地址都被登记成
# "没有协议的地址"（protocol 键为 undefined）：
#   - 记录创建时 providerOf(undefined) === undefined → 状态直接是 none；
#   - register() 按协议 attach 既有记录，'file' 这个键下永远没人认领。
# 而 file 资源提供者（dsh-api-workspace-files）其实已注册、Host 侧
# workspaceFiles/stat 也正常；预览器按设计在"协议没有提供者"时不发任何读取请求，
# 只显示那一行。桌面浏览器同一份代码正常，因为它的 URL 解析器给出 hostname='file'。
#
# 修法：协议键不再走 URL 解析器，直接读地址文本（大小写不敏感前缀 + 去端口）。

patch8() {
  log "[8/10] client-resources → 资源协议键改纯字符串解析"
  f="$NM/@deepseek-ai/dsh-client-resources/lib/client.js"
  if [ ! -f "$f" ]; then warn "client-resources 不存在，跳过"; return; fi
  if p8_done; then skip "已是字符串解析"; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi

  [ -f "$f.orig" ] || cp "$f" "$f.orig"

  if "$NODE_BIN" - "$f" <<'JSEOF'
const fs = require('fs')
const p = process.argv[2]
let s = fs.readFileSync(p, 'utf8')
if (s.includes('__dshOhosProtocolKey')) process.exit(0)

/* 原实现是紧挨着的 function protocolOf(...){...}，后面紧跟 function idle(...) */
const start = s.indexOf('function protocolOf(address){')
const end = start < 0 ? -1 : s.indexOf('function idle(status){', start)
if (start < 0 || end < 0) {
  console.error('ANCHOR_MISS')
  process.exit(3)
}

const replacement = [
  '/* [ohos protocol] 资源协议键改为纯字符串解析（原实现见 client.js.orig）。',
  '   ArkWeb 把非特殊 scheme 当 opaque path：new URL(`dsh-resource://file/x`).hostname',
  '   是空串，协议键读成 undefined，已注册的 file 提供者对持有者不可达，',
  '   右侧预览因此一律显示「文件资源服务不可用」。*/',
  'const __dshOhosProtocolKey = 1;',
  'const OHOS_RESOURCE_PREFIX = `dsh-resource://`;',
  'function protocolOf(address){',
  '\tif (typeof address !== `string`) return void 0;',
  '\tif (address.slice(0, OHOS_RESOURCE_PREFIX.length).toLowerCase() !== OHOS_RESOURCE_PREFIX) return void 0;',
  '\tconst rest = address.slice(OHOS_RESOURCE_PREFIX.length);',
  '\tconst cut = rest.search(/[/?#]/);',
  '\tconst authority = cut === -1 ? rest : rest.slice(0, cut);',
  '\tconst host = authority.slice(authority.lastIndexOf(`@`) + 1).split(`:`)[0].toLowerCase();',
  '\treturn host === `` ? void 0 : host;',
  '}',
  '/* [/ohos protocol] */',
  '',
].join('\n')

s = s.slice(0, start) + replacement + s.slice(end)
fs.writeFileSync(p, s)
JSEOF
  then
    ok "已改为纯字符串解析（备份 client.js.orig；刷新页面生效）"
  else
    warn "锚点未命中（上游可能改了实现），需人工核对 $f"
  fi
}

# ---------- 补丁 9：spill-local 信任判定适配权限位归一化 ----------
#
# 症状：$HOME 下 dsh-spill-* 只增不减，每次启动日志都有
#   "spill-local: skipped unsafe root … owned by the current user and not
#    writable by group or others"，一次 70 条。
#
# 根因：dsh-spill-local 的 cleanup sweep 在删任何东西之前先做两道硬编码的
# POSIX 判定（lib/index.js isTrustedDirectory / hasProtectedAncestors）：
#   1) stats.uid === process.geteuid()
#   2) (stats.mode & 0o022) === 0          —— 组/他人不可写
#   3) 祖先链：可写祖先必须带 sticky 位
# 本机两条都不成立，而且是文件系统强制的：
#   - 家目录下新建目录 uid=20001006（gid 1006），进程 geteuid()=20020104；
#   - 新建目录被归一化成 2771，mkdir 后 chmod 700 再 stat 仍是 2771；
#   - /tmp 是 uid=1076 mode=2770，没有 sticky 位。
# 于是 sweep 每次都跑，却把所有历史 root 判为不安全跳过，空目录也不回收。
# 这与 .dsh/.credentials.yaml「权限 660，系统归一化」是同一机制（补丁 5）。
#
# 修法：不改安全边界，只把「能力探测」代替写死的 uid/位比较：
#   - 在 tmpdir() 下 mkdtemp + chmod 700 再 lstat 一次，若 (mode & 0o077) !== 0
#     或 uid !== geteuid()，就认定本机「所有权/权限位不可信」（缓存一次）；
#   - 该状态下：不比较 geteuid()，改为比较「探测目录自身的 uid」——即内核把
#     我归因成谁，两者一致就认为是我自己的目录；也跳过组/他人可写位判定；
#   - 祖先链：只在祖先「人人可写且非 sticky」时拒绝。人人可写（o+w）的祖先
#     仍然拦下，安全边界不放松。
# 有内容的 spill 仍按上游 cleanupPeriodDays（默认 30 天）到期才删，这里不动。

p9_done() {
  f="$NM/@deepseek-ai/dsh-spill-local/lib/index.js"
  [ -f "$f" ] && grep -q '__dshOhosTrustProbe' "$f" 2>/dev/null
}

patch9() {
  log "[9/10] dsh-spill-local → 信任判定适配权限位归一化"
  f="$NM/@deepseek-ai/dsh-spill-local/lib/index.js"
  if [ ! -f "$f" ]; then warn "spill-local 不存在，跳过"; return; fi
  if p9_done; then skip "已适配"; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi

  [ -f "$f.orig" ] || cp "$f" "$f.orig"

  if "$NODE_BIN" - "$f" <<'JSEOF'
const fs = require('fs')
const p = process.argv[2]
let s = fs.readFileSync(p, 'utf8')
if (s.includes('__dshOhosTrustProbe')) process.exit(0)

/* 1) 需要 mkdtempSync / rmdirSync / chmodSync 做能力探测（上游只引了 mkdtempSync）。 */
const importAnchor = 'import { mkdtempSync } from "node:fs";'
const importNext = 'import { chmodSync, lstatSync, mkdtempSync, rmdirSync } from "node:fs";'
if (!s.includes(importAnchor)) {
  console.error('ANCHOR_MISS:import')
  process.exit(3)
}
s = s.replace(importAnchor, importNext)

/* 2) 探测 + 两个判定函数整段替换。 */
const startAnchor = '/** Whether another local OS user cannot replace children of this directory. */'
const endAnchor = '/**\n* Resolve one existing root without admitting a directory another local user\n'
const start = s.indexOf(startAnchor)
const end = start < 0 ? -1 : s.indexOf(endAnchor, start)
if (start < 0 || end < 0) {
  console.error('ANCHOR_MISS:trust')
  process.exit(3)
}

const replacement = [
  'let trustProbe;',
  '/**',
  '* Probe once whether this host reports trustworthy POSIX ownership and mode bits.',
  '* HarmonyOS / OpenHarmony normalize newly created directories (mkdir + chmod 0700',
  '* still reports 2771) and attribute them to a different uid than',
  '* `process.geteuid()`, so the upstream uid/mode predicates would reject every',
  '* directory the backend itself just created. The probe creates a throwaway',
  '* directory below the OS tmpdir, tightens it to 0700, and inspects the result.',
  '*',
  '* @returns The uid the kernel attributes our own files to, and whether the',
  '*   permission bits can be trusted.',
  '*/',
  'function trustProbeResult() {',
  '\tif (trustProbe !== void 0) return trustProbe;',
  '\tconst fallback = {',
  '\tuid: process.geteuid === void 0 ? -1 : process.geteuid(),',
  '\tmodeReliable: true',
  '\t};',
  '\ttry {',
  '\tconst probe = mkdtempSync(join(tmpdir(), "dsh-trust-probe-"));',
  '\ttry {',
  '\tchmodSync(probe, 448);',
  '\tconst stats = lstatSync(probe);',
  '\ttrustProbe = {',
  '\tuid: stats.uid,',
  '\tmodeReliable: (stats.mode & 63) === 0',
  '\t};',
  '\t} finally {',
  '\t/* v8 ignore next -- removing the probe is best-effort cleanup. */',
  '\ttry {',
  '\trmdirSync(probe);',
  '\t} catch {}',
  '\t}',
  '\t} catch {',
  '\t/* v8 ignore next -- a probe directory cannot be created only on a read-only or',
  '\texhausted tmpdir; fall back to the strict upstream behaviour. */',
  '\ttrustProbe = fallback;',
  '\t}',
  '\treturn trustProbe;',
  '}',
  '/** Whether another local OS user cannot replace children of this directory. */',
  'function isTrustedDirectory(stats) {',
  '\tif (!stats.isDirectory()) return false;',
  '\t/* v8 ignore next -- POSIX ownership and mode bits have no Windows equivalent. */',
  '\tif (process.platform === "win32" || process.geteuid === void 0) return true;',
  '\tconst probe = trustProbeResult();',
  '\tif (probe.modeReliable) {',
  '\t/* v8 ignore next -- the strict path is the upstream behaviour on hosts that',
  '\treport trustworthy ownership and mode bits. */',
  '\treturn stats.uid === process.geteuid() && (stats.mode & 18) === 0;',
  '\t}',
  '\t/* [__dshOhosTrustProbe] 本机权限位被归一化：所有权按“内核把我归因成谁”比较',
  '\t（探测目录的 uid），另放宽 geteuid()——不同挂载点归因可能不同，',
  '\t但两者都是本进程自己写出来的目录。组/他人可写位不可信，不再据此拒绝。 */',
  '\treturn stats.uid === probe.uid || stats.uid === process.geteuid();',
  '}',
  '/** Stable identity for de-duplicating aliases of one root. */',
  'function rootIdentity(path, stats) {',
  '\t/* v8 ignore next -- Windows file indexes are not portable inode identities. */',
  '\tif (process.platform === "win32") return path.toLowerCase();',
  '\t/* v8 ignore start -- Windows uses the canonical path identity above; POSIX',
  '\ttests exercise device and inode identity. */',
  '\treturn `${String(stats.dev)}:${String(stats.ino)}`;',
  '\t/* v8 ignore stop */',
  '}',
  '/**',
  '* Check that no ancestor permits another local OS user to replace the selected',
  '* child. A sticky writable ancestor is safe because the child is owned by the',
  '* current user; this admits normal per-process roots below `/tmp`.',
  '*',
  '* [__dshOhosTrustProbe] On a host whose mode bits are normalized (see',
  '* {@link trustProbeResult}) the group-writable bit carries no meaning, so the',
  '* boundary becomes: reject any ancestor that is world-writable AND not sticky.',
  '* That still refuses a shared, unprotected directory while admitting this',
  '* platform\'s `/tmp` (2770) and the normalized user home.',
  '*/',
  'async function hasProtectedAncestors(path) {',
  '\t/* v8 ignore next -- POSIX ancestry checks have no Windows ACL equivalent. */',
  '\tif (process.platform === "win32" || process.geteuid === void 0) return true;',
  '\t/* v8 ignore start -- Windows takes the return above; POSIX tests exercise',
  '\tthe ancestor ownership and mode policy. */',
  '\tconst probe = trustProbeResult();',
  '\tlet child = path;',
  '\tlet childStats = await lstat(child);',
  '\tfor (;;) {',
  '\tconst parent = dirname(child);',
  '\tif (parent === child) return true;',
  '\tconst stats = await lstat(parent);',
  '\t/* v8 ignore next -- every ancestor of a successfully resolved path is a directory. */',
  '\tif (!stats.isDirectory()) return false;',
  '\tif (probe.modeReliable) {',
  '\tconst writableByOthers = (stats.mode & 18) !== 0;',
  '\tconst sticky = (stats.mode & 512) !== 0;',
  '\tif (writableByOthers && !sticky) return false;',
  '\t/* v8 ignore next -- requires an ancestor owned by another OS account inside',
  '\ta writable sticky parent; ordinary test fixtures cannot change uid. */',
  '\tif (writableByOthers && childStats.uid !== probe.uid) return false;',
  '\t} else {',
  '\tconst worldWritable = (stats.mode & 2) !== 0;',
  '\tconst sticky = (stats.mode & 512) !== 0;',
  '\tif (worldWritable && !sticky) return false;',
  '\t}',
  '\tchild = parent;',
  '\tchildStats = stats;',
  '\t}',
  '\t/* v8 ignore stop */',
  '}',
].join('\n')

s = s.slice(0, start) + replacement + s.slice(end)
fs.writeFileSync(p, s)
JSEOF
  then
    ok "已适配信任判定（备份 index.js.orig；重启 dsh web 后 sweep 生效）"
  else
    warn "锚点未命中（上游可能改了实现），需人工核对 $f"
  fi
}

# ---------- 补丁 10：terminal process inspection on openharmony ----------
#
# 症状：一打开 Web 终端（或任何走 PTY 的会话）就报
#   subprocess-local: terminal inspection is unsupported on platform openharmony
#
# 根因（两层）：
#   1) dsh-subprocess-local 的 createProcessInspector() 只认 linux / darwin / win32，
#      openharmony 直接 throw；而本机 process.platform 就是 openharmony。
#   2) 即便放行到 LinuxProcessInspector，它依赖的三样内核设施在本机都不成立：
#      - /proc/<pid>/stat 的 tty_nr 与 tpgid 恒为 0 → foregroundPgid() 永远 undefined，
#        终端因此判定不了「前台是谁」，Ctrl-C / inspectForeground 全部失效；
#      - /proc/<pid>/task/<tid>/syscall 与 /proc/<pid>/mem 不可读 →
#        isStdinWaiting() 永远 false，前端等不到「该敲字了」的信号；
#      - 大量 /proc/<pid>/stat 对本用户进程也 EACCES → snapshot().complete 恒 false，
#        teardown 与 activity 判定整段失效。
#
# 修法：仍然复用 LinuxProcessInspector（/proc 布局、POSIX 进程组、终端设备号一致），
# 但把本机实际拿得到的三样证据接上去，安全边界不放松：
#   - 前台进程组：shell 在等前台作业时停在 `do_rt_sigsuspend`（等 SIGCHLD），
#     回到提示符时停在 `schedule`。只有 shell 确实在等作业，才把「最新加入该会话的
#     进程组」当作前台组；否则一律返回 shell 自己的组，后台作业不会被误认。
#   - 标准输入等待：内核不给我们 syscall，就用 /proc/<pid>/wchan。正在 read(0) 的
#     程序（sh -i / cat / head / grep）表现为 `schedule`，`sleep` 是 `SLEEP`，
#     再叠加「同组 + stdin 指向同一终端设备」两道约束，避免把后台作业判成等输入。
#   - 完整性：只把「本该属于我、却读不到」算作漏读，别人的进程不算。
# 实测（本机 /bin/sh 交互终端）：提示符 idle、后台作业、cat/head/grep 读 tty、
# sleep/忙循环、管道、Ctrl-C 后回归，全部判定正确；单次轮询约 0.5ms。

patch10() {
  log "[10/10] subprocess-local → OpenHarmony 终端进程检查"
  d="$NM/@deepseek-ai/dsh-subprocess-local"
  if [ ! -d "$d" ]; then warn "包不存在，跳过"; return; fi
  f=$(p10_file)
  if [ -z "$f" ]; then warn "找不到 runner-launch-*.js，跳过"; return; fi
  if p10_done; then skip "已适配"; return; fi
  if [ "$MODE" = verify ]; then warn "未应用"; return; fi

  [ -f "$f.orig" ] || cp "$f" "$f.orig"

  if "$NODE_BIN" - "$f" <<'JSEOF'
const fs = require('fs')
const p = process.argv[2]
let s = fs.readFileSync(p, 'utf8')
if (s.includes('__dshOhosForegroundPgid')) { console.log('ALREADY'); process.exit(0) }
const fail = (why) => { console.error('ANCHOR_MISS:' + why); process.exit(3) }

function replaceOnce(text, from, to, name) {
  const n = text.split(from).length - 1
  if (n !== 1) fail(name + '@' + n)
  return text.split(from).join(to)
}

const T = '\t', T2 = '\t\t', T3 = '\t\t\t'

/* ---------- 1) ohos 辅助函数，插在 readLinuxStat 之前 ---------- */
const helpers = [
  '/* [__dshOhosForegroundPgid] HarmonyOS / OpenHarmony 的 /proc 与 Linux 有差异：',
  '   - /proc/<pid>/stat 的 tty_nr 与 tpgid 恒为 0（内核不填这两个字段），',
  '     上游 foregroundPgid() 因此永远拿不到前台进程组；',
  '   - /proc/<pid>/task/<tid>/syscall 与 /proc/<pid>/mem 均不可读，',
  '     上游 isStdinWaiting() 因此永远返回 false；',
  '   - 大量 /proc/<pid>/stat 对本用户进程也返回 EACCES，snapshot().complete 恒为 false。',
  '   这里按「内核实际暴露了什么」重建这三件事，安全边界不变：仍然只对同一会话、',
  '   同一终端设备、且身份（pid + starttime）匹配的进程动手。 */',
  'const OHOS_QUIESCENT = /^[ZXx]$/;',
  '/** 读取 /proc/<pid>/wchan：内核等待点名称；读不到返回 undefined。 */',
  'function readLinuxWchan(internals, pid) {',
  T + 'try {',
  T2 + 'return internals.readFile(`/proc/${pid}/wchan`).trim();',
  T + '} catch (_unreadableWchan) {',
  T2 + 'return void 0;',
  T + '}',
  '}',
  '/** 读取某个描述符指向的终端身份（字符设备号或 /dev/tty 别名）；不是终端返回 undefined。 */',
  'function readLinuxFdDevice(internals, path) {',
  T + 'try {',
  T2 + 'const target = internals.readLink(path);',
  T2 + 'if (target === "/dev/tty") return "tty";',
  T2 + 'const status = internals.stat(path);',
  T2 + 'return status.isCharacterDevice() ? linuxDeviceNumber(status.rdev) : void 0;',
  T + '} catch (_unreadableFd) {',
  T2 + 'return void 0;',
  T + '}',
  '}',
  '/**',
  '* 读取进程的终端身份：stdin 优先，其次 stdout / stderr。',
  '*',
  '* shell 跑前台管道时会临时把 0 号描述符交出去（/proc/<pid>/fd/0 暂时不存在），',
  '* 但 1 / 2 仍指向同一个 pty，因此必须依次探测，才能稳定认出「这是哪个终端」。',
  '*',
  '* @returns 终端身份（设备号或 "tty"）；三个标准流都不是终端时返回 undefined。',
  '*/',
  'function readLinuxTerminalDeviceOf(internals, pid) {',
  T + 'for (const fd of [0, 1, 2]) {',
  T2 + 'const device = readLinuxFdDevice(internals, `/proc/${pid}/fd/${fd}`);',
  T2 + 'if (device !== void 0) return device;',
  T + '}',
  T + 'return void 0;',
  '}',
  '/** 读取进程标准输入指向的终端身份；stdin 不是终端返回 undefined。 */',
  'function readLinuxStdinDevice(internals, pid) {',
  T + 'return readLinuxFdDevice(internals, `/proc/${pid}/fd/0`);',
  '}',
  '/**',
  '* 从同一会话的其他进程组反推前台进程组。',
  '*',
  '* 依据：`sh` / `bash` 等待前台作业时阻塞在 `do_rt_sigsuspend`（等 SIGCHLD），',
  '* 回到提示符时停在 `schedule`。内核既然不填 tpgid，就用这个等待点当证据：',
  '* 只有 shell 明确在等作业结束，才把「最新加入该会话的进程组」认定为前台组；',
  '* 其余情况一律返回 shell 自己的进程组（= 提示符空闲），不把后台作业误判成前台。',
  '*',
  '* @param internals - 注入的文件/进程表边界。',
  '* @param shell - shell 的 stat 记录。',
  '* @returns 前台进程组 id；无法判定时返回 shell 自己的进程组。',
  '*/',
  'function ohosForegroundPgidFromMembers(internals, shell) {',
  T + '/* 先读 shell 的等待点：不是「等作业」就直接返回，省掉整轮 /proc 扫描。 */',
  T + 'const wchan = readLinuxWchan(internals, shell.pid);',
  T + 'if (wchan === void 0 || !/do_rt_sigsuspend/i.test(wchan)) return shell.pgrp;',
  T + 'let entries;',
  T + 'try {',
  T2 + 'entries = internals.readDir("/proc");',
  T + '} catch (_unreadableProcDirectory) {',
  T2 + 'return shell.pgrp;',
  T + '}',
  T + 'let newest;',
  T + 'for (const entry of entries) {',
  T2 + 'if (!/^\\d+$/.test(entry)) continue;',
  T2 + 'const member = readLinuxStat(internals, Number(entry));',
  T2 + 'if (member === void 0 || member.session !== shell.session) continue;',
  T2 + 'if (member.pgrp === shell.pgrp || OHOS_QUIESCENT.test(member.state)) continue;',
  T2 + 'if (newest === void 0 || Number(member.started) > Number(newest.started)) newest = member;',
  T + '}',
  T + '/* 没有任何会话内作业：shell 的等待点不代表前台作业，保守地当作提示符。 */',
  T + 'return newest === void 0 ? shell.pgrp : newest.pgrp;',
  '}',
  '',
].join('\n')
s = replaceOnce(s, 'function readLinuxStat(internals, pid) {', helpers + 'function readLinuxStat(internals, pid) {', 'readLinuxStat')

/* ---------- 2) foregroundPgid ---------- */
s = replaceOnce(s, [
  T + 'foregroundPgid(shellPid) {',
  T2 + 'const tpgid = readLinuxStat(this.internals, shellPid)?.tpgid;',
  T2 + 'return tpgid !== void 0 && tpgid > 0 ? tpgid : void 0;',
  T + '}',
].join('\n'), [
  T + 'foregroundPgid(shellPid) {',
  T2 + 'const shell = readLinuxStat(this.internals, shellPid);',
  T2 + 'if (shell === void 0) return void 0;',
  T2 + '/* Linux 正常路径：内核给了 tpgid。 */',
  T2 + 'if (shell.tpgid > 0) return shell.tpgid;',
  T2 + '/* [__dshOhosForegroundPgid] 本机 tpgid 恒为 0，改由会话成员 + shell 等待点推断。 */',
  T2 + 'return ohosForegroundPgidFromMembers(this.internals, shell);',
  T + '}',
].join('\n'), 'foregroundPgid')

/* ---------- 3) isStdinWaiting 整段替换 ---------- */
const stdinAnchor = [
  T + 'isStdinWaiting(pgid, shellPid) {',
  T2 + 'const tables = linuxSyscallTables(this.arch);',
  T2 + 'if (tables === void 0) return false;',
  T2 + 'const shell = readLinuxStat(this.internals, shellPid);',
  T2 + 'if (shell === void 0) return false;',
  T2 + 'const terminalDevice = readLinuxTerminalDevice(this.internals, shellPid, shell.ttyDevice);',
  T2 + 'if (terminalDevice === void 0) return false;',
  T2 + 'for (const pid of numericEntries(this.internals, "/proc") ?? []) {',
  T3 + 'const process = readLinuxStat(this.internals, pid);',
  T3 + 'if (process?.pgrp !== pgid) continue;',
  T3 + 'for (const tid of numericEntries(this.internals, `/proc/${pid}/task`) ?? []) {',
  T3 + T + 'const syscall = readSyscall(this.internals, pid, tid);',
  T3 + T + 'if (syscall !== void 0 && syscallWaitsOnStdin(this.internals, pid, tid, syscall, tables) && readLinuxTerminalDevice(this.internals, pid, process.ttyDevice, tid) === terminalDevice) return true;',
  T3 + '}',
  T2 + '}',
  T2 + 'return false;',
  T + '}',
].join('\n')
const stdinReplacement = [
  T + 'isStdinWaiting(pgid, shellPid) {',
  T2 + 'const tables = linuxSyscallTables(this.arch);',
  T2 + 'if (tables !== void 0) {',
  T3 + 'const shell = readLinuxStat(this.internals, shellPid);',
  T3 + 'if (shell === void 0) return false;',
  T3 + 'const terminalDevice = readLinuxTerminalDevice(this.internals, shellPid, shell.ttyDevice);',
  T3 + '/* [__dshOhosForegroundPgid] 本机 tty_nr 恒为 0，此处上游会提前 return false，改走 wchan。 */',
  T3 + 'if (terminalDevice !== void 0) {',
  T3 + T + 'for (const pid of numericEntries(this.internals, "/proc") ?? []) {',
  T3 + T2 + 'const process = readLinuxStat(this.internals, pid);',
  T3 + T2 + 'if (process?.pgrp !== pgid) continue;',
  T3 + T2 + 'for (const tid of numericEntries(this.internals, `/proc/${pid}/task`) ?? []) {',
  T3 + T3 + 'const syscall = readSyscall(this.internals, pid, tid);',
  T3 + T3 + 'if (syscall !== void 0 && syscallWaitsOnStdin(this.internals, pid, tid, syscall, tables) && readLinuxTerminalDevice(this.internals, pid, process.ttyDevice, tid) === terminalDevice) return true;',
  T3 + T2 + '}',
  T3 + T + '}',
  T3 + '}',
  T2 + '}',
  T2 + '/* 内核不提供 tpgid / syscall 时，按 wchan + 终端设备判定。 */',
  T2 + 'return this.ohosStdinWaiting(pgid, shellPid);',
  T + '}',
  T + '/**',
  T + '* [__dshOhosForegroundPgid] 用 /proc/<pid>/wchan 代替不可读的 syscall 判定。',
  T + '*',
  T + '* 正在 read(0) 的程序（sh -i、cat、head、grep 等）在 wchan 上表现为',
  T + '* `schedule`；`sleep` 是 `SLEEP`，等子进程的 shell 是 `do_rt_sigsuspend`。',
  T + '* 因此「同组 + 可睡眠 + stdin 指向同一个终端 + 等待点为 schedule」',
  T + '* 就是「这一组正在等该终端输入」，sleep 类后台作业不会被误判。',
  T + '*',
  T + '* @param pgid - 前台进程组。',
  T + '* @param shellPid - 终端 shell 的 pid（用于取终端身份）。',
  T + '* @returns 组内是否有成员阻塞在该终端的标准输入上。',
  T + '*/',
  T + 'ohosStdinWaiting(pgid, shellPid) {',
  T2 + 'const terminalDevice = readLinuxTerminalDeviceOf(this.internals, shellPid);',
  T2 + 'if (terminalDevice === void 0) return false;',
  T2 + '/*',
  T2 + '* 进程组组长通常就是前台程序本身（pid === pgid），先单点判定；',
  T2 + '* 命中就不必扫 /proc（一次全量扫描约 20ms，轮询路径上负担很重）。',
  T2 + '*/',
  T2 + 'if (this.ohosGroupMemberWaits(pgid, pgid, terminalDevice)) return true;',
  T2 + 'for (const pid of numericEntries(this.internals, "/proc") ?? []) {',
  T3 + 'if (pid === pgid) continue;',
  T3 + 'if (this.ohosGroupMemberWaits(pid, pgid, terminalDevice)) return true;',
  T2 + '}',
  T2 + 'return false;',
  T + '}',
  T + '/**',
  T + '* 单个进程是否「正在等待该终端输入」。',
  T + '*',
  T + '* @param pid - 待判定的进程。',
  T + '* @param pgid - 需要匹配的进程组。',
  T + '* @param terminalDevice - shell 的终端身份。',
  T + '* @returns true 表示它是该组里阻塞在终端 stdin 的成员。',
  T + '*/',
  T + 'ohosGroupMemberWaits(pid, pgid, terminalDevice) {',
  T2 + 'const process = readLinuxStat(this.internals, pid);',
  T2 + 'if (process === void 0 || process.pgrp !== pgid) return false;',
  T2 + 'if (OHOS_QUIESCENT.test(process.state)) return false;',
  T2 + 'if (process.state !== "S" && process.state !== "D") return false;',
  T2 + 'if (readLinuxStdinDevice(this.internals, pid) !== terminalDevice) return false;',
  T2 + 'const wchan = readLinuxWchan(this.internals, pid);',
  T2 + 'return wchan !== void 0 && /^schedule$/i.test(wchan);',
  T + '}',
].join('\n')
s = replaceOnce(s, stdinAnchor, stdinReplacement, 'isStdinWaiting')

/* ---------- 4) snapshot ---------- */
s = replaceOnce(s, [
  T2 + 'if (pids === void 0) throw new Error("Cannot inspect processes: /proc directory is unreadable");',
  T2 + 'let complete = true;',
].join('\n'), [
  T2 + 'if (pids === void 0) throw new Error("Cannot inspect processes: /proc directory is unreadable");',
  T2 + '/*',
  T2 + '* [__dshOhosForegroundPgid] 本机把不属于本进程的 /proc 条目整体藏起来',
  T2 + '* （stat / comm / cmdline 全 EACCES，/proc/<pid> 目录本身也可能 EACCES）。',
  T2 + '* 上游把「stat 读不到」直接算作「漏读、结果不完整」（complete = false），',
  T2 + '* 而 complete = false 会让 teardown 与 activity 判定整段失效。',
  T2 + '* 这里只把「本该属于我、却读不到」算作不完整；别人的进程本来就是不相关行。',
  T2 + '*/',
  T2 + 'const selfUid = process.geteuid === void 0 ? void 0 : process.geteuid();',
  T2 + 'let complete = true;',
].join('\n'), 'snapshot-flag')

s = replaceOnce(s, T3 + 'if (stat === void 0) complete = false;',
  T3 + 'if (stat === void 0 && this.ohosForeignProcess(pid, selfUid) !== true) complete = false;',
  'snapshot-body')

s = replaceOnce(s, [
  T2 + '}), complete);',
  T + '}',
  '};',
].join('\n'), [
  T2 + '}), complete);',
  T + '}',
  T + '/**',
  T + '* [__dshOhosForegroundPgid] 判断一个读不到 stat 的 /proc 条目是否属于其他用户。',
  T + '*',
  T + '* @param pid - 读不到 stat 的 pid。',
  T + '* @param selfUid - 本进程 euid；平台没有 geteuid 时为 undefined。',
  T + '* @returns true 表示确定是别人的进程（可安全跳过）；否则 false / undefined。',
  T + '*/',
  T + 'ohosForeignProcess(pid, selfUid) {',
  T2 + 'if (selfUid === void 0) return void 0;',
  T2 + 'try {',
  T3 + 'return this.internals.stat(`/proc/${pid}`).uid !== selfUid;',
  T2 + '} catch (_unreadableProcEntry) {',
  T3 + '/* 目录也不可读：内核把整条记录藏起来了，不是漏读。 */',
  T3 + 'return true;',
  T2 + '}',
  T + '}',
  '',
  '};',
].join('\n'), 'snapshot-close')

/* ---------- 5) createProcessInspector ---------- */
s = replaceOnce(s, T + 'if (platform === "linux") return new LinuxProcessInspector(arch, internals);', [
  T + '/*',
  T + '* [__dshOhosForegroundPgid] openharmony 与 linux 同源（/proc 布局、POSIX 进程组、',
  T + '* 终端设备号一致），差异已经被上面的 ohos 分支适配，因此复用 LinuxProcessInspector。',
  T + '* 上游没有 openharmony 分支，插件加载即抛',
  T + '* 「subprocess-local: terminal inspection is unsupported on platform openharmony」。',
  T + '*/',
  T + 'if (platform === "linux" || platform === "openharmony") return new LinuxProcessInspector(arch, internals);',
].join('\n'), 'createProcessInspector')

fs.writeFileSync(p, s)
console.log('PATCHED')
JSEOF
  then
    [ "$(p10_file)" != "$f" ] && warn "runner-launch 文件名已变，旧备份在 $f.orig"
    ok "已完成 OpenHarmony 终端进程检查适配（备份 runner-launch-*.js.orig；重启 dsh web 生效）"
  else
    warn "锚点未命中（上游可能改了实现），需人工核对 $f"
  fi
}

# ---------- 验证 ----------

verify() {
  log ""
  log "验证:"
  v=$("$BIN" --version 2>&1 </dev/null | tail -1)
  case "$v" in
    0.*|[0-9]*) ok "dsh --version = $v" ;;
    *) warn "dsh --version 输出异常: $v" ;;
  esac

  out=$(cd "$HOME_DIR" && timeout 40 "$BIN" --profile web --help 2>&1 </dev/null | head -5)
  if printf '%s' "$out" | grep -q 'Usage: dsh --profile web'; then
    ok "web profile 可加载"
  else
    printf '  \033[31m✗\033[0m web profile 加载失败\n'
    printf '%s\n' "$out" | sed 's/^/      /'
    ERRORS=$((ERRORS + 1))
  fi

  "$NODE_BIN" -e "
    const path = '$NM';
    for (const m of ['node-pty', 'sharp']) {
      try { require(path + '/' + m); console.log('  \u001b[32m✓\u001b[0m ' + m + ' 可加载') }
      catch (e) { console.log('  \u001b[33m!\u001b[0m ' + m + ' 加载失败: ' + String(e.message).split('\n')[0].slice(0,90)) }
    }
  " 2>/dev/null </dev/null || true

  proto=$(P8_FILE="$NM/@deepseek-ai/dsh-client-resources/lib/client.js" "$NODE_BIN" - <<'JSEOF' 2>/dev/null
const fs = require('node:fs');
const vm = require('node:vm');

const file = process.env.P8_FILE || '';
if (file === '' || !fs.existsSync(file)) {
  console.log('NO_FILE');
  process.exit(0);
}
const patchedSource = fs.readFileSync(file, 'utf8');
if (patchedSource.indexOf('/* [ohos protocol]') < 0) {
  console.log('NOT_PATCHED');
  process.exit(0);
}

/* 复刻 ArkWeb：非特殊 scheme 解析成 opaque path，hostname / host 均为空串。 */
class ArkWebURL {
  constructor(value) {
    const real = new URL(value);
    const opaque = real.protocol === 'dsh-resource:';
    this.protocol = real.protocol;
    this.pathname = opaque ? String(value).slice('dsh-resource:'.length) : real.pathname;
    this.search = real.search;
    this.hostname = opaque ? '' : real.hostname;
    this.host = opaque ? '' : real.host;
  }
}

const context = (extra) => {
  const sandbox = Object.assign({
    URL: ArkWebURL,
    console,
    AbortController,
    AbortSignal,
    setTimeout,
    clearTimeout,
    setInterval,
    clearInterval,
    Promise,
    Symbol,
    Map,
    Set,
    JSON,
    Object,
    Array,
    Error,
    String,
    Number,
    Reflect,
    RegExp,
  }, extra);
  sandbox.globalThis = sandbox;
  vm.createContext(sandbox);
  return sandbox;
};

/* 1) 协议键本身：地址文本 → 协议键。 */
function protocolKey(sourceText) {
  const from = sourceText.indexOf('/* [ohos protocol]');
  const to = sourceText.indexOf('/* [/ohos protocol] */');
  if (from < 0 || to < 0) throw new Error('patched protocolOf not found');
  const sandbox = context({ probe: null });
  vm.runInContext(sourceText.slice(from, to) + '\nprobe = protocolOf;', sandbox);
  return sandbox.probe;
}

const cases = [
  ['dsh-resource://file/session/session-1/a/b.md', 'file'],
  ['dsh-resource://FILE/x', 'file'],
  ['dsh-resource://file:8443/x', 'file'],
  ['dsh-resource://file?x=1', 'file'],
  ['dsh-resource://file', 'file'],
  ['dsh-resource:///x', undefined],
  ['dsh-resource://', undefined],
  ['https://example.com/x', undefined],
  ['dsh-resource:file/x', undefined],
  ['', undefined],
];

const keyOf = protocolKey(patchedSource);
const failures = [];
for (const [input, want] of cases) {
  const got = keyOf(input);
  if (got !== want) failures.push(JSON.stringify(input) + ' -> ' + String(got));
}

/* 2) 真实注册表：加载整份 client-resources，注册一个 file 提供者，
      问它 dsh-resource://file/… 这条记录的状态。修复后应为 loading → live；
      修复前（ArkWeb 语义下）恒为 none —— 也就是「文件资源服务不可用」。 */
const storeFor = (initial) => {
  let value = initial;
  const listeners = new Set();
  return {
    getSnapshot: () => value,
    set: (next) => { value = next; for (const listener of [...listeners]) listener(); },
    subscribe: (listener) => { listeners.add(listener); return () => { listeners.delete(listener); }; },
  };
};

async function registryStatus(sourceText) {
  let factory;
  const sandbox = context({
    window: {
      __ModuleLoader__: {
        load(registration) { factory = registration.factory; },
      },
    },
  });
  vm.runInContext(sourceText, sandbox);
  if (factory === undefined) throw new Error('bundle did not register a factory');

  const mod = factory((specifier) => {
    if (specifier === '@deepseek-ai/dsh-client-store') {
      return { createSnapshotStore: storeFor, defineStore() { throw new Error('defineStore unused'); } };
    }
    throw new Error('unexpected require: ' + specifier);
  });

  let resources;
  let hooks;
  mod.apply({
    effect(callback) {
      const dispose = callback();
      return () => { if (typeof dispose === 'function') dispose(); };
    },
    reflect: { provide(_key, value) { resources = value; return () => {}; } },
    slots: { provideRoot(root) { hooks = root.keyedHooks; } },
  });
  if (resources === undefined || hooks === undefined) throw new Error('apply did not publish resources');

  resources.register({
    protocol: 'file',
    async *open() {
      yield { ok: true, value: { absolutePath: '/tmp/x', version: '1' } };
    },
  });

  const source = hooks.resource('dsh-resource://file/session/session-1/README.md');
  const release = source.subscribe(() => {});
  const first = source.getSnapshot().status;
  await new Promise((resolve) => setTimeout(resolve, 10));
  const settled = source.getSnapshot().status;
  release();
  return first + '->' + settled;
}

(async () => {
  let patched;
  let original = 'n/a';
  try {
    patched = await registryStatus(patchedSource);
  } catch (error) {
    console.log('BAD registry: ' + String(error && error.message ? error.message : error));
    return;
  }
  if (fs.existsSync(file + '.orig')) {
    try {
      original = await registryStatus(fs.readFileSync(file + '.orig', 'utf8'));
    } catch (error) {
      original = 'error';
    }
  }
  if (failures.length > 0) {
    console.log('BAD: ' + failures.join('; ') + ' registry=' + patched + ' orig=' + original);
    return;
  }
  console.log('OK cases=' + String(cases.length) + ' registry=' + patched + ' orig=' + original);
})();
JSEOF
)
  case "$proto" in
    "OK cases=10 registry=loading->live orig=none->none")
      ok "资源协议键 + 注册表自检通过（ArkWeb 空 hostname 下 file 提供者可命中；旧实现为 none）" ;;
    OK*cases=*) ok "资源协议键自检通过（${proto}）" ;;
    NO_FILE) skip "client-resources 未安装，跳过" ;;
    NOT_PATCHED) warn "资源协议键补丁未应用" ;;
    *) warn "资源协议键/注册表自检异常: ${proto:-无输出}" ;;
  esac

  fl=$(FLOCK_NM="$NM" "$NODE_BIN" - <<'JSEOF' 2>/dev/null
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { pathToFileURL } = require('node:url');

const nm = process.env.FLOCK_NM || '';
const flock = pathToFileURL(path.join(nm, '@deepseek-ai/node-addon-system/lib/flock.js')).href;
const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'dsh-flock-'));
const target = path.join(dir, 'session.lock');
const side = target + '.ohos-lock';
const childSrc = 'const fs = require("node:fs");' +
  'import(' + JSON.stringify(flock) + ').then(async (m) => {' +
  '  const fd = fs.openSync(' + JSON.stringify(target) + ', "w");' +
  '  try { await m.tryLockExclusive(fd); console.log("ACQUIRED"); }' +
  '  catch (e) { console.log("REJECTED:" + (e && e.code)); }' +
  '});';
const probe = () => execFileSync(process.execPath, ['-e', childSrc], { encoding: 'utf8' }).trim();

(async () => {
  /* 自检目录用完必删：以前成功/失败都留一个 dsh-flock-XXXXXX，跑 N 次留 N 个。 */
  try {
    const fd = fs.openSync(target, 'w');
    try {
      const { tryLockExclusive } = await import(flock);
      await tryLockExclusive(fd);
      const parts = [fs.existsSync(side) ? 'held=OK' : 'held=NO_SIDECAR', 'foreign=' + probe()];
      fs.closeSync(fd);
      await new Promise((resolve) => setTimeout(resolve, 800));
      parts.push('released=' + (fs.existsSync(side) ? 'STILL_HELD' : 'OK'));
      parts.push('afterRelease=' + probe());
      console.log(parts.join(' '));
    } catch (error) {
      console.log('ERROR:' + (error && error.message ? String(error.message).split('\n')[0] : error));
    }
  } finally {
    try { fs.rmSync(dir, { recursive: true, force: true }); } catch {}
  }
})();
JSEOF
)
  case "$fl" in
    *"held=OK"*"foreign=REJECTED:EAGAIN"*"released=OK"*"afterRelease=ACQUIRED"*)
      ok "flock 跨进程互斥/崩溃回收正常" ;;
    *) warn "flock 兜底自检异常: ${fl:-无输出}" ;;
  esac

  # 补丁 9 验收：家目录下应能发现历史 dsh-spill-* 且无 unsafe 告警。
  # 修复前是 roots 0 / warns N（每条 "skipped unsafe root …"）。
  trust=$(P9_MOD="$NM/@deepseek-ai/dsh-spill-local/lib/index.js" "$NODE_BIN" --input-type=module - <<'JSEOF' 2>&1
import { pathToFileURL } from 'node:url';
const file = process.env.P9_MOD || '';
try {
  const mod = await import(pathToFileURL(file).href);
  if (typeof mod.discoverDefaultRoots !== 'function') {
    console.log('NO_API');
    process.exit(0);
  }
  const warnings = [];
  const roots = await mod.discoverDefaultRoots((message) => warnings.push(message));
  console.log('roots=' + String(roots.length) + ' warns=' + String(warnings.length));
} catch (error) {
  console.log('ERROR:' + String(error && error.message ? error.message : error).split('\n')[0]);
}
JSEOF
)
  case "$trust" in
    roots=0*warns=0) skip "家目录下没有 dsh-spill-* 历史 root（无需 sweep）" ;;
    roots=*warns=0) ok "spill 信任判定生效（${trust}，重启 dsh web 后 sweep 回收空 root）" ;;
    roots=0*warns=*) warn "spill 信任判定仍拒绝全部 root（${trust}）：补丁 9 未生效？" ;;
    *warns=0*) ok "spill 信任判定生效（${trust}）" ;;
    NO_API) skip "spill-local 无 discoverDefaultRoots 导出，跳过" ;;
    *) warn "spill 信任判定自检异常: ${trust:-无输出}" ;;
  esac

  # P2 验收：包装脚本必须能抵消终端注入的 TMPDIR=$HOME。
  if [ -f "$BIN" ] && grep -q 'dsh-ohos-tmpdir' "$BIN" 2>/dev/null; then
    tmp_eff=$(TMPDIR="$HOME_DIR" sh -c 'grep -q dsh-ohos-tmpdir "$1" || exit 1; sed "s#^exec .*#printf %s \"\${TMPDIR:-unset}\"#" "$1" > "$2"; sh "$2"' sh "$BIN" "$CACHE/.tmpdir-probe-$$" 2>/dev/null || true)
    /bin/rm -f "$CACHE/.tmpdir-probe-$$"
    if [ "$tmp_eff" = "$HOME_DIR" ] || [ -z "$tmp_eff" ]; then
      warn "TMPDIR 兜底未生效（探测结果: ${tmp_eff:-无输出}）"
    else
      ok "TMPDIR 兜底生效（终端注入 TMPDIR=\$HOME 时实际用 $tmp_eff）"
    fi
  else
    warn "dsh 包装脚本无 TMPDIR 兜底（补丁 2）"
  fi

  # P10 验收：openharmony 上必须能建出进程检查器，且真实 pty 的前台/等输入判定正确。
  # 修复前 setTerminalInspector 直接抛 unsupported platform openharmony。
  termi=$(P10_LIB="$NM/@deepseek-ai/dsh-subprocess-local/lib" P10_NM="$NM" "$NODE_BIN" --input-type=module - <<'JSEOF' 2>&1
import { readdirSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
const lib = process.env.P10_LIB || '';
const nm = process.env.P10_NM || '';
try {
  const bundle = readdirSync(lib).find((name) => /^runner-launch-.*\.js$/.test(name));
  if (bundle === undefined) { console.log('NO_BUNDLE'); process.exit(0) }
  const mod = await import(pathToFileURL(lib + '/' + bundle).href);
  /* 平台名就是本机的 process.platform（openharmony）。 */
  const inspector = mod.D(process.platform, process.arch);
  const observed = inspector.snapshot();

  let pty;
  try {
    const { createRequire } = await import('node:module');
    pty = createRequire(nm + '/')( 'node-pty');
  } catch (error) {
    console.log('OK no-pty complete=' + String(observed.complete));
    process.exit(0);
  }

  const shell = pty.spawn('/bin/sh', ['-i'], {
    name: 'xterm-256color', cols: 80, rows: 24, cwd: '/', env: { ...process.env, TERM: 'xterm-256color' },
  });
  const drain = () => {};
  shell.onData(drain);
  const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
  const sample = () => {
    const pgid = inspector.foregroundPgid(shell.pid);
    return { pgid, shell: pgid === shell.pid, waiting: pgid === undefined ? undefined : inspector.isStdinWaiting(pgid, shell.pid) };
  };
  const failures = [];
  const expect = (tag, want) => {
    const got = sample();
    if (got.shell !== want.shell || got.waiting !== want.waiting) failures.push(tag + '=' + JSON.stringify(got));
  };

  await wait(600);
  expect('prompt', { shell: true, waiting: true });
  shell.write('/usr/bin/sleep 5 &\r'); await wait(400);
  expect('prompt+bg', { shell: true, waiting: true });
  shell.write('/usr/bin/cat\r'); await wait(700);
  expect('fg-cat', { shell: false, waiting: true });
  shell.write('\x04'); await wait(500);
  shell.write('/usr/bin/sleep 6\r'); await wait(600);
  expect('fg-sleep', { shell: false, waiting: false });
  shell.write('\x03'); await wait(500);
  expect('after-ctrlc', { shell: true, waiting: true });
  try { shell.kill() } catch {}

  if (failures.length > 0) console.log('BAD ' + failures.join('; '));
  else console.log('OK complete=' + String(observed.complete) + ' cases=5');
} catch (error) {
  console.log('ERROR:' + String(error && error.message ? error.message : error).split('\n')[0]);
}
JSEOF
)
  case "$termi" in
    OK*cases=5) ok "终端进程检查可用（${termi}）" ;;
    OK*no-pty*) ok "终端进程检查可用（${termi}；node-pty 不可用，跳过交互校验）" ;;
    NO_BUNDLE) skip "subprocess-local 无 runner-launch-*.js，跳过" ;;
    BAD*) printf '  \033[31m✗\033[0m 终端进程检查判定错误（%s）\n' "${termi#BAD }"; ERRORS=$((ERRORS + 1)) ;;
    ERROR*) warn "终端进程检查自检异常: ${termi#ERROR:}" ;;
    *) warn "终端进程检查自检异常: ${termi:-无输出}" ;;
  esac
}

# ---------- janitor：回收 dsh-* 临时目录 ----------
#
# 为什么需要它：上游只有 dsh-spill-* 有启动期 sweep。另外两类目录没有：
#   - dsh-subprocess-*        每进程一个，只有 process.once("exit") 且目录为空才 rmdir；
#                             一旦落过 stdout 全量日志就永不删除（也没有配置项）。
#   - dsh-workspace-changes-* 每 Session 一个，靠 dispose() 里 rm(recursive)；
#                             dsh web 被 kill / 会话异常时不走 dispose，永久残留。
# 加上本机 TMPDIR 曾被指向家目录（见补丁 9 / 包装脚本的 TMPDIR 兜底），
# 它们都堆在 $HOME 下。这里提供一次性/可重复的兜底清理：
#   - 只匹配精确目录名 ^dsh-(spill|subprocess|workspace-changes|flock)-[A-Za-z0-9]{6}$
#     与固定名 dsh-screen-hls，不匹配前缀变体，符号链接一律不跟随、不删；
#   - 仍被任何活进程占用的目录跳过（扫 /proc/<pid>/fd、/proc/<pid>/cwd、
#     /proc/<pid>/maps，以及 /proc/<pid>/environ 里的 TMPDIR）；
#   - 只动 mtime 早于阈值（默认 24h）的；空目录 rmdir，非空递归删；
#   - 默认只列清单，加 --yes 才删。
# 注意：这不是 dsh 进程内的清理，只是兜底；正常的 spill 到期回收仍由上游
# cleanupPeriodDays 负责（见补丁 9）。

janitor_js() {
  cat <<'JSEOF'
const fs = require('node:fs');
const path = require('node:path');

const dryRun = process.env.JANITOR_DRY === '1';
const emptyOnly = process.env.JANITOR_EMPTY_ONLY === '1';
const ageHours = Number(process.env.JANITOR_AGE_HOURS || '24');
const roots = (process.env.JANITOR_ROOTS || '').split(':').filter(Boolean);
const cutoff = Date.now() - ageHours * 3600 * 1000;
const DIR_RE = /^dsh-(spill|subprocess|workspace-changes|flock)-[A-Za-z0-9]{6}$/;
const FIXED = new Set(['dsh-screen-hls']);

/* 活进程占用：fd / cwd / 映射文件 / 环境里的 TMPDIR 都算。 */
function busyPaths() {
  const busy = new Map();
  let pids = [];
  try {
    pids = fs.readdirSync('/proc').filter((name) => /^\d+$/.test(name));
  } catch {
    return busy;
  }
  for (const pid of pids) {
    const note = (value) => {
      if (typeof value !== 'string' || value === '') return;
      if (!busy.has(value)) busy.set(value, pid);
    };
    for (const sub of ['cwd', 'exe']) {
      try { note(fs.readlinkSync('/proc/' + pid + '/' + sub)); } catch {}
    }
    let fds = [];
    try { fds = fs.readdirSync('/proc/' + pid + '/fd'); } catch {}
    for (const fd of fds) {
      try { note(fs.readlinkSync('/proc/' + pid + '/fd/' + fd)); } catch {}
    }
    try {
      const maps = fs.readFileSync('/proc/' + pid + '/maps', 'utf8');
      for (const line of maps.split('\n')) {
        const at = line.indexOf(' /');
        if (at > 0) note(line.slice(at + 1).trim());
      }
    } catch {}
    try {
      const env = fs.readFileSync('/proc/' + pid + '/environ');
      for (const entry of env.toString('utf8').split('\0')) {
        if (entry.startsWith('TMPDIR=')) note(entry.slice('TMPDIR='.length));
      }
    } catch {}
  }
  return busy;
}

/* 路径本身或它的任一子路径被占用即视为活目录。 */
function isBusy(busy, target) {
  const prefix = target.endsWith('/') ? target : target + '/';
  for (const used of busy.keys()) {
    if (used === target || used.startsWith(prefix)) return busy.get(used);
  }
  return undefined;
}

function countEntries(dir) {
  try { return fs.readdirSync(dir).length; } catch { return -1; }
}

function sizeOf(dir) {
  let total = 0;
  const walk = (p) => {
    let entries = [];
    try { entries = fs.readdirSync(p, { withFileTypes: true }); } catch { return; }
    for (const entry of entries) {
      const child = path.join(p, entry.name);
      if (entry.isDirectory()) walk(child);
      else {
        try { total += fs.lstatSync(child).size; } catch {}
      }
    }
  };
  walk(dir);
  return total;
}

function human(bytes) {
  if (bytes < 1024) return bytes + 'B';
  if (bytes < 1024 * 1024) return (bytes / 1024).toFixed(1) + 'K';
  return (bytes / 1024 / 1024).toFixed(1) + 'M';
}

const busy = busyPaths();
const found = [];
const seen = new Set();
let missing = 0;
let unreadable = 0;

for (const root of roots) {
  let names = [];
  try { names = fs.readdirSync(root); } catch { missing++; continue; }
  for (const name of names) {
    const fixed = FIXED.has(name);
    if (!fixed && !DIR_RE.test(name)) continue;
    const full = path.join(root, name);
    if (seen.has(full)) continue;
    seen.add(full);
    let stats;
    try { stats = fs.lstatSync(full); } catch { unreadable++; continue; }
    if (stats.isSymbolicLink() || !stats.isDirectory()) continue;
    const holder = isBusy(busy, full);
    if (holder !== undefined) continue;
    if (fixed) {
      /* 固定名的 dsh-screen-hls 只在插件不在时才算垃圾；这里只要没被占用就报。 */
      found.push({ path: full, age: (Date.now() - stats.mtimeMs) / 3600000, empty: countEntries(full) === 0, bytes: sizeOf(full), fixed: true });
      continue;
    }
    const age = (Date.now() - stats.mtimeMs) / 3600000;
    if (stats.mtimeMs >= cutoff) continue;
    const empty = countEntries(full) === 0;
    found.push({ path: full, age, empty, bytes: empty ? 0 : sizeOf(full), fixed: false });
  }
}

found.sort((a, b) => b.age - a.age);
/* --empty-only：非空的（spill 文本 / subprocess 全量输出 / 改动对象）一律留着。 */
const removable = found.filter((item) =>
  (item.age >= ageHours || item.fixed) && (!emptyOnly || item.empty));

if (found.length === 0) {
  console.log('NOOP');
} else {
  for (const item of found) {
    const old = item.age >= ageHours || item.fixed;
    const tag = !old ? 'KEEP' : emptyOnly && !item.empty ? 'HOLD' : 'DEL';
    console.log([
      tag,
      String(Math.round(item.age * 10) / 10) + 'h',
      item.empty ? 'empty' : 'data',
      human(item.bytes),
      item.path,
    ].join('\t'));
  }
}

if (dryRun) {
  console.log('DRYRUN ' + String(removable.length) + '/' + String(found.length));
  process.exit(0);
}

let removed = 0;
let failed = 0;
for (const item of removable) {
  try {
    fs.rmSync(item.path, { recursive: true, force: true });
    if (!fs.existsSync(item.path)) removed++;
    else failed++;
  } catch {
    failed++;
  }
}
console.log('DONE removed=' + String(removed) + ' failed=' + String(failed) + ' skippedBusyOrYoung=' + String(found.length - removable.length + missing + unreadable));
JSEOF
}

janitor() {
  age=${DSH_JANITOR_AGE_HOURS:-24}
  case $age in
    ''|*[!0-9]*) die "DSH_JANITOR_AGE_HOURS 必须是整数小时: $age" ;;
  esac
  roots=${DSH_JANITOR_ROOTS:-}
  if [ -z "$roots" ]; then
    roots=$HOME_DIR
    if [ -d /tmp ] && [ "$(cd /tmp 2>/dev/null && pwd -P)" != "$(cd "$HOME_DIR" 2>/dev/null && pwd -P)" ]; then
      roots="$roots:/tmp"
    fi
  fi

  log "回收 dsh-* 临时目录（阈值 ${age}h，扫描: $roots）"
  if [ "$JANITOR_YES" = 1 ]; then
    JANITOR_DRY=0
    if [ "$JANITOR_EMPTY_ONLY" = 1 ]; then
      log "模式: 删除（只删空目录，非空的标记为 HOLD 保留）"
    else
      log "模式: 删除（空目录 rmdir，非空递归删）"
    fi
  else
    JANITOR_DRY=1
    log "模式: 只列清单（加 --yes 才删除）"
  fi
  log ""

  out=$(JANITOR_AGE_HOURS="$age" JANITOR_ROOTS="$roots" JANITOR_DRY="$JANITOR_DRY" JANITOR_EMPTY_ONLY="$JANITOR_EMPTY_ONLY" "$NODE_BIN" -e "$(janitor_js)" 2>&1) || {
    printf '%s\n' "$out" >&2
    die "janitor 执行失败"
  }

  if printf '%s\n' "$out" | grep -qx 'NOOP'; then
    ok "没有发现 dsh-* 临时目录"
    return 0
  fi

  printf '%s\n' "$out" | grep -v -e '^DRYRUN ' -e '^DONE ' | sed 's/\t/  /g' | sed 's/^/  /'
  log ""
  case $(printf '%s\n' "$out" | grep -e '^DRYRUN ' -e '^DONE ' | tail -1) in
    DRYRUN*)
      n=$(printf '%s\n' "$out" | grep '^DRYRUN ' | sed 's/^DRYRUN //')
      extra=""
      [ "$JANITOR_EMPTY_ONLY" = 1 ] && extra=" --empty-only"
      log "可删除 ${n%/*} 个（共 ${n#*/} 个候选）；确认后执行: sh $0 --janitor --yes$extra"
      ;;
    DONE*)
      res=$(printf '%s\n' "$out" | grep '^DONE ' | sed 's/^DONE //')
      ok "清理完成: $res" ;;
  esac
}

# ---------- 主流程 ----------

if [ "$MODE" = verify ]; then
  verify
  exit 0
fi

if [ "$MODE" = janitor ]; then
  janitor
  exit 0
fi

patch1
patch2
patch3
patch4
patch5
patch6
patch7
patch8
patch9
patch10
verify

log ""
if [ "$ERRORS" -gt 0 ]; then
  printf '\033[31m完成，但有 %s 项失败\033[0m\n' "$ERRORS"
  exit 1
elif [ "$WARNINGS" -gt 0 ]; then
  printf '\033[33m完成，%s 条告警（见上）\033[0m\n' "$WARNINGS"
else
  printf '\033[32m全部就绪\033[0m\n'
fi
