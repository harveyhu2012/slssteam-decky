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
# 用法：
#   toggle.sh disable   注释掉 4 行
#   toggle.sh enable    取消注释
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

# ---------- 2) 只处理本项目的 4 个键 ----------
KEY_RE='^(LD_AUDIT|SLSSTEAM_CONFIG_DIR|SLSSTEAM_LOG|LD_PRELOAD)='
COMMENTED_RE='^#(LD_AUDIT|SLSSTEAM_CONFIG_DIR|SLSSTEAM_LOG|LD_PRELOAD)='

tmp="$(mktemp)"
changed=0

while IFS= read -r line || [ -n "$line" ]; do
  if [ "$ACTION" = "disable" ]; then
    if printf '%s' "$line" | grep -qE "$KEY_RE"; then
      printf '#%s\n' "$line" >> "$tmp"
      changed=$((changed + 1))
    else
      printf '%s\n' "$line" >> "$tmp"
    fi
  else
    if printf '%s' "$line" | grep -qE "$COMMENTED_RE"; then
      printf '%s\n' "${line#\#}" >> "$tmp"
      changed=$((changed + 1))
    else
      printf '%s\n' "$line" >> "$tmp"
    fi
  fi
done < "$ENV_FILE"

cat "$tmp" > "$ENV_FILE"
rm -f "$tmp"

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

log ""
log "---- droiddeck-env 全文 ----"
sed 's/^/  /' "$ENV_FILE"
log ""
log "改动需完全退出并重新启动 Steam 会话后生效。"
