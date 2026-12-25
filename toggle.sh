#!/bin/bash
# SLSsteam 启用/禁用切换（LD_AUDIT shim 方案，2026-12-20 起）
#
# 实现方式：对 droiddeck-env 里本项目的 4 行做「注释 ↔ 取消注释」切换。
# 注意：4 行分别为
#         LD_AUDIT          -> ~/libsls-shim.so（webhelper noop，其它进程 dlopen SLSsteam.so）
#         SLSSTEAM_CONFIG_DIR / SLSSTEAM_LOG / LD_PRELOAD
#       LD_PRELOAD 行通常只有 DroidDeck 自带的 libddnatv-hook.so
#       （install.sh 会显式写入，防止 hook 被 env.c 丢弃），
#       本脚本只按整行注释/取消注释，不会改动该行的值。
# 禁用后 Steam 以完全原始状态启动（无 LD_AUDIT shim、无 SLS 注入、CEF 不受影响），
# 便于对比问题是否由本方案引入。
#
# 启用时还会确保 droiddeck-env 含 GLIBC_TUNABLES=glibc.rtld.optional_static_tls=4096
# （DroidDeck 0.9 的 libfakeinput.so 静态 TLS 变大，配合 LD_AUDIT 时需要更大余量）；
# 禁用时不改动这行（它本身无害），卸载脚本才会移除本插件加入的该项。
#
# 用法：
#   toggle.sh disable   注释掉 4 行
#   toggle.sh enable    取消注释并确保 TLS tunable 存在
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
HOME_DIR="${HOME:-/root}"
OVERRIDE_FILE="$HOME_DIR/.config/slssteam-decky/host-prefix"
ACTION="${1:-}"

log() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[ "$ACTION" = "enable" ] || [ "$ACTION" = "disable" ] || die "用法：$0 <enable|disable>"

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
  [ -n "$got" ] && HOST_PREFIX="$got"
  return 0
}

try_prefix "${SLSSTEAM_HOST_PREFIX:-}"
try_prefix "${2:-}"
if [ -r "$OVERRIDE_FILE" ]; then
  try_prefix "$(cat "$OVERRIDE_FILE" 2>/dev/null || true)"
fi
try_prefix "${DDNATV_ROOT:-}"
for v in "${PROOT_TMP_DIR:-}" "${PROOT_LOADER:-}"; do
  try_prefix "$v"
done
if [ -z "$HOST_PREFIX" ] && [ -r /proc/self/environ ]; then
  while IFS= read -r line; do
    try_prefix "$line"
    [ -n "$HOST_PREFIX" ] && break
  done < <(tr '\0' '\n' < /proc/self/environ 2>/dev/null || true)
fi
if [ -z "$HOST_PREFIX" ]; then
  for pkg in "${SLSSTEAM_PKG:-}" com.antutu.benchmark.full com.ludashi.benchmark com.tencent.ig com.droiddeck.launcher; do
    [ -n "$pkg" ] || continue
    if [ -d "/data/data/$pkg/files/linuxfs" ] || [ -d "/data/user/0/$pkg/files/linuxfs" ]; then
      HOST_PREFIX="/data/data/$pkg/files/linuxfs"
      break
    fi
  done
fi
[ -n "$HOST_PREFIX" ] || die "无法定位宿主 linuxfs 目录"

# 与 install.sh 保持一致：DroidDeck 读的是 getExternalFilesDir(null)/droiddeck-env，
# 即 /storage/emulated/0/Android/data/<pkg>/files/droiddeck-env（guest 内 = /root/Storage 下）。
PKG="$(printf '%s' "$HOST_PREFIX" | sed -n 's#^/data/data/\([^/]*\)/.*#\1#p')"
ENV_FILE=""
for cand in \
  "/root/Storage/Android/data/$PKG/files/droiddeck-env" \
  "/storage/emulated/0/Android/data/$PKG/files/droiddeck-env" \
  "/data/data/$PKG/files/droiddeck-env"
do
  if [ -f "$cand" ]; then
    ENV_FILE="$cand"
    break
  fi
done
[ -n "$ENV_FILE" ] && [ -f "$ENV_FILE" ] || die "找不到 droiddeck-env（请先点「安装 / 修复」）"

# ---------- 2) 只处理本项目的键（保留 LD_PRELOAD 里的其它库） ----------
HOOK_SO="$HOST_PREFIX/usr/lib/libddnatv-hook.so"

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

PRELOAD_RAW=""
PRELOAD_CHANGED=0
if [ "$ACTION" = "enable" ]; then
  PRELOAD_RAW="$(collect_preload_tokens "$ENV_FILE")"
fi

tmp="$(mktemp)"
changed=0

while IFS= read -r line || [ -n "$line" ]; do
  if [ "$ACTION" = "disable" ]; then
    # 只注释 SLS 自己的 3 个键；LD_PRELOAD 可能含 cloud_redirect.so / 第三方项，
    # 整行注释会误伤它们（hook 本身也是 DroidDeck 需要的），因此保持原样。
    if printf '%s' "$line" | grep -qE '^(LD_AUDIT|SLSSTEAM_CONFIG_DIR|SLSSTEAM_LOG)='; then
      printf '#%s\n' "$line" >> "$tmp"
      changed=$((changed + 1))
    else
      printf '%s\n' "$line" >> "$tmp"
    fi
  else
    if printf '%s' "$line" | grep -qE '^#(LD_AUDIT|SLSSTEAM_CONFIG_DIR|SLSSTEAM_LOG)='; then
      printf '%s\n' "${line#\#}" >> "$tmp"
      changed=$((changed + 1))
    elif printf '%s' "$line" | grep -qE '^(LD_AUDIT|SLSSTEAM_CONFIG_DIR|SLSSTEAM_LOG)='; then
      printf '%s\n' "$line" >> "$tmp"
    elif printf '%s' "$line" | grep -qE '^#?LD_PRELOAD='; then
      : # 旧行先跳过，下面统一写回合并后的 LD_PRELOAD
    else
      printf '%s\n' "$line" >> "$tmp"
    fi
  fi
done < "$ENV_FILE"

if [ "$ACTION" = "enable" ]; then
  PRELOAD_MERGED="$(build_preload_with_hook "$PRELOAD_RAW" "$HOOK_SO")"
  if [ -n "$PRELOAD_MERGED" ]; then
    printf 'LD_PRELOAD=%s\n' "$PRELOAD_MERGED" >> "$tmp"
  fi
  if [ "$PRELOAD_MERGED" != "$PRELOAD_RAW" ]; then
    PRELOAD_CHANGED=1
  fi
fi

cat "$tmp" > "$ENV_FILE"
rm -f "$tmp"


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

# ---------- 2.5) 启用时确保 GLIBC_TUNABLES 兜底 ----------
TLS_CHANGED=0
if [ "$ACTION" = "enable" ]; then
  EXISTING_TUNABLES="$(collect_tls_tunables "$ENV_FILE")"
  WANT_TUNABLES="$(build_tls_tunables "$EXISTING_TUNABLES")"
  tmp_t="$(mktemp)"
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      GLIBC_TUNABLES=*) ;;
      *) printf '%s\n' "$line" >> "$tmp_t" ;;
    esac
  done < "$ENV_FILE"
  printf 'GLIBC_TUNABLES=%s\n' "$WANT_TUNABLES" >> "$tmp_t"
  if ! cmp -s "$tmp_t" "$ENV_FILE" 2>/dev/null; then
    cat "$tmp_t" > "$ENV_FILE"
    TLS_CHANGED=1
  fi
  rm -f "$tmp_t"
fi

# ---------- 3) 报告 ----------
if [ "$changed" -eq 0 ]; then
  if [ "$ACTION" = "disable" ]; then
    log "无需改动：4 个键当前已是禁用（注释）状态"
  else
    log "无需改动：4 个键当前已是启用状态"
    log "提示：若完全没找到这些键，请先点「安装 / 修复」"
  fi
else
  if [ "$ACTION" = "disable" ]; then
    log "已禁用：注释了 $changed 行"
  else
    log "已启用：取消注释了 $changed 行"
  fi
fi

if [ "$TLS_CHANGED" = "1" ]; then
  log "已更新 GLIBC_TUNABLES：${TLS_TUNABLE_ENTRY}"
fi
if [ "$PRELOAD_CHANGED" = "1" ]; then
  log "已更新 LD_PRELOAD（保留其它库，确保 libddnatv-hook.so 存在）：${PRELOAD_MERGED}"
fi

log ""
log "---- droiddeck-env 全文 ----"
sed 's/^/  /' "$ENV_FILE"
log ""
log "改动需完全退出并重新启动 Steam 会话后生效。"
