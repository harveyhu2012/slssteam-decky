#!/bin/bash
# SLSsteam 回滚脚本（LD_AUDIT shim 方案，2026-12-20 起）
#
# 本方案不包装 steam，因此卸载时：
#   - 不动 steamrtarm64/steam（它一直是原版 ELF）
#   - 从 droiddeck-env 里摘掉本项目的 4 行，并移除本插件加入的 optional_static_tls（保留其它 GLIBC_TUNABLES 项）
#   - 删除 libsls-shim.so / SLSsteam.so（以及旧方案的 libddcef-soft.so）与相关状态文件
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
HOME_DIR="${HOME:-/root}"
STEAM_ROOT="$HOME_DIR/.local/share/Steam"
RT="$STEAM_ROOT/steamrtarm64"
CFG="$HOME_DIR/.config/SLSsteam"
OVERRIDE_FILE="$HOME_DIR/.config/slssteam-decky/host-prefix"

log() { printf '%s\n' "$*"; }

# ---------- 1) 定位宿主 linuxfs 前缀（与 install.sh 同逻辑，精简版） ----------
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
try_prefix "${1:-}"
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

# ---------- 2) 从 droiddeck-env 摘掉本项目写入的 4 行 ----------
if [ -n "$HOST_PREFIX" ]; then
  # 与 install.sh 保持一致：DroidDeck 读的是 getExternalFilesDir(null)/droiddeck-env，
  # 即 /storage/emulated/0/Android/data/<pkg>/files/droiddeck-env（guest 内 = /root/Storage 下）。
  PKG="$(printf '%s' "$HOST_PREFIX" | sed -n 's#^/data/data/\([^/]*\)/.*#\1#p')"
  ENV_FILE=""
  for cand in \
    "/root/Storage/Android/data/$PKG/files/droiddeck-env" \
    "/storage/emulated/0/Android/data/$PKG/files/droiddeck-env"
  do
    if [ -f "$cand" ]; then
      ENV_FILE="$cand"
      break
    fi
  done
  # 兜底：内部 files 目录（历史错误位置，可能仍残留）
  if [ -z "$ENV_FILE" ] && [ -f "/data/data/$PKG/files/droiddeck-env" ]; then
    ENV_FILE="/data/data/$PKG/files/droiddeck-env"
  fi
  if [ -n "$ENV_FILE" ] && [ -f "$ENV_FILE" ]; then
    # 先收集所有 LD_PRELOAD token（含旧版 toggle 注释掉的 #LD_PRELOAD=），
    # 移除 libddnatv-hook.so 后若还有其它库（如 cloud_redirect.so），必须保留 hook，
    # 否则 DroidDeck 的 env.c 看到用户 LD_PRELOAD 存在就不再自动补 hook。
    PRELOAD_RAW=""
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        LD_PRELOAD=*) val="${line#LD_PRELOAD=}" ;;
        '#LD_PRELOAD='*) val="${line#\#LD_PRELOAD=}" ;;
        *) continue ;;
      esac
      [ -n "$val" ] || continue
      if [ -n "$PRELOAD_RAW" ]; then PRELOAD_RAW="${PRELOAD_RAW}:${val}"; else PRELOAD_RAW="${val}"; fi
    done < "$ENV_FILE"
    OUT_PRELOAD=""
    HOOK_TOKEN=""
    HAS_OTHER=0
    parts=()
    if [ -n "$PRELOAD_RAW" ]; then
      IFS=':' read -r -a parts <<< "$PRELOAD_RAW"
    fi
    if [ "${#parts[@]}" -gt 0 ]; then
      for tok in "${parts[@]}"; do
        [ -n "$tok" ] || continue
        case "$tok" in
          */libddnatv-hook.so|libddnatv-hook.so)
            [ -n "$HOOK_TOKEN" ] || HOOK_TOKEN="$tok"
            continue
            ;;
        esac
        case ":${OUT_PRELOAD}:" in
          *":${tok}:"*) continue ;;
        esac
        HAS_OTHER=1
        if [ -n "$OUT_PRELOAD" ]; then OUT_PRELOAD="${OUT_PRELOAD}:${tok}"; else OUT_PRELOAD="${tok}"; fi
      done
    fi
    FINAL_PRELOAD=""
    if [ "$HAS_OTHER" = "1" ]; then
      [ -n "$HOOK_TOKEN" ] || HOOK_TOKEN="$HOST_PREFIX/usr/lib/libddnatv-hook.so"
      FINAL_PRELOAD="${OUT_PRELOAD}:${HOOK_TOKEN}"
    fi
    tmp="$(mktemp)"
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        LD_AUDIT=*|SLSSTEAM_CONFIG_DIR=*|SLSSTEAM_LOG=*|'#LD_AUDIT='*|'#SLSSTEAM_CONFIG_DIR='*|'#SLSSTEAM_LOG='*)
          continue
          ;;
        LD_PRELOAD=*|'#LD_PRELOAD='*)
          continue
          ;;
        GLIBC_TUNABLES=*)
          val="${line#GLIBC_TUNABLES=}"
          out=""
          parts=()
          if [ -n "$val" ]; then
            IFS=':' read -r -a parts <<< "$val"
          fi
          if [ "${#parts[@]}" -gt 0 ]; then
            for tok in "${parts[@]}"; do
              [ -n "$tok" ] || continue
              case "$tok" in
                glibc.rtld.optional_static_tls=*) continue ;;
              esac
              if [ -n "$out" ]; then out="${out}:${tok}"; else out="${tok}"; fi
            done
          fi
          if [ -n "$out" ]; then
            printf 'GLIBC_TUNABLES=%s\n' "$out" >> "$tmp"
          fi
          ;;
        *)
          printf '%s\n' "$line" >> "$tmp"
          ;;
      esac
    done < "$ENV_FILE"
    if [ -n "$FINAL_PRELOAD" ]; then
      printf 'LD_PRELOAD=%s\n' "$FINAL_PRELOAD" >> "$tmp"
    fi
    cat "$tmp" > "$ENV_FILE"
    rm -f "$tmp"
    log "已从 droiddeck-env 摘除注入项：$ENV_FILE"
    if [ -s "$ENV_FILE" ]; then
      log "---- 剩余内容 ----"
      sed 's/^/     /' "$ENV_FILE"
    else
      log "droiddeck-env 已空（无其他变量）"
    fi
  else
    log "未找到 droiddeck-env（外部私有目录与内部 files 均不存在）"
  fi
else
  log "警告：无法定位宿主 linuxfs，跳过 droiddeck-env 清理"
  log "       请手动删除 droiddeck-env 中以 LD_AUDIT / SLSSTEAM_ / LD_PRELOAD 开头的行，以及 GLIBC_TUNABLES 里的 glibc.rtld.optional_static_tls 项"
fi

# ---------- 3) 删除注入库与日志 ----------
rm -f "$HOME_DIR/.local/share/SLSsteam/SLSsteam.so"
rm -f "$HOME_DIR/libsls-shim.so"
rm -f "$HOME_DIR/libddcef-soft.so"
rm -f "$HOME_DIR/.SLSsteam.log"
rm -f "$HOME_DIR/ddcef-soft.log"
log "已删除 SLSsteam.so、libsls-shim.so（及旧 libddcef-soft.so）与两份日志"

# ---------- 4) steam 不需要还原，仅做状态检查 ----------
if [ -f "$RT/steam" ]; then
  sm="$(head -c4 "$RT/steam" 2>/dev/null | od -An -tx1 | tr -d ' \n')"
  if [ "$sm" = "7f454c46" ]; then
    log "steam 是原版 ELF，无需还原"
  else
    log "警告：steam 不是 ELF（前 4 字节=$sm），可能是旧版 wrapper 残留"
    if [ -x "$RT/steam.real" ] && [ "$(head -c4 "$RT/steam.real" 2>/dev/null | od -An -tx1 | tr -d ' \n')" = "7f454c46" ]; then
      mv -f "$RT/steam.real" "$RT/steam"
      chmod 755 "$RT/steam"
      log "已从 steam.real 恢复原版 steam（清理历史 wrapper 残留）"
    else
      log "无可用 steam.real 备份，请从 DroidDeck 重新拉取 Steam 客户端"
    fi
  fi
fi

# ---------- 5) 清理 DroidDeck 状态标记 ----------
rm -f "$STEAM_ROOT/steam.cfg"
rm -f "$STEAM_ROOT/package/droiddeck-unconfirmed"
rm -f "$HOME_DIR/.config/droiddeck/steam-channel"
rm -f "$HOME_DIR/.dd-steam-repair" "$HOME_DIR/.slssteam-disabled"
log "已清理 steam.cfg / repaired / steam-channel / 触发文件"

# ---------- 6) 清理 auto-apps.lua 插件 ----------
if [ -f "$CFG/plugins/auto-apps.lua" ]; then
  rm -f "$CFG/plugins/auto-apps.lua"
  rmdir "$CFG/plugins" 2>/dev/null || true
  log "已删除 auto-apps.lua 插件（$CFG/plugins）"
fi

# ---------- 7) 保留用户配置 ----------
if [ -f "$CFG/config.yaml" ]; then
  log "配置已保留：$CFG/config.yaml"
  log "  如需彻底清理：rm -rf $CFG"
fi

log ""
log "卸载完成。请完全退出并重新启动 Steam 会话。"
log "注意：本次卸载不会删除 $HOME_DIR/.local/share/Steam 下的游戏文件。"
