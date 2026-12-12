"""SLSsteam Decky 插件后端。

运行在 DroidDeck 的 proot guest 内（Decky Loader 以 root 启动），
通过调用插件目录下的 install.sh / uninstall.sh 完成部署与回滚，
toggle.sh 负责启用/禁用注入。
"""

import asyncio
import os
import subprocess

import decky

HOME = os.path.expanduser("~")
HERE = os.path.dirname(os.path.abspath(__file__))
STEAM_ROOT = os.path.join(HOME, ".local/share/Steam")
RT_DIR = os.path.join(STEAM_ROOT, "steamrtarm64")
SO_DST = os.path.join(HOME, ".local/share/SLSsteam/SLSsteam.so")
LOG_PATH = os.path.join(HOME, ".SLSsteam.log")
UNCONFIRMED = os.path.join(STEAM_ROOT, "package/droiddeck-unconfirmed")
CHANNEL = os.path.join(HOME, ".config/droiddeck/steam-channel")
HOST_PREFIX_FILE = os.path.join(HOME, ".config/slssteam-decky/host-prefix")


def _host_prefix_override() -> str:
    """读取用户手动指定的宿主 linuxfs 前缀（自动探测失败时使用）。"""
    try:
        with open(HOST_PREFIX_FILE, "r", encoding="utf-8") as handle:
            return handle.read().strip()
    except Exception:  # noqa: BLE001
        return ""


def _tail(path: str, limit: int = 8000) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            return handle.read()[-limit:]
    except Exception:  # noqa: BLE001
        return ""


def _host_prefix() -> str:
    """定位宿主 linuxfs 前缀。

    这段会 os.path.isdir 遍历 /data/data/<pkg>/...，在受限环境里可能被
    SELinux 拒绝。整体用 try 包裹并逐一兜底，绝不能让 status() 抛异常，
    否则前端会拿到空对象、所有字段显示为 N、按钮变灰。
    """
    try:
        override = _host_prefix_override()
        if override:
            return override
    except Exception:  # noqa: BLE001
        pass

    for pkg in ("com.antutu.benchmark.full", "com.droiddeck.launcher"):
        candidate = "/data/data/%s/files/linuxfs" % pkg
        try:
            if os.path.isdir(candidate):
                return candidate
        except Exception:  # noqa: BLE001
            continue
    return ""


def _pkg_name() -> str:
    """从 HOST_PREFIX（/data/data/<pkg>/files/linuxfs）里取出包名。"""
    try:
        prefix = _host_prefix()
        if not prefix.startswith("/data/data/"):
            return ""
        rest = prefix[len("/data/data/"):]
        return rest.split("/", 1)[0]
    except Exception:  # noqa: BLE001
        return ""


def _env_candidates() -> list:
    """droiddeck-env 的候选路径，按优先级排列。

    DroidDeck 读的是 getExternalFilesDir(null)/droiddeck-env，即
    /storage/emulated/0/Android/data/<pkg>/files/droiddeck-env。
    guest 内该目录通过 /root/Storage 绑定可见。
    最后附加内部 files 目录作为历史残留兜底（该位置 DroidDeck 不读）。
    """
    try:
        pkg = _pkg_name()
        if not pkg:
            return []
        return [
            "/root/Storage/Android/data/%s/files/droiddeck-env" % pkg,
            "/storage/emulated/0/Android/data/%s/files/droiddeck-env" % pkg,
            "/data/data/%s/files/droiddeck-env" % pkg,
        ]
    except Exception:  # noqa: BLE001
        return []


def _env_file_path() -> str:
    """定位实际生效的 droiddeck-env。

    优先返回已存在的候选；若都不存在，返回首选路径（供诊断区显示应写入的位置）。
    """
    try:
        candidates = _env_candidates()
        for cand in candidates:
            try:
                if os.path.isfile(cand):
                    return cand
            except Exception:  # noqa: BLE001
                continue
        return candidates[0] if candidates else ""
    except Exception:  # noqa: BLE001
        return ""


def _run_script(script: str, timeout: int, extra_args: list = None) -> dict:
    """同步执行插件目录下的脚本，返回 {code, out}。"""
    path = os.path.join(HERE, script)
    if not os.path.isfile(path):
        return {"code": 127, "out": f"找不到脚本：{path}"}

    env = os.environ.copy()
    override = _host_prefix_override()
    if override:
        env["SLSSTEAM_HOST_PREFIX"] = override

    argv = ["bash", path]
    if extra_args:
        argv.extend(extra_args)

    try:
        proc = subprocess.run(
            argv,
            cwd=HERE,
            env=env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return {"code": 124, "out": f"脚本执行超时（{timeout}s）：{script}"}
    except OSError as exc:
        return {"code": 1, "out": f"无法执行 {script}：{exc}"}

    out = (proc.stdout or "") + (proc.stderr or "")
    return {"code": proc.returncode, "out": out[-8000:]}


def _is_elf(path: str) -> bool:
    try:
        with open(path, "rb") as handle:
            return handle.read(4) == b"\x7fELF"
    except OSError:
        return False


def _read_first_line(path: str) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            return handle.readline().strip()
    except OSError:
        return ""


def _read_size(path: str) -> int:
    try:
        return os.path.getsize(path)
    except OSError:
        return 0


def _steam_head4(path: str) -> str:
    """读文件前 4 字节的十六进制，用于区分 ELF（7f454c46）与脚本（2321）。"""
    try:
        with open(path, "rb") as handle:
            return "".join("%02x" % b for b in handle.read(4))
    except Exception:  # noqa: BLE001 - 任何异常都不能让 status() 整体失败
        return ""


def _env_lines() -> list:
    """读取 droiddeck-env 的原始行（用于在面板上直接查看）。"""
    try:
        path = _env_file_path()
        if not path or not os.path.isfile(path):
            return []
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            return [line.rstrip("\n") for line in handle if line.strip()]
    except Exception:  # noqa: BLE001
        return []


def _read_env_keys() -> dict:
    """读取 droiddeck-env 里本方案关心的 4 个键；被注释掉的键保持空串。"""
    keys = {"LD_AUDIT": "", "SLSSTEAM_CONFIG_DIR": "", "SLSSTEAM_LOG": "", "LD_PRELOAD": ""}
    try:
        path = _env_file_path()
        if not path or not os.path.isfile(path):
            return keys
        with open(path, "r", encoding="utf-8", errors="ignore") as handle:
            for line in handle:
                line = line.strip()
                for key in keys:
                    if line.startswith(key + "="):
                        keys[key] = line[len(key) + 1:]
    except Exception:  # noqa: BLE001
        pass
    return keys


def _collect_status() -> dict:
    """状态采集。保持旧版字段不变，仅追加两侧注入的可见性。"""
    steam_bin = os.path.join(RT_DIR, "steam")
    steam_real = os.path.join(RT_DIR, "steam.real")
    soft_dst = os.path.join(HOME, "libddcef-soft.so")
    ddcef_log = os.path.join(HOME, "ddcef-soft.log")
    log_text = _tail(LOG_PATH)

    # steam 是否仍是原版 ELF（本方案不包装它）
    steam_is_elf = os.path.isfile(steam_bin) and _is_elf(steam_bin)

    # ddcef-soft 的日志内容（面板可见，替代终端排查）
    ddcef_text = _tail(ddcef_log, 800)
    ddcef_exists = os.path.isfile(ddcef_log)
    if not ddcef_exists:
        ddcef_state = "日志不存在：LD_PRELOAD 未生效"
    elif "CEF -> software" in ddcef_text:
        ddcef_state = "改写成功：" + ddcef_text.strip().splitlines()[0][:60]
    elif "skip" in ddcef_text:
        ddcef_state = "已加载但跳过：" + ddcef_text.strip().splitlines()[0][:60]
    else:
        ddcef_state = "有日志但未识别：" + ddcef_text.strip()[:60]

    return {
        "steam_installed": os.path.isfile(steam_bin),
        "steam_is_elf": steam_is_elf,
        "has_real": os.path.isfile(steam_real),
        "so_installed": os.path.isfile(SO_DST),
        "so_size": _read_size(SO_DST),
        "soft_installed": os.path.isfile(soft_dst),
        "soft_size": _read_size(soft_dst),
        "injected": "Loaded successfully" in log_text,
        "cef_rewritten": "CEF -> software" in ddcef_text,
        "repaired": _read_first_line(UNCONFIRMED) == "repaired",
        "channel": _read_first_line(CHANNEL),
        "steam_cfg": os.path.isfile(os.path.join(STEAM_ROOT, "steam.cfg")),
        "host_prefix": _host_prefix_override(),
        # ---- 诊断字段：没有终端时也能在面板上看到关键信息 ----
        "steam_head4": _steam_head4(steam_bin),
        "real_head4": _steam_head4(steam_real),
        "ddcef_state": ddcef_state,
        "ddcef_log_path": ddcef_log,
        "env_lines": _env_lines(),
        "env_path": _env_file_path(),
    }


class Plugin:
    """Decky 会实例化该类；公开方法可被前端 callable() 调用。"""

    async def install(self):
        if not os.path.isfile(os.path.join(RT_DIR, "steam")):
            return {
                "code": 1,
                "out": "未找到 steamrtarm64/steam。请先在 DroidDeck 中启动一次 Steam，"
                       "等待客户端安装完成并退出后重试。",
            }
        return await asyncio.to_thread(_run_script, "install.sh", 180)

    async def uninstall(self):
        return await asyncio.to_thread(_run_script, "uninstall.sh", 120)

    async def enable(self):
        """启用：取消 droiddeck-env 中 4 行的注释。"""
        return await asyncio.to_thread(_run_script, "toggle.sh", 60, ["enable"])

    async def disable(self):
        """禁用：注释掉 droiddeck-env 中的 4 行。"""
        return await asyncio.to_thread(_run_script, "toggle.sh", 60, ["disable"])

    async def status(self):
        return await asyncio.to_thread(_collect_status)

    async def _main(self):
        decky.logger.info("SLSsteam 插件已加载，目录：%s", HERE)

    async def _unload(self):
        decky.logger.info("SLSsteam 插件已卸载")

    async def _migration(self):
        # 预留：未来插件版本升级时迁移配置用
        decky.logger.info("SLSsteam 插件迁移检查完成")
