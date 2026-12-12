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
#
# 在线：
#   curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh | sh -s -- --check
#
# 环境变量：
#   DSH_PREFIX   npm 全局前缀，默认 $HOME/.local
#   DSH_NODE     node 可执行文件，默认自动探测
#   DSH_PATCH_CACHE  下载缓存目录，默认 $HOME/.cache/dsh-ohos-patch

set -e

RAW_URL=https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-patch.sh

HOME_DIR=${HOME:-/storage/Users/currentUser}
PREFIX=${DSH_PREFIX:-$HOME_DIR/.local}
PKG="$PREFIX/lib/node_modules/@deepseek-ai/dsh"
NM="$PKG/node_modules"
CACHE=${DSH_PATCH_CACHE:-$HOME_DIR/.cache/dsh-ohos-patch}
BIN="$PREFIX/bin/dsh"

MODE=apply

# curl | sh 时脚本没有自身路径，帮助文本不能靠 sed 读文件，内置一份。
usage() {
  cat <<'EOF'
dsh HarmonyOS / OpenHarmony 补丁脚本

用法：
  sh dsh-ohos-patch.sh             打补丁（已打的跳过）
  sh dsh-ohos-patch.sh --check     只报告状态，不改任何文件
  sh dsh-ohos-patch.sh --verify    只跑验证，不写文件
  sh dsh-ohos-patch.sh --unpatch   按 .orig 备份回滚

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
EOF
  exit 0
}

for arg in "$@"; do
  case "$arg" in
    --check) MODE=check ;;
    --verify) MODE=verify ;;
    --unpatch) MODE=unpatch ;;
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
  log "[1/8] node-addon-require-builtin → 纯 JS 兼容层"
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
  log "[2/8] dsh 入口 → 包装脚本（--expose-internals）"
  if p2_done; then skip "已是包装脚本"; return; fi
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

  cat > "$BIN" <<'SHEOF'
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
exec "$NODE_BIN" --expose-internals "$DSH_JS" "$@"
SHEOF
  chmod 750 "$BIN"
  ok "已安装包装脚本"
}

# ---------- 补丁 3：node-pty ohos 预编译 ----------

patch3() {
  log "[3/8] node-pty → 补 openharmony-arm64 预编译"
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
  log "[4/8] sharp → @ohos-ports 端口包"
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
  log "[5/8] dsh-credentials-local → 权限归一化豁免"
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
  log "[6/8] node-addon-system flock → 纯 JS 兜底"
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
  log "[7/8] session-persistence → link 发布退化为 rename"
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
  log "[8/8] client-resources → 资源协议键改纯字符串解析"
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
})();
JSEOF
)
  case "$fl" in
    *"held=OK"*"foreign=REJECTED:EAGAIN"*"released=OK"*"afterRelease=ACQUIRED"*)
      ok "flock 跨进程互斥/崩溃回收正常" ;;
    *) warn "flock 兜底自检异常: ${fl:-无输出}" ;;
  esac
}

# ---------- 主流程 ----------

if [ "$MODE" = verify ]; then
  verify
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
