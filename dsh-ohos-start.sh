#!/bin/sh
# dsh 易启动脚本（HarmonyOS / OpenHarmony）
#
# 只负责「让 dsh 能起来」，不改 dsh 包内的任何文件 —— 那是 dsh-ohos-patch.sh 的活。
# 它做四件事（全部幂等）：
#   1) 定位 node（DSH_NODE → PATH → ~/.harmonybrew/bin → /usr/bin → /usr/local/bin）；
#   2) 把 pnpm 装进 DSH_PREFIX（插件管理依赖），入口换成自包含包装，
#      不依赖 PATH 里有 node，也不依赖 pnpm 自带的 `#!/usr/bin/env node`；
#   3) 把 $DSH_PREFIX/bin 写进 shell 启动文件，并给 dsh 包装脚本前置 PATH，
#      这样从图形界面 / 精简 PATH 启动的 dsh 也能解析到 pnpm（否则插件面板报
#      spawn pnpm ENOENT「无法获取插件信息」）；
#   4) 以钉住的 node + --expose-internals 拉起 dsh（默认 web），
#      并把被终端注入的 TMPDIR=$HOME 改指 /tmp（否则 dsh 的临时目录全落家目录）；
#
# 前提：dsh 已安装（npm i -g @deepseek-ai/dsh）且已跑过 dsh-ohos-patch.sh。
#
# 用法：
#   ./dsh-ohos-start.sh                 准备环境并启动 dsh web
#   ./dsh-ohos-start.sh --profile tui   准备环境并启动 dsh --profile tui（参数原样透传）
#   ./dsh-ohos-start.sh --setup         只准备环境，不启动
#   ./dsh-ohos-start.sh --check         只报告环境状态，不改任何文件
#   ./dsh-ohos-start.sh --clean         撤销本脚本做的环境改动
#
# 在线（只建议 --check / --setup；启动请落盘后运行，避免 stdin 被管道占住）：
#   curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-start.sh | sh -s -- --setup
#
# 环境变量：
#   DSH_PREFIX    npm 全局前缀，默认 $HOME/.local
#   DSH_NODE      node 可执行文件，默认自动探测
#   PNPM_VERSION  插件管理依赖的 pnpm 版本，默认 10
#   DSH_TMPDIR    临时目录，默认 /tmp（=inherit 表示不干预终端注入的 TMPDIR）

set -e

HOME_DIR=${HOME:-/storage/Users/currentUser}
PREFIX=${DSH_PREFIX:-$HOME_DIR/.local}
PKG="$PREFIX/lib/node_modules/@deepseek-ai/dsh"
BIN="$PREFIX/bin/dsh"
PNPM_BIN="$PREFIX/bin/pnpm"
PNPM_PKG="$PREFIX/lib/node_modules/pnpm"
ENTRY="$PREFIX/bin/dsh-start"
RC_MARK='# dsh 易启动（dsh-ohos-start.sh）'
WRAP_MARK='# dsh-easy-start'

MODE=start
ERRORS=0
WARNINGS=0

# 记录脚本自身真实路径（curl | sh 时没有），用于安装 `dsh-start` 入口。
# 先解开软链：脚本常以 $PREFIX/bin/dsh-start 软链的形式被调用。
SCRIPT_PATH=$0
while [ -L "$SCRIPT_PATH" ]; do
  SCRIPT_LINK=$(readlink "$SCRIPT_PATH")
  case $SCRIPT_LINK in
    /*) SCRIPT_PATH=$SCRIPT_LINK ;;
    *) SCRIPT_PATH=$(dirname "$SCRIPT_PATH")/$SCRIPT_LINK ;;
  esac
done
SELF_SRC=""
case "$SCRIPT_PATH" in
  sh|bash|dash|-sh|-bash|/bin/sh|/usr/bin/sh|/bin/bash|/usr/bin/bash|"") : ;;
  *)
    if [ -f "$SCRIPT_PATH" ]; then
      SELF_SRC=$(cd "$(dirname "$SCRIPT_PATH")" && pwd)/$(basename "$SCRIPT_PATH")
    fi
    ;;
esac

log()  { printf '%s\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
skip() { printf '  \033[90m-\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; WARNINGS=$((WARNINGS + 1)); }
bad()  { printf '  \033[31m✗\033[0m %s\n' "$*"; ERRORS=$((ERRORS + 1)); }
die()  { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }

# curl | sh 时脚本没有自身路径，帮助文本不能靠 sed 读文件，内置一份。
usage() {
  cat <<'EOF'
dsh 易启动脚本（HarmonyOS / OpenHarmony）

准备运行环境（pnpm、PATH）并拉起 dsh。不改 dsh 包内文件。

用法：
  sh dsh-ohos-start.sh                 准备环境并启动 dsh web
  sh dsh-ohos-start.sh --profile tui   准备环境并启动 dsh --profile tui（参数原样透传）
  sh dsh-ohos-start.sh --setup         只准备环境，不启动
  sh dsh-ohos-start.sh --check         只报告环境状态，不改任何文件
  sh dsh-ohos-start.sh --clean         撤销本脚本做的环境改动

在线：
  curl -fsSL https://raw.githubusercontent.com/StormDAmon/dsh-ohos-patch/main/dsh-ohos-start.sh | sh -s -- --setup

参数透传给 dsh 时把 profile 写在最前，例如：
  sh dsh-ohos-start.sh web --no-open --port 3098

环境变量：
  DSH_PREFIX    npm 全局前缀，默认 $HOME/.local
  DSH_NODE      node 可执行文件，默认自动探测
  PNPM_VERSION  插件管理依赖的 pnpm 版本，默认 10
EOF
  exit 0
}

for arg in "$@"; do
  case "$arg" in
    --setup) MODE=setup ;;
    --check) MODE=check ;;
    --clean) MODE=clean ;;
    -h|--help) usage ;;
  esac
done

# ---------- 撤销环境改动 ----------

# 删掉 rc 文件里本脚本追加的「标记行 + 下一行」。
strip_rc_block() {
  rc=$1
  tmp="$rc.easy-$$"
  awk -v mark="$RC_MARK" '
    skip > 0 { skip--; next }
    $0 == mark { skip = 1; next }
    { print }
  ' "$rc" > "$tmp" && mv "$tmp" "$rc"
}

clean() {
  log "撤销易启动环境改动…"

  for rc in "$HOME_DIR/.zshrc" "$HOME_DIR/.bashrc" "$HOME_DIR/.profile"; do
    if [ -f "$rc" ] && grep -qxF "$RC_MARK" "$rc" 2>/dev/null; then
      strip_rc_block "$rc" && ok "$(basename "$rc") 已清理"
    else
      skip "$(basename "$rc") 无本脚本配置"
    fi
  done

  if [ -f "$PNPM_BIN" ] && grep -q 'pnpm 包装脚本' "$PNPM_BIN" 2>/dev/null; then
    /bin/rm -f "$PNPM_BIN" && ok "已移除 pnpm 包装脚本"
  else
    skip "无 pnpm 包装脚本"
  fi

  if [ -f "$BIN" ] && grep -q "^$WRAP_MARK" "$BIN" 2>/dev/null; then
    tmp="$BIN.easy-$$"
    awk -v mark="$WRAP_MARK" '
      skip > 0 { skip--; next }
      index($0, mark) == 1 { skip = 2; next }
      { print }
    ' "$BIN" > "$tmp" && chmod 750 "$tmp" && mv "$tmp" "$BIN" \
      && ok "已移除 dsh 包装脚本的 PATH 前置"
  else
    skip "dsh 包装脚本无 PATH 前置"
  fi

  if [ -L "$ENTRY" ] && [ -n "$SELF_SRC" ] && [ "$(readlink "$ENTRY")" = "$SELF_SRC" ]; then
    /bin/rm -f "$ENTRY" && ok "已移除 dsh-start 入口"
  else
    skip "无本脚本的 dsh-start 入口"
  fi

  log ""
  log "pnpm 包本体保留在 $PNPM_PKG（如不需要可手动删除）。"
  log "dsh 补丁未改动，回滚用 dsh-ohos-patch.sh --unpatch。"
}

if [ "$MODE" = clean ]; then
  clean
  exit 0
fi

# ---------- 定位 node / dsh ----------

NODE_BIN=""
if [ -n "${DSH_NODE:-}" ] && [ -x "$DSH_NODE" ]; then
  NODE_BIN=$DSH_NODE
fi
if [ -z "$NODE_BIN" ]; then
  NODE_BIN=$(command -v node 2>/dev/null || true)
fi
if [ -z "$NODE_BIN" ]; then
  for c in "$HOME_DIR/.harmonybrew/bin/node" /usr/bin/node /usr/local/bin/node; do
    if [ -x "$c" ]; then NODE_BIN=$c; break; fi
  done
fi
[ -n "$NODE_BIN" ] || die "找不到 node（可用 DSH_NODE 指定）"

NPM_BIN=$(dirname "$NODE_BIN")/npm
if [ ! -x "$NPM_BIN" ]; then
  NPM_BIN=$(command -v npm 2>/dev/null || true)
fi

NODE_VER=$("$NODE_BIN" -v 2>/dev/null </dev/null || echo unknown)

DSH_VER=unknown
PLATFORM=unknown
if [ -d "$PKG" ]; then
  DSH_VER=$("$NODE_BIN" -e "process.stdout.write(require('$PKG/package.json').version)" 2>/dev/null </dev/null || echo unknown)
  PLATFORM=$("$NODE_BIN" -e "process.stdout.write(process.platform + '/' + process.arch)" 2>/dev/null </dev/null || echo unknown)
fi

if [ "$MODE" != check ] && [ ! -d "$PKG" ]; then
  die "找不到 dsh 包目录: $PKG（先 npm i -g @deepseek-ai/dsh，或用 DSH_PREFIX 指定前缀）"
fi

log "dsh 易启动（$MODE）"
log "dsh      : $DSH_VER  ($PKG)"
log "node     : $NODE_BIN  ($NODE_VER)"
log "平台      : $PLATFORM"
log ""

# ---------- 状态探测 ----------

# 补丁 1 的 JS 兼容层是否在位（不在位则 dsh 启动会因缺少原生绑定而失败）
patch_ready() {
  f="$PKG/node_modules/node-addon-require-builtin/lib/index.js"
  [ -f "$f" ] && grep -q 'ohos 兼容层' "$f" 2>/dev/null
}

# dsh 入口是否已是补丁包装脚本（--expose-internals）
entry_patched() {
  [ -f "$BIN" ] && grep -q -- '--expose-internals' "$BIN" 2>/dev/null
}

wrapper_path_ready() {
  [ -f "$BIN" ] && {
    grep -q 'dsh-easy-start' "$BIN" 2>/dev/null ||
    grep -qF 'PATH="$BIN_DIR:$PATH"' "$BIN" 2>/dev/null
  }
}

pnpm_ready() {
  [ -d "$PNPM_PKG" ] &&
  [ -f "$PNPM_BIN" ] &&
  grep -q 'pnpm 包装脚本' "$PNPM_BIN" 2>/dev/null
}

# 旧版补丁脚本写的是 "$HOME/.local/bin"，默认前缀下等价，认作已配置。
shell_rc_has_path() {
  grep -qF "$PREFIX/bin" "$1" 2>/dev/null && return 0
  if [ "$PREFIX" = "$HOME_DIR/.local" ]; then
    grep -qF '$HOME/.local/bin' "$1" 2>/dev/null && return 0
  fi
  return 1
}

shell_path_ready() {
  for rc in "$HOME_DIR/.zshrc" "$HOME_DIR/.bashrc"; do
    [ -f "$rc" ] || continue
    shell_rc_has_path "$rc" && return 0
  done
  return 1
}

# ---------- 环境准备步骤 ----------

# 1) pnpm：包本体 + 自包含包装
ensure_pnpm() {
  if pnpm_ready; then
    v=$("$PNPM_BIN" -v 2>/dev/null </dev/null || true)
    skip "pnpm 已就绪${v:+（pnpm $v）}"
    return 0
  fi
  if [ ! -d "$PNPM_PKG" ]; then
    if [ -z "$NPM_BIN" ]; then
      warn "找不到 npm，无法安装 pnpm（插件面板会报 spawn pnpm ENOENT）"
      return 1
    fi
    log "  安装 pnpm@${PNPM_VERSION:-10} …"
    if ! "$NPM_BIN" install -g --prefix "$PREFIX" "pnpm@${PNPM_VERSION:-10}" \
        --no-audit --no-fund >/dev/null 2>&1 </dev/null; then
      warn "安装 pnpm@${PNPM_VERSION:-10} 失败（检查网络/registry）"
      return 1
    fi
  fi
  if [ ! -d "$PNPM_PKG" ]; then
    warn "pnpm 包目录缺失: $PNPM_PKG"
    return 1
  fi

  # npm 装出来的是指向 bin/pnpm.cjs 的软链，其 shebang 是 `#!/usr/bin/env node`：
  # dsh 从图形界面/精简 PATH 启动时既找不到 pnpm 也找不到 node。换成自包含包装。
  mkdir -p "$PREFIX/bin"
  /bin/rm -f "$PNPM_BIN"
  cat > "$PNPM_BIN" <<'SHEOF'
#!/bin/sh
# pnpm 包装脚本（HarmonyOS/OpenHarmony）
# 不依赖 PATH 里有 node，也不依赖 pnpm 自身软链的 `#!/usr/bin/env node`。
set -e
BIN_DIR=$(cd "$(dirname "$0")" && pwd)
PNPM_JS="$BIN_DIR/../lib/node_modules/pnpm/bin/pnpm.cjs"
HOME_DIR=${HOME:-$BIN_DIR/../..}
NODE_BIN="${DSH_NODE:-$(command -v node || true)}"
if [ -z "$NODE_BIN" ]; then
  for c in "$HOME_DIR/.harmonybrew/bin/node" /usr/bin/node /usr/local/bin/node; do
    if [ -x "$c" ]; then NODE_BIN=$c; break; fi
  done
fi
[ -n "$NODE_BIN" ] || { echo "pnpm: 找不到 node" >&2; exit 127; }
exec "$NODE_BIN" "$PNPM_JS" "$@"
SHEOF
  chmod 750 "$PNPM_BIN"

  v=$("$PNPM_BIN" -v 2>/dev/null </dev/null || true)
  if [ -n "$v" ]; then
    ok "pnpm $v（$PNPM_BIN）"
  else
    warn "pnpm 包装已写入但无法执行，需人工核对 $PNPM_BIN"
    return 1
  fi
}

# 2) dsh 包装脚本：把自身目录前置进 PATH（不改包内文件，只动这个包装脚本）
ensure_wrapper_path() {
  if [ ! -f "$BIN" ]; then
    warn "dsh 入口缺失: $BIN（先运行 dsh-ohos-patch.sh）"
    return 1
  fi
  if ! entry_patched; then
    warn "dsh 入口不是补丁包装脚本（先运行 dsh-ohos-patch.sh）"
    return 1
  fi
  if wrapper_path_ready; then
    skip "dsh 包装脚本已前置 PATH"
    return 0
  fi

  tmp="$BIN.easy-$$"
  if awk -v mark="$WRAP_MARK" \
         -v line='PATH="$(cd "$(dirname "$0")" && pwd):$PATH"' '
      !done && /^[[:space:]]*exec[[:space:]]/ {
        print mark "：前置自身目录，让插件管理能解析 pnpm（图形界面/精简 PATH 启动时必需）"
        print line
        print "export PATH"
        done = 1
      }
      { print }
      END { if (!done) exit 3 }
    ' "$BIN" > "$tmp"; then
    chmod 750 "$tmp"
    mv "$tmp" "$BIN"
    ok "已在 dsh 包装脚本前置 PATH"
  else
    /bin/rm -f "$tmp"
    warn "在 dsh 包装脚本里找不到 exec 行，未能前置 PATH"
    return 1
  fi
}

# 3) shell 启动文件：PATH 里能看到 $PREFIX/bin
ensure_shell_path() {
  rc_line="[ -d \"$PREFIX/bin\" ] && export PATH=\"$PREFIX/bin:\$PATH\""
  for rc in "$HOME_DIR/.zshrc" "$HOME_DIR/.bashrc" "$HOME_DIR/.profile"; do
    [ -f "$rc" ] || : > "$rc"
    if shell_rc_has_path "$rc"; then
      skip "$(basename "$rc") 已有 PATH 配置"
      continue
    fi
    printf '\n%s\n%s\n' "$RC_MARK" "$rc_line" >> "$rc"
    ok "$(basename "$rc") 已追加 PATH"
  done
}

# 4) dsh-start 入口：把本脚本软链到 $PREFIX/bin，以后直接 `dsh-start`
ensure_entry() {
  if [ -z "$SELF_SRC" ]; then
    skip "管道运行，跳过 dsh-start 入口"
    return 0
  fi
  mkdir -p "$PREFIX/bin"
  cur=$(readlink "$ENTRY" 2>/dev/null || true)
  if [ "$cur" = "$SELF_SRC" ]; then
    skip "dsh-start 入口已就位"
    return 0
  fi
  if [ -e "$ENTRY" ] && [ ! -L "$ENTRY" ]; then
    warn "$ENTRY 已存在且不是软链，跳过"
    return 1
  fi
  if ln -sf "$SELF_SRC" "$ENTRY"; then
    ok "dsh-start → $SELF_SRC"
  else
    warn "创建 dsh-start 入口失败"
    return 1
  fi
}

# ---------- 只报告状态 ----------

check() {
  log "环境检查:"

  ok "node   $NODE_BIN（$NODE_VER）"

  if [ -d "$PKG" ]; then
    ok "dsh    包 $DSH_VER（$PLATFORM）"
  else
    bad "dsh    找不到包目录 $PKG（先 npm i -g @deepseek-ai/dsh）"
  fi

  if patch_ready; then
    ok "补丁   require-builtin JS 兼容层在位"
  else
    bad "补丁   未应用（先运行 dsh-ohos-patch.sh）"
  fi

  if entry_patched; then
    ok "入口   dsh 包装脚本（--expose-internals）"
  else
    bad "入口   不是补丁包装脚本（先运行 dsh-ohos-patch.sh）"
  fi

  if wrapper_path_ready; then
    ok "PATH   dsh 包装脚本已前置自身目录"
  else
    warn "PATH   dsh 包装脚本未前置自身目录（图形界面启动会解析不到 pnpm）"
  fi

  if pnpm_ready; then
    v=$("$PNPM_BIN" -v 2>/dev/null </dev/null || true)
    case "$v" in
      [0-9]*) ok "pnpm   $v（$PNPM_BIN）" ;;
      *) warn "pnpm   包装存在但无法执行：$PNPM_BIN" ;;
    esac
  else
    warn "pnpm   未就绪（插件面板会报「无法获取插件信息 … spawn pnpm ENOENT」）"
  fi

  if shell_path_ready; then
    ok "shell  PATH 已写入启动文件"
  else
    warn "shell  PATH 未写入 .zshrc/.bashrc（新开终端找不到 dsh/pnpm）"
  fi

  # 终端注入的 TMPDIR=$HOME 会让 dsh 的临时目录全落家目录（见启动段落与补丁 9）。
  case ${TMPDIR:-} in
    ""|"/") ok "TMPDIR 未设置/为根目录，启动时会改用 /tmp" ;;
    "$HOME_DIR"|"$HOME_DIR/")
      warn "TMPDIR=$TMPDIR（终端注入的家目录）：启动时改指 /tmp，dsh-* 临时目录不再落家目录" ;;
    *)
      ok "TMPDIR $TMPDIR" ;;
  esac
  if [ -f "$BIN" ] && grep -q 'dsh-ohos-tmpdir' "$BIN" 2>/dev/null; then
    ok "TMPDIR dsh 包装脚本已带兜底（任何入口启动都生效）"
  else
    warn "TMPDIR dsh 包装脚本无兜底（重跑 dsh-ohos-patch.sh）"
  fi

  if entry_patched; then
    v=$(timeout 20 "$BIN" --version 2>&1 </dev/null | tail -1 || true)
    case "$v" in
      0.*|[0-9]*) ok "启动   dsh --version = $v" ;;
      *) bad "启动   dsh --version 输出异常: ${v:-无输出}" ;;
    esac
  fi

  log ""
  if [ "$ERRORS" -gt 0 ]; then
    printf '\033[31m%d 项异常\033[0m\n' "$ERRORS"
  elif [ "$WARNINGS" -gt 0 ]; then
    printf '\033[33m%d 条告警（见上）\033[0m\n' "$WARNINGS"
  else
    printf '\033[32m环境就绪\033[0m\n'
  fi
}

if [ "$MODE" = check ]; then
  check
  exit 0
fi

# ---------- 主流程：准备 ----------

log "准备运行环境:"
ensure_pnpm || true
ensure_wrapper_path || true
ensure_shell_path
ensure_entry || true
log ""

if [ "$MODE" = setup ]; then
  if [ "$ERRORS" -gt 0 ]; then
    printf '\033[31m环境准备失败（%s 项）\033[0m\n' "$ERRORS"
    exit 1
  elif [ "$WARNINGS" -gt 0 ]; then
    printf '\033[33m环境准备完成，%s 条告警（见上）\033[0m\n' "$WARNINGS"
  else
    printf '\033[32m环境就绪\033[0m\n'
  fi
  exit 0
fi

# ---------- 主流程：启动 ----------

if ! patch_ready; then
  die "补丁未应用（require-builtin 仍是原生实现，dsh 起不来）：先运行 dsh-ohos-patch.sh"
fi

# 默认启动 web；显式参数原样透传（profile 写在最前）。
if [ "$#" -eq 0 ]; then
  set -- web
fi

# 临时目录兜底：hishell 等终端会把 TMPDIR=$HOME 注入子进程，dsh 里所有
# mkdtemp(join(tmpdir(), ...)) 于是全落在 $HOME（本机还会把新建目录归一化成
# 2771 组可写）。dsh-spill / dsh-subprocess / dsh-workspace-changes 三类目录
# 都只取自 os.tmpdir()，没有各自配置项，所以这里是唯一能控制它们位置的开关。
# 优先级：DSH_TMPDIR（显式）> 继承来的 TMPDIR（非 $HOME 且可写）
#         > /tmp > $HOME/.cache/dsh-tmp
# 与 dsh 包装脚本里的同名逻辑保持一致；DSH_TMPDIR=inherit 表示不干预。
if [ "${DSH_TMPDIR:-}" = inherit ]; then
  skip "TMPDIR 保持继承值（DSH_TMPDIR=inherit）"
else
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
  if [ -n "${TMPDIR:-}" ]; then
    export TMPDIR
    ok "临时目录 TMPDIR=$TMPDIR（不再落在家目录）"
  else
    warn "找不到可写的临时目录，TMPDIR 保持原值"
  fi
fi

# 钉住 node 并前置 $PREFIX/bin：整个进程树（含插件管理 spawn 的 pnpm）都解析得到。
PATH="$PREFIX/bin:$PATH"
DSH_NODE="$NODE_BIN"
export PATH DSH_NODE

log "启动: dsh $*"
exec "$NODE_BIN" --expose-internals "$PKG/lib/bin.js" "$@"
