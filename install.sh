#!/bin/bash
# SLSsteam 部署脚本（由 Decky 插件后端以 root 在 proot guest 内调用）
# 作用：确保 steam 是原版 ELF、部署 libsls-shim.so 与 SLSsteam.so、写入 droiddeck-env 注入变量
#       （LD_AUDIT / SLSSTEAM_* / LD_PRELOAD / GLIBC_TUNABLES 静态 TLS 兜底）
#      （LD_AUDIT 指向 libsls-shim.so；LD_PRELOAD 带上 DroidDeck 的 libddnatv-hook.so；
#       2026-12-20 起不再需要 libddcef-soft.so，CEF 保持原生 GPU 参数）、
#      放置 config.yaml 与防 repair 状态文件，并做基本校验。
#
# 所有输出同时写入 install.log，便于没有桌面时离线排查。
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
HOME_DIR="${HOME:-/root}"
STEAM_ROOT="$HOME_DIR/.local/share/Steam"
RT="$STEAM_ROOT/steamrtarm64"
CFG="$HOME_DIR/.config/SLSsteam"
SO_DST="$HOME_DIR/.local/share/SLSsteam/SLSsteam.so"
SO_SRC="${SLSSTEAM_SO:-$HERE/bin/SLSsteam.so}"
SHIM_DST="$HOME_DIR/libsls-shim.so"
SHIM_SRC="${SLS_SHIM_SO:-$HERE/bin/libsls-shim.so}"
OVERRIDE_FILE="$HOME_DIR/.config/slssteam-decky/host-prefix"
INSTALL_LOG="$HERE/install.log"

# 每次运行重建日志，带时间戳，便于判断是否本次执行
: > "$INSTALL_LOG"
printf '===== %s =====\n' "$(date '+%F %T')" >> "$INSTALL_LOG"
printf 'HERE=%s\nHOME=%s\n' "$HERE" "$HOME_DIR" >> "$INSTALL_LOG"

log() {
  printf '%s\n' "$*"
  printf '%s\n' "$*" >> "$INSTALL_LOG"
}
fail() {
  printf 'ERROR: %s\n' "$*" >&2
  printf 'ERROR: %s\n' "$*" >> "$INSTALL_LOG"
  printf '\n----- install.log 位置 -----\n' >&2
  printf '%s\n' "$INSTALL_LOG" >&2
  exit 1
}

# ---------- 1) 定位宿主 linuxfs 前缀 ----------
HOST_PREFIX=""

try_prefix() {
  [ -n "$HOST_PREFIX" ] && return 0
  local got pkg
  got="$(printf '%s' "${1:-}" | sed -n 's#.*\(/data/data/[^/]*/files/linuxfs\).*#\1#p' | head -n1)"
  if [ -z "$got" ]; then
    # DroidDeck guest 的 DDNATV_ROOT 是宿主 /data/user/0/<pkg>/files/linuxfs 形式，
    # 归一化成 /data/data/<pkg>/files/linuxfs（宿主上 /data/data 与 /data/user/0 等价）
    pkg="$(printf '%s' "${1:-}" | sed -n 's#.*/data/user/[0-9][0-9]*/\([^/]*\)/files/linuxfs.*#\1#p' | head -n1)"
    [ -n "$pkg" ] && got="/data/data/$pkg/files/linuxfs"
  fi
  if [ -n "$got" ]; then
    HOST_PREFIX="$got"
  fi
  return 0
}

# 1.1 环境变量（插件后端会注入）
try_prefix "${SLSSTEAM_HOST_PREFIX:-}"
# 1.2 命令行参数
try_prefix "${1:-}"
# 1.3 用户手动指定的覆盖文件
if [ -r "$OVERRIDE_FILE" ]; then
  try_prefix "$(cat "$OVERRIDE_FILE" 2>/dev/null || true)"
fi
# 1.4 DroidDeck guest 环境变量与 proot 相关环境变量
try_prefix "${DDNATV_ROOT:-}"
for v in "${PROOT_TMP_DIR:-}" "${PROOT_LOADER:-}"; do
  try_prefix "$v"
done
# 1.5 遍历进程环境
if [ -z "$HOST_PREFIX" ] && [ -r /proc/self/environ ]; then
  while IFS= read -r line; do
    try_prefix "$line"
    [ -n "$HOST_PREFIX" ] && break
  done < <(tr '\0' '\n' < /proc/self/environ 2>/dev/null || true)
fi
# 1.6 mountinfo
if [ -z "$HOST_PREFIX" ] && [ -r /proc/self/mountinfo ]; then
  try_prefix "$(sed -n 's#.*\(/data/data/[^ ]*/files/linuxfs\).*#\1#p' /proc/self/mountinfo 2>/dev/null | head -n1 || true)"
fi
# 1.7 已知包名兜底（DroidDeck 4 个变体：antutu / ludashi / pubg / standard）
if [ -z "$HOST_PREFIX" ]; then
  for pkg in "${SLSSTEAM_PKG:-}" com.antutu.benchmark.full com.ludashi.benchmark com.tencent.ig com.droiddeck.launcher; do
    [ -n "$pkg" ] || continue
    if [ -d "/data/data/$pkg/files/linuxfs" ] || [ -d "/data/user/0/$pkg/files/linuxfs" ]; then
      HOST_PREFIX="/data/data/$pkg/files/linuxfs"
      break
    fi
  done
fi
if [ -z "$HOST_PREFIX" ]; then
  cat >&2 <<'MSG'
ERROR: 无法自动定位宿主 linuxfs 目录。
请在 DroidDeck 终端执行一次（把 <包名> 换成 DroidDeck 的实际包名）：
  mkdir -p ~/.config/slssteam-decky
  echo /data/data/<包名>/files/linuxfs > ~/.config/slssteam-decky/host-prefix
然后回到本插件重新点击“安装 / 修复”。
MSG
  exit 1
fi
log "HOST_PREFIX=$HOST_PREFIX"

# ---------- 2) 检查 Steam 是否已安装 ----------
[ -f "$RT/steam" ] || fail "未找到 $RT/steam。请先在 DroidDeck 中启动一次 Steam，等待客户端安装完成并退出后重试。"

# ---------- 3) 确保 steam 是原版 ELF（自动从旧版 wrapper 恢复） ----------
# 本方案不包装 steam：steam 必须保持原版 ELF，靠 LD_PRELOAD + argv 改写实现，
# 这样进程名始终是 steam，DroidDeck 的严格 strcmp(name,"steam") 才能通过，
# deck 模式的 A/B/X/Y 与方向键才正常。
#
# 旧版 wrapper 方案会把 steam 改名成 steam.real 并写入 bash 脚本。
# 检测到这种状态时，本脚本自动把 steam.real 换回来，无需用户手动操作。
magic="$(head -c4 "$RT/steam" 2>/dev/null | od -An -tx1 | tr -d ' \n')"

if [ "$magic" != "7f454c46" ]; then
  log "检测到 steam 不是原版 ELF（前 4 字节=$magic），尝试从旧版 wrapper 恢复"

  real_magic="$(head -c4 "$RT/steam.real" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  if [ "$real_magic" = "7f454c46" ]; then
    # 先把 wrapper 挪走留档，再把原版换回来（都用 rename，避免截断正在使用的 inode）
    mv -f "$RT/steam" "$RT/steam.wrapper.bak" 2>/dev/null || rm -f "$RT/steam"
    mv -f "$RT/steam.real" "$RT/steam"
    chmod 755 "$RT/steam"
    log "已恢复原版 ELF：steam.real -> steam（旧 wrapper 留存为 steam.wrapper.bak）"

    magic="$(head -c4 "$RT/steam" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
    if [ "$magic" != "7f454c46" ]; then
      fail "恢复后 steam 仍不是 ELF（前 4 字节=$magic），请检查文件系统"
    fi
  else
    cat >&2 <<'MSG'
ERROR: steam 不是原版 ELF，且 steam.real 也不是 ELF，无法自动恢复。
       本方案要求 steam 保持原版 ELF（不包装）。

处理方式：
  1) 从 DroidDeck 重新拉取一份 Steam 客户端（会重新下载原版 steam）
  2) 然后重新点击「安装 / 修复」
MSG
    fail "无法自动恢复 steam"
  fi
else
  log "steam 是原版 ELF，保持不变（本方案不包装 steam）"
fi

# ---------- 4) 部署 SLSsteam.so ----------
[ -f "$SO_SRC" ] || fail "缺少 SLSsteam.so：$SO_SRC（应放在插件的 bin/ 目录）"
mkdir -p "$(dirname "$SO_DST")"
rm -f "$SO_DST"
cp "$SO_SRC" "$SO_DST"
chmod 755 "$SO_DST"
log "已部署：$SO_DST"

# ---------- 5) 部署 libsls-shim.so + 写入 droiddeck-env ----------
# 2026-12-20 起：LD_AUDIT 指向 libsls-shim.so（webhelper noop，其它进程 dlopen SLSsteam.so），
# 不再需要 libddcef-soft.so（CEF 走原生 GPU 参数，大屏/菜单/屏保不再闪烁）。
[ -f "$SHIM_SRC" ] || fail "缺少 libsls-shim.so：$SHIM_SRC（应放在插件的 bin/ 目录）"

rm -f "$SHIM_DST"
cp "$SHIM_SRC" "$SHIM_DST"
chmod 755 "$SHIM_DST"
log "已部署 libsls-shim.so：$SHIM_DST"

# 清理旧方案（libddcef-soft.so 软件 CEF）遗留的文件：新方案不再需要它
if [ -f "$HOME_DIR/libddcef-soft.so" ]; then
  rm -f "$HOME_DIR/libddcef-soft.so" && log "已清理旧方案的 libddcef-soft.so"
fi
log "已部署：$SHIM_DST"

# droiddeck-env 的真实位置。
#
# DroidDeck 读的是 context.getExternalFilesDir(null) / "droiddeck-env"，即
#   /storage/emulated/0/Android/data/<包名>/files/droiddeck-env
# 在 proot guest 内，该目录通过 /root/Storage 绑定可见（SessionService.kt:1513-1514）。
#
# 注意：不是 /data/data/<包名>/files/droiddeck-env —— 那是 getFilesDir()（内部目录），
# DroidDeck 根本不读。实测写在那里时，DroidDeck 日志连 "extra environment" 都不打印。
PKG="$(printf '%s' "$HOST_PREFIX" | sed -n 's#^/data/data/\([^/]*\)/.*#\1#p')"
[ -n "$PKG" ] || fail "无法从 HOST_PREFIX 解析包名：$HOST_PREFIX"
log "PKG=$PKG"

ENV_FILE=""
ENV_TRY=""
for cand in \
  "/root/Storage/Android/data/$PKG/files/droiddeck-env" \
  "/storage/emulated/0/Android/data/$PKG/files/droiddeck-env"
do
  dir="$(dirname "$cand")"
  [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null || true
  if [ -d "$dir" ] && [ -w "$dir" ]; then
    ENV_FILE="$cand"
    break
  fi
  ENV_TRY="$ENV_TRY
  $cand（目录不存在或不可写）"
done

if [ -z "$ENV_FILE" ]; then
  log "候选路径均不可用：$ENV_TRY"
  fail "找不到可写的 droiddeck-env 位置。DroidDeck 只读 /storage/emulated/0/Android/data/$PKG/files/droiddeck-env（请确认 DroidDeck 已开启共享存储）"
fi
log "ENV_FILE=$ENV_FILE"

# 清理历史写错的位置（内部 files 目录），避免误判
for legacy in "/data/data/$PKG/files/droiddeck-env" "/data/data/$PKG/droiddeck-env"; do
  if [ -f "$legacy" ]; then
    rm -f "$legacy" 2>/dev/null && log "已清理历史错误位置：$legacy"
  fi
done

# 需要写入的 4 行（均为宿主真实路径，DroidDeck 会映射后追加到预加载链）
HOST_HOME="$HOST_PREFIX$HOME_DIR"
# DroidDeck 的 libddnatv-hook.so 负责 guest 路径翻译与 exec 拦截。
# 其 env.c 在检测到用户 LD_PRELOAD 后会跳过自动追加 hook（守卫 `!has_preload`），
# 所以一旦 droiddeck-env 写了 LD_PRELOAD，hook 就会从预加载链里丢失，guest 无法启动。
# 0.7.x 与 0.8.x 都存在同一段守卫，因此这里显式把 hook 一并写进 LD_PRELOAD；
# 仅在文件确实存在时才追加，兼容没有 native hook 的环境。
HOOK_SO="$HOST_PREFIX/usr/lib/libddnatv-hook.so"
L1="LD_AUDIT=$HOST_HOME/libsls-shim.so"
L2="SLSSTEAM_CONFIG_DIR=$HOST_HOME/.config/SLSsteam"
L3="SLSSTEAM_LOG=$HOST_HOME/.SLSsteam.log"

# 读取 droiddeck-env 里已有 LD_PRELOAD（含旧版 toggle 注释掉的 #LD_PRELOAD=），
# 拼成冒号分隔字符串；所有 token 原样保留，只做去重/顺序整理。
collect_preload_tokens() {
  local path="$1" raw="" line val
  if [ -f "$path" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        LD_PRELOAD=*) val="${line#LD_PRELOAD=}" ;;
        '#LD_PRELOAD='*) val="${line#\#LD_PRELOAD=}" ;;
        *) continue ;;
      esac
      [ -n "$val" ] || continue
      if [ -n "$raw" ]; then raw="${raw}:${val}"; else raw="${val}"; fi
    done < "$path"
  fi
  printf '%s' "$raw"
}

# 保留既有 preload token（如 cloud_redirect.so 与未知第三方项），仅确保
# libddnatv-hook.so 存在且排在末尾（cloud_redirect.so 必须在它之前）。
build_preload_with_hook() {
  local raw="$1" hook="$2" out="" tok want_hook=0 hook_seen=0
  local -a parts=()
  if [ -n "$hook" ] && [ -f "$hook" ]; then
    want_hook=1
  fi
  if [ -n "$raw" ]; then
    IFS=':' read -r -a parts <<< "$raw"
  fi
  if [ "${#parts[@]}" -gt 0 ]; then
    for tok in "${parts[@]}"; do
      [ -n "$tok" ] || continue
      if [ -n "$hook" ] && [ "$tok" = "$hook" ]; then
        want_hook=1
        hook_seen=1
      fi
      case ":${out}:" in
        *":${tok}:"*) continue ;;
      esac
      if [ -n "$out" ]; then
        out="${out}:${tok}"
      else
        out="${tok}"
      fi
    done
  fi
  if [ "$want_hook" = "1" ] && [ "$hook_seen" = "0" ]; then
    if [ -n "$out" ]; then
      out="${out}:${hook}"
    else
      out="${hook}"
    fi
  fi
  printf '%s' "$out"
}

EXISTING_PRELOAD="$(collect_preload_tokens "$ENV_FILE")"
PRELOAD_MERGED="$(build_preload_with_hook "$EXISTING_PRELOAD" "$HOOK_SO")"
HOOK_ADDED=0
L4=""
if [ -n "$PRELOAD_MERGED" ]; then
  L4="LD_PRELOAD=$PRELOAD_MERGED"
  if printf '%s' "$PRELOAD_MERGED" | tr ':' '\n' | grep -qxF "$HOOK_SO"; then
    HOOK_ADDED=1
    log "检测到 libddnatv-hook.so，将写入/保留 LD_PRELOAD：$L4"
  else
    log "提示：未找到 $HOOK_SO（可能不是 native userland），保留现有 LD_PRELOAD：$L4"
  fi
fi

# 0.9.0 起 DroidDeck 的 libfakeinput.so 使用更大的 initial-exec TLS；配合 LD_AUDIT 时
# steamwebhelper 会出现 "cannot allocate memory in static TLS block"。
# 通过 GLIBC_TUNABLES 调大可选静态 TLS 余量兜底，同时保留用户已有的其它 tunable。
TLS_TUNABLE_KEY="glibc.rtld.optional_static_tls"
TLS_TUNABLE_VALUE="4096"
TLS_TUNABLE_ENTRY="${TLS_TUNABLE_KEY}=${TLS_TUNABLE_VALUE}"

build_tls_tunables() {
  local raw="$1" out="" tok
  local -a parts=()
  if [ -n "$raw" ]; then
    IFS=':' read -r -a parts <<< "$raw"
  fi
  if [ "${#parts[@]}" -gt 0 ]; then
    for tok in "${parts[@]}"; do
      [ -n "$tok" ] || continue
      case "$tok" in
        "${TLS_TUNABLE_KEY}="*) continue ;;
      esac
      case ":${out}:" in
        *":${tok}:"*) continue ;;
      esac
      if [ -n "$out" ]; then
        out="${out}:${tok}"
      else
        out="${tok}"
      fi
    done
  fi
  if [ -n "$out" ]; then
    printf '%s:%s' "$out" "$TLS_TUNABLE_ENTRY"
  else
    printf '%s' "$TLS_TUNABLE_ENTRY"
  fi
}

collect_tls_tunables() {
  local path="$1" raw="" line val
  if [ -f "$path" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        GLIBC_TUNABLES=*)
          val="${line#GLIBC_TUNABLES=}"
          [ -n "$val" ] || continue
          if [ -n "$raw" ]; then raw="${raw}:${val}"; else raw="${val}"; fi
          ;;
      esac
    done < "$path"
  fi
  printf '%s' "$raw"
}

EXISTING_TUNABLES="$(collect_tls_tunables "$ENV_FILE")"
TUNABLES_MERGED="$(build_tls_tunables "$EXISTING_TUNABLES")"
L5="GLIBC_TUNABLES=$TUNABLES_MERGED"

# 备份一次（仅首次，保留原始状态）
if [ -f "$ENV_FILE" ] && [ ! -f "$ENV_FILE.orig" ]; then
  cp -a "$ENV_FILE" "$ENV_FILE.orig" 2>/dev/null || true
  log "已备份原始 droiddeck-env -> $ENV_FILE.orig"
fi

# 幂等写入：先删掉本项目会写的键，再统一追加，避免重复行
if [ -f "$ENV_FILE" ]; then
  tmp="$(mktemp)"
  grep -v -E '^#?(LD_AUDIT|SLSSTEAM_CONFIG_DIR|SLSSTEAM_LOG|LD_PRELOAD|GLIBC_TUNABLES)=' "$ENV_FILE" > "$tmp" || true
  cat "$tmp" > "$ENV_FILE"
  rm -f "$tmp"
fi
{
  printf '%s\n' "$L1"
  printf '%s\n' "$L2"
  printf '%s\n' "$L3"
  if [ -n "$L4" ]; then
    printf '%s\n' "$L4"
  fi
  printf '%s\n' "$L5"
} >> "$ENV_FILE"
chmod 660 "$ENV_FILE" 2>/dev/null || true
log "已写入 droiddeck-env：$ENV_FILE"
log "  $L1"
log "  $L2"
log "  $L3"
log "  $L4"
log "  $L5"

# 回读校验：必需键缺任何一个都立刻失败，避免又一次"看似成功实则没写对"
missing=""
REQ_KEYS="LD_AUDIT SLSSTEAM_CONFIG_DIR SLSSTEAM_LOG GLIBC_TUNABLES"
if [ "$HOOK_ADDED" = "1" ]; then
  REQ_KEYS="$REQ_KEYS LD_PRELOAD"
fi
for key in $REQ_KEYS; do
  grep -q "^$key=" "$ENV_FILE" 2>/dev/null || missing="$missing $key"
done
if [ -n "$missing" ]; then
  fail "droiddeck-env 写入不完整，缺少：$missing（文件：$ENV_FILE）"
fi
log "校验通过：$REQ_KEYS 均已在 $ENV_FILE"

# ---------- 6) steam.cfg（阻止 bootstrapper 更新） ----------
cat > "$STEAM_ROOT/steam.cfg" <<'EOF'
BootStrapperInhibitAll=enable
BootStrapperForceSelfUpdate=disable
EOF
log "已写入：$STEAM_ROOT/steam.cfg"

# ---------- 7) config.yaml ----------
mkdir -p "$CFG"
if [ -f "$CFG/config.yaml" ] && [ "${SLSSTEAM_FORCE_CONFIG:-0}" != "1" ]; then
  log "保留已有配置：$CFG/config.yaml（如需覆盖请设置 SLSSTEAM_FORCE_CONFIG=1）"
elif [ -f "$HERE/config.yaml" ]; then
  cp "$HERE/config.yaml" "$CFG/config.yaml"
  log "已复制插件内配置：$CFG/config.yaml"
else
  cat > "$CFG/config.yaml" <<'EOF'
# 由 SLSsteam Decky 插件生成的最小配置
DisableFamilyShareLock: yes
Plugins: yes
AdditionalApps:
LogLevels: 0x70
EOF
  log "警告：已写入最小 config.yaml（Plugins 已开启，AdditionalApps 留空由 auto-apps.lua 自动填充）"
fi

# ---------- 7.5) auto-apps.lua：启动时自动维护 AdditionalApps ----------
# 设计：AdditionalApps 必须留空（列表由 auto-apps.lua 在启动时按
#       「已安装 ∩ 未拥有」动态计算，仅改内存、不写盘）。
#       因此这里顺手清掉已有配置里的 AdditionalApps 列表项。
TMP_CFG="$(mktemp)"
awk '
  /^AdditionalApps:/ {
    print "AdditionalApps:"
    inblock = 1
    next
  }
  inblock && /^[[:space:]]*-/ { next }
  inblock && /^[[:space:]]*$/ { inblock = 0; print; next }
  inblock { inblock = 0 }
  { print }
' "$CFG/config.yaml" > "$TMP_CFG"
# 用 cat 写回而不是 mv：避免 proot 下 /tmp 与宿主机目录跨设备的 rename 失败
cat "$TMP_CFG" > "$CFG/config.yaml"
rm -f "$TMP_CFG"
log "已清空 config.yaml 中的 AdditionalApps 列表（改由 auto-apps.lua 自动填充）"

# Plugins 开关是 Lua 插件运行的硬门槛（lua.cpp:560），必须为 yes
# 用临时文件改写而不是 sed -i，避免 Android/busybox 的差异
if grep -q '^Plugins:' "$CFG/config.yaml"; then
  TMP_CFG="$(mktemp)"
  sed 's/^Plugins:.*/Plugins: yes/' "$CFG/config.yaml" > "$TMP_CFG"
  cat "$TMP_CFG" > "$CFG/config.yaml"
  rm -f "$TMP_CFG"
else
  printf 'Plugins: yes\n' >> "$CFG/config.yaml"
fi
log "已开启 Plugins: yes（$CFG/config.yaml）"

if [ -f "$HERE/auto-apps.lua" ]; then
  mkdir -p "$CFG/plugins"
  rm -f "$CFG/plugins/auto-apps.lua"
  cp "$HERE/auto-apps.lua" "$CFG/plugins/auto-apps.lua"
  # SLS 的 Lua::fixPerms 会去掉 group/other 权限，这里直接用 700/600 最省事
  chmod 700 "$CFG/plugins" 2>/dev/null || true
  chmod 600 "$CFG/plugins/auto-apps.lua" 2>/dev/null || true
  log "已部署 auto-apps.lua：$CFG/plugins/auto-apps.lua"
else
  log "提示：插件内缺少 auto-apps.lua，跳过自动维护 AdditionalApps"
fi

# ---------- 8) 防 repair 与通道锁定 ----------
mkdir -p "$STEAM_ROOT/package" "$HOME_DIR/.config/droiddeck"
printf 'repaired\n' > "$STEAM_ROOT/package/droiddeck-unconfirmed"
printf 'stable\n' > "$HOME_DIR/.config/droiddeck/steam-channel"
rm -f "$HOME_DIR/.dd-steam-repair" "$HOME_DIR/.slssteam-disabled"
log "已写入 repaired / stable，并清理触发文件"

# ---------- 9) 校验 ----------
log "---- 校验 ----"
verify_ok=0

# 9.1 steam 必须仍是原版 ELF
sm="$(head -c4 "$RT/steam" | od -An -tx1 | tr -d ' \n')"
if [ "$sm" = "7f454c46" ]; then
  log "[OK] steam 是原版 ELF（未被替换）"
else
  log "[FAIL] steam 前 4 字节=$sm，不是 ELF"
  verify_ok=1
fi

# 9.2 两个 .so 必须存在且是 ELF
for pair in "$SO_DST:SLSsteam.so" "$SHIM_DST:libsls-shim.so"; do
  p="${pair%%:*}"
  n="${pair##*:}"
  if [ -f "$p" ] && [ "$(head -c4 "$p" | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; then
    log "[OK] $n 已部署（$(wc -c < "$p") 字节）"
    if command -v md5sum >/dev/null 2>&1; then
      md5sum "$p" | sed 's/^/     /'
    fi
  else
    log "[FAIL] $n 缺失或不是 ELF：$p"
    verify_ok=1
  fi
done

# 9.2.5 auto-apps.lua 与 Plugins 开关
if [ -f "$CFG/plugins/auto-apps.lua" ]; then
  log "[OK] auto-apps.lua 已部署：$CFG/plugins/auto-apps.lua"
else
  log "[提示] 未部署 auto-apps.lua（不会自动维护 AdditionalApps）"
fi
if grep -q '^Plugins: yes' "$CFG/config.yaml" 2>/dev/null; then
  log "[OK] config.yaml 已开启 Plugins: yes"
else
  log "[FAIL] config.yaml 的 Plugins 不是 yes，Lua 插件不会执行"
  verify_ok=1
fi

# 9.3 droiddeck-env 必须含必需键且无重复
if [ -f "$ENV_FILE" ]; then
  VERIFY_KEYS="LD_AUDIT SLSSTEAM_CONFIG_DIR SLSSTEAM_LOG GLIBC_TUNABLES"
  if [ "$HOOK_ADDED" = "1" ]; then
    VERIFY_KEYS="$VERIFY_KEYS LD_PRELOAD"
  fi
  for k in $VERIFY_KEYS; do
    c="$(grep -c "^$k=" "$ENV_FILE" 2>/dev/null || printf '0')"
    if [ "$c" = "1" ]; then
      log "[OK] droiddeck-env 含 $k（1 行）"
    else
      log "[FAIL] droiddeck-env 中 $k 出现 $c 次（应为 1）"
      verify_ok=1
    fi
  done
  if [ "$HOOK_ADDED" = "1" ]; then
    if grep -q '^LD_PRELOAD=.*libddnatv-hook\.so' "$ENV_FILE" 2>/dev/null; then
      log "[OK] LD_PRELOAD 已包含 libddnatv-hook.so"
    else
      log "[FAIL] LD_PRELOAD 未包含 libddnatv-hook.so（DroidDeck 的 env.c 会丢弃自动追加的 hook）"
      verify_ok=1
    fi
  fi
  if grep -q '^GLIBC_TUNABLES=.*glibc\.rtld\.optional_static_tls=4096' "$ENV_FILE" 2>/dev/null; then
    log "[OK] GLIBC_TUNABLES 已包含 optional_static_tls=4096（DroidDeck 0.9 + LD_AUDIT TLS 兜底）"
  else
    log "[FAIL] GLIBC_TUNABLES 未包含 optional_static_tls=4096"
    verify_ok=1
  fi
  log "---- droiddeck-env 全文 ----"
  sed 's/^/     /' "$ENV_FILE"
else
  log "[FAIL] 找不到 droiddeck-env：$ENV_FILE"
  verify_ok=1
fi

# 9.4 SLSD 调试字符串（release 版应为 0）
if [ -f "$SO_DST" ] && command -v grep >/dev/null 2>&1; then
  log "SLSD 字符串计数（应为 0）：$(grep -ac SLSD "$SO_DST" 2>/dev/null || printf '0')"
fi

log "steam-channel：$(cat "$HOME_DIR/.config/droiddeck/steam-channel" 2>/dev/null || echo '(无)')"
log "droiddeck-unconfirmed：$(head -n1 "$STEAM_ROOT/package/droiddeck-unconfirmed" 2>/dev/null || echo '(无)')"

if [ "$verify_ok" -ne 0 ]; then
  fail "校验未通过，见上方 [FAIL] 行。请勿启动 Steam，先修复再试。"
fi

log ""
log "完成。请完全退出并重新启动 Steam 会话。"
log "启动后可用以下命令验收："
log "  ./droiddeck/verify.sh                      # 若已克隆源码仓库"
log "  ls -l $HOME_DIR/libsls-shim.so $SO_DST     # shim 与 SLSsteam 是否部署"
log "  grep 'Loaded successfully' $HOME_DIR/.SLSsteam.log # SLS 是否注入成功"
