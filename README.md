# SLSsteam Decky 插件（DroidDeck 专用）

在 **DroidDeck**（Android + arm64 Steam Runtime）里一键部署 SLSsteam 注入，让以下三件事**同时**成立：

- **大屏模式（Deck UI）能正常进入**
- **SLSsteam 授权伪装生效**
- **deck 模式的 A/B/X/Y 与方向键正常**

---

## 这个插件干什么

它本身**不实现**任何注入逻辑，只做三件事：

1. 把预编译好的注入库放到设备上正确位置（`libsls-shim.so`、`SLSsteam.so`）
2. 往 DroidDeck 的配置文件 `droiddeck-env` 里写入 5 个环境变量（`LD_AUDIT` 指向 `libsls-shim.so`；`LD_PRELOAD` 带上 DroidDeck 自己的 `libddnatv-hook.so`，原因见下文；`GLIBC_TUNABLES` 调大静态 TLS 余量，兼容 DroidDeck 0.9）
3. 装好防 Steam 自我修复的状态标记

> **2026-12-20 起：方案从「SLSsteam.so 直接作 LD_AUDIT + libddcef-soft 软件 CEF」升级为「LD_AUDIT shim + 原生 GPU CEF」。**
> 新方案修复了旧方案的两个问题：大屏/游戏内菜单/屏保严重闪烁（全软件 CEF 下 CEF 覆盖窗口 `WasHidden` 振荡）；
> 以及 0.8 上游戏内虚拟手柄失效（`Lua::watcher`/`CConfig::watcher` 加载期 `inotify_init()` 挤占实例配额）。
> 详见 `sls-upstream/droiddeck/README.md` 与 `sls-upstream/docs/history/注入方案排查记录.md` 的「十、2026-12-20」章节。

真正干活的是 `sls-upstream` 仓库里编译出来的 `.so`：

| 库 | 注入方式 | 作用 |
|---|---|---|
| `libsls-shim.so` | `LD_AUDIT` | 极简分发器：steamwebhelper 里完全 noop；其它进程 `dlopen` `SLSsteam.so` 并转发 `la_objopen/la_symbind64/la_objsearch/la_preinit` |
| `SLSsteam.so` | 由 shim 在 steam 主进程 `dlopen` | 拦截 `dlsym(CreateInterface)`，接管 Steam 的授权判断（功能与旧方案一致） |
| `libddnatv-hook.so`（DroidDeck 自带，不在插件 bin 中） | `LD_PRELOAD` | 做 guest 路径翻译与 exec 拦截；用户写了 `LD_PRELOAD` 时必须显式带上，否则 guest 起不来 |
| ~~`libddcef-soft.so`~~ | ~~`LD_PRELOAD`~~ | **旧方案**：把 CEF 改成全软件合成；现在不再需要（CEF 走原生 GPU 参数） |

---

## 为什么这样注入

**1. SLSsteam 需要的是 `LD_AUDIT` 的 `la_symbind64`**
`SLSsteam.so` 要 hook 住 `dlsym(CreateInterface)`，`LD_PRELOAD` 拦不住动态符号解析，只有 `LD_AUDIT` 能做到。

**2. 但不能让 webhelper 加载 `SLSsteam.so`**
实测：只要 `LD_AUDIT` 指向 `SLSsteam.so`（哪怕把 `la_*` 回调全部旁路），`steamwebhelper` 的 CEF 都会出现
`glXQueryExtensionsString returned NULL -> Failed to create GLES3 context`，GPU CEF 不可用；
旧方案因此被逼把 CEF 改成全软件合成，结果大屏/菜单/屏保严重闪烁（`WasHidden` 约 120Hz 振荡）。

**3. 解法：`LD_AUDIT` 指向极小的 `libsls-shim.so`**
shim 在 `steamwebhelper`（及其 renderer/utility/gpu 子进程）里完全 noop，等价于空 audit 库；
在其它进程（steam 主进程、游戏启动器）里 `dlopen` `SLSsteam.so` 并转发 `la_*` 回调。
webhelper 里没有任何 SLSsteam 代码，CEF 保持原生 GPU 参数，大屏不再闪烁。

**4. 不能靠包装脚本**
早期方案把 `steam` 改名成 `steam.real` 并用 bash 脚本冒充 `steam`，但 DroidDeck 的手柄输入层是**严格按进程名 `strcmp(name, "steam")`** 匹配的，进程名一变，deck 模式的按键全部失效。
现在 `steam` 始终是原版 ELF，进程名不变。

> 附带现象：`LD_AUDIT` 注入后 Steam 的 `buildid` 会变成 `0`，与「大屏能否载入/是否闪烁」无因果关系。详见 `sls-upstream/droiddeck/README.md`。

---

## 快速开始

### 设备侧（使用者）

1. 把 `slssteam-decky-<时间戳>.zip` 传到手机
2. DroidDeck → More → Decky → 插件 → **从 ZIP 安装**，确认第三方插件风险提示
3. 重启 Steam 会话（让插件被加载）
4. Quick Access → Decky → **SLSsteam**
5. 第一次使用：确认 Steam 已安装完成，点 **「安装」**
6. **完全退出并重新启动 Steam 会话**
7. 回到插件页，状态应变为 **`✅ 运行中`**

### 开发侧（打包）

```powershell
# 1) 先把两个 .so 放进插件 bin\ 目录（见下节）
# 2) 打包（首次需先 pnpm install 生成 node_modules）
powershell -ExecutionPolicy Bypass -File slssteam-decky\pack-decky.ps1
# 产物：d:\code\decksteamtools\slssteam-decky-<yyyyMMdd-HHmmss-随机>.zip
```

打包脚本会自动完成三件事（与 [`sff-dd-decky/pack.ps1`](../sff-dd-decky/pack.ps1) 对齐）：

- 把 `package.json` 的 `version` 自动 patch +1（例如 `1.0.5` → `1.0.6`），DroidDeck 插件列表读取它作为显示版本；
- 生成本次 `buildid`（本地时间 + 短随机后缀），写入 `src/index.tsx` 的 `BUILD_ID`，并同步更新 `VERSION`；
- 调用 `pnpm run build` 重新生成 `dist/index.js`，保证「zip 文件名 == 面板显示的 build」。

因此不再需要手工 `npm run build`；只需保证已装好 Node.js / pnpm 且执行过 `pnpm install`。打包回验会检查 zip 内 `dist/index.js` 含本次 buildid、`package.json` 版本为递增后的值。

---

## 两个 .so 从哪来（重要）

这两个文件是 **Android aarch64 二进制**，**Windows 上无法编译**，只能在设备内构建：

```bash
# 在 DroidDeck 的终端里
cd /root/.../sls-upstream/droiddeck
./build.sh          # 同时构建两个（shim + sls）
./build.sh shim     # 只构建 libsls-shim.so（LD_AUDIT 入口）
./build.sh sls      # 只构建 SLSsteam.so（由 shim 在 steam 主进程 dlopen）
```

产物位置：

| 文件 | build.sh 输出位置 |
|---|---|
| `libsls-shim.so` | `sls-upstream/droiddeck/libsls-shim.so` |
| `SLSsteam.so` | `sls-upstream/bin/SLSsteam.so` |

把这两个文件**手工复制**到 `slssteam-decky/bin/`，然后再打包。这一步目前没有自动化。

`pack-decky.ps1` 会校验它们：

- 必须存在（缺任何一个直接报错退出，不产出 zip）
- 体积下限：`SLSsteam.so` ≥ 1 MB、`libsls-shim.so` ≥ 1 KB
  （只挡空文件/占位文件/错文件，**不写死精确大小**，所以重编后大小变化不会误报）
- 必须是 aarch64 ELF（魔数 `7f454c46` + `e_machine=183`），防止误放成 x86_64 或文本文件
- 打包后回验 zip 内条目大小与源文件一致，且 `dist/index.js` 含本次 buildid、`package.json` 为递增后的版本

---

## 面板说明

界面只有三块：

```
┌─ 状态 ─────────────────────────────┐
│ ✅ 运行中                          │
│    SLS 注入已生效（CEF 走原生 GPU）  │
│ SLSsteam v1.0.10 ｜ build 2026...  │
└────────────────────────────────────┘
┌─ 操作 ─────────────────────────────┐
│ [ 卸载（还原原版） ]   ← 已部署时   │
│ [ 刷新状态 ]                        │
└────────────────────────────────────┘
┌─ 诊断 ─────────────────────────────┐
│ 注入方式：shim 方案已生效：...       │
│ env 行数：5 行 ｜ 防 repair：是      │
│ （env 文件全文）                     │
└────────────────────────────────────┘
```

> 诊断区正常只有上面 3 行。只有检测到 `steam` 不是原版 ELF（旧 wrapper 残留）时，才会在最上面多出一行 `⚠ steam 不是原版 ELF`，点一次「安装」即自动恢复。

### 四种状态

| 显示 | 含义 | 该做什么 |
|---|---|---|
| `❌ 未就绪：请先启动一次 Steam` | 还没装完 Steam | 先启动一次 Steam，等下载完 |
| `⚪ 未安装` | `SLSsteam.so` 或 `libsls-shim.so` 不在 | 点「安装」，然后重启 Steam 会话 |
| `🔄 已安装，重启 Steam 后生效` | 配置写好了但本次会话还没加载；或 `LD_AUDIT` 未指向 `libsls-shim.so` | 完全退出并重启 Steam 会话；若仍停在这里，重新点一次「安装」 |
| `✅ 运行中` | `.SLSsteam.log` 出现 `Loaded successfully`，且 `LD_AUDIT` 指向 `libsls-shim.so` | 无需操作 |

### 主按钮是动态的

- 未部署时显示 **「安装」**
- 已部署后变成 **「卸载（还原原版）」**

卸载只删除两个 `.so` 和 `droiddeck-env` 里的 4 行注入项；`GLIBC_TUNABLES` 只移除本插件加入的 `glibc.rtld.optional_static_tls` 项（用户其它 tunable 保留），**不动游戏文件，也不删 `config.yaml`**，误点也能一键装回。

---

## 它到底改了系统里的什么

### 1. `droiddeck-env`（核心）

写到**外部私有目录**：

```
/storage/emulated/0/Android/data/<DroidDeck 包名>/files/droiddeck-env
```

在 guest 内通过 `/root/Storage` 绑定访问，即：

```
/root/Storage/Android/data/<包名>/files/droiddeck-env
```

写入的 5 行（无 hook 时 4 行；路径为宿主真实路径，2026-12-20 起）：

```
LD_AUDIT=/data/data/<包名>/files/linuxfs/root/libsls-shim.so
SLSSTEAM_CONFIG_DIR=/data/data/<包名>/files/linuxfs/root/.config/SLSsteam
SLSSTEAM_LOG=/data/data/<包名>/files/linuxfs/root/.SLSsteam.log
LD_PRELOAD=/data/data/<包名>/files/linuxfs/usr/lib/libddnatv-hook.so
GLIBC_TUNABLES=glibc.rtld.optional_static_tls=4096
```

> **DroidDeck 0.9 的 TLS 兼容兜底**：0.9.0 的 `libfakeinput.so`（通过 `/etc/ld.so.preload` 预加载）静态 TLS 占用从 0.8 的 40 字节增大到 248 字节；配合本插件的 `LD_AUDIT` 注入时，`steamwebhelper` 会出现 `libfakeinput.so: cannot allocate memory in static TLS block` 并反复重启，Steam 卡在启动画面。`GLIBC_TUNABLES=glibc.rtld.optional_static_tls=4096` 把 glibc 预留的可选静态 TLS 余量调大即可解决。
>
> 该设置只多预留几 KB/线程（默认约 1.6 KB → 4 KB），对 0.8 及更早版本无副作用（旧版 glibc 会忽略不认识的 tunable）；如果用户已有其它 `GLIBC_TUNABLES` 项，`install.sh` / `toggle.sh` 会合并保留而不是覆盖；`uninstall.sh` 只移除本插件写入的 `glibc.rtld.optional_static_tls` 项。

> **踩过的坑**：DroidDeck 读的是 `context.getExternalFilesDir(null)`，即 `/storage/emulated/0/Android/data/<包名>/files/`。这**不是** `/data/data/<包名>/files/`（那是 `getFilesDir()` 内部目录）。写错位置时 DroidDeck 完全不读，日志里连 `extra environment` 都不会出现。

#### 为什么 `LD_PRELOAD` 必须再带上 `libddnatv-hook.so`

DroidDeck 的 native hook 在构造子进程环境时有一段守卫（0.8 的 `tools/nativeguest/hook/env.c:314`，0.7.11 同样是 `!has_preload` 判断）：

```c
const char *hook = (!has_preload && g_ddnatv_root[0] != '\0') ? ddnatv_hook_library(...) : NULL;
```

含义是：**只要用户环境里已经存在 `LD_PRELOAD`，DroidDeck 就不再自动把 `libddnatv-hook.so` 追加进去**。而 `droiddeck-env` 注入的 `LD_PRELOAD` 只会被合并进 `DDNATV_PRELOAD`（`libddsession.so` / `libfakeinput.so`）这一串，hook 本身会丢。hook 一丢，guest 的绝对路径翻译与 exec 拦截全部失效，Steam 会话直接启动失败（0.8 上表现为 `droiddeck-session` 退出码 141）。

因此 `install.sh` 会检测 `$HOST_PREFIX/usr/lib/libddnatv-hook.so` 是否存在，存在才把它拼到 `LD_PRELOAD` 末尾；不存在则保持旧行为。该逻辑同时适用于 0.7.x 与 0.8.x（0.7.11 的 hook 路径同为 `usr/lib/libddnatv-hook.so`，会话初始环境原本也是「preload + hook」共存），不会破坏 0.7 版。

写入后会**回读校验**：5 个键缺任何一个都直接失败；若 hook 文件存在，还会校验 `LD_PRELOAD` 确实包含 `libddnatv-hook.so`，并校验 `GLIBC_TUNABLES` 包含 `glibc.rtld.optional_static_tls=4096`，不会留下半成品。

> **与其它注入插件共存**：`install.sh` / `toggle.sh` 不再整行覆盖或整行注释 `LD_PRELOAD`。写入时会保留已有 token 的顺序并去重，缺 `libddnatv-hook.so` 时追加到末尾（`cloud_redirect.so` 等其它库保持在它之前）；`toggle.sh disable` 只注释 SLS 自己的 `LD_AUDIT` / `SLSSTEAM_*`，不动 `LD_PRELOAD`；`uninstall.sh` 只移除本插件项，若 `LD_PRELOAD` 仍有其它库（例如 SFF 的 `cloud_redirect.so`）会保留 `libddnatv-hook.so`。

脚本还会自动清理两个历史错误位置：`/data/data/<包名>/files/droiddeck-env` 和 `/data/data/<包名>/droiddeck-env`。

### 2. 两个注入库

```
~/libsls-shim.so                      # LD_AUDIT 入口（2026-12-20 起）
~/.local/share/SLSsteam/SLSsteam.so   # 由 shim 在 steam 主进程 dlopen
```

旧方案遗留的 `~/libddcef-soft.so` 可以删除（不再被任何 env 引用）。

### 3. 防 Steam 自我修复

| 路径 | 内容 |
|---|---|
| `~/.local/share/Steam/steam.cfg` | `BootStrapperInhibitAll=enable`、`BootStrapperForceSelfUpdate=disable` |
| `~/.local/share/Steam/package/droiddeck-unconfirmed` | 首行 `repaired` |
| `~/.config/droiddeck/steam-channel` | `stable` |

### 4. `steam` 二进制本身：**不做任何修改**

本方案**不使用 wrapper**。如果检测到 `steam` 是脚本（旧版 wrapper 残留），`install.sh` 会自动把 `steam.real` 换回来，并把旧脚本留存为 `steam.wrapper.bak`。

---

## 目录结构

```text
slssteam-decky/
├─ plugin.json          # Decky 插件元数据
├─ package.json         # 前端包描述
├─ rollup.config.js     # 构建配置
├─ tsconfig.json
├─ main.py              # 后端：install / uninstall / enable / disable / status
├─ src/
│  └─ index.tsx         # 前端界面（改动后需重新 build）
├─ dist/
│  └─ index.js          # 前端产物（打包必需）
├─ auto-apps.lua        # Lua 插件：启动时自动把「已安装 ∩ 未拥有」写入 AdditionalApps（仅内存）
├─ install.sh           # 部署（写 droiddeck-env、放 .so、写防修复标记）
├─ uninstall.sh         # 回滚（摘 4 行、删 .so、清标记，保留 config.yaml）
├─ toggle.sh            # 手工启用/禁用（界面上没有入口，排障时用）
├─ pack-decky.ps1       # 打包脚本（Windows PowerShell）
├─ bin/
│  ├─ SLSsteam.so       # 需手工放入，不进 Git
│  └─ libsls-shim.so    # 需手工放入（LD_AUDIT 入口），不进 Git
├─ config.yaml          # 可选：完整 SLS 配置，不进 Git
└─ README.md
```

---

## 故障排查

### 先看诊断区

不需要终端，面板「诊断」区已经能看到：

| 字段 | 正常值 | 异常说明 |
|---|---|---|
| `注入方式` | `shim 方案已生效：LD_AUDIT 指向 libsls-shim.so…` | `libsls-shim.so 已部署，但 … LD_AUDIT 未指向它` / `未使用 shim 方案` |
| `env 行数` | `5 行`（无 hook 时 `4 行`） | 少于 4 行说明写入失败；缺 `GLIBC_TUNABLES` 时会有 TLS 兼容问题 |
| `防 repair` | `是` | 为 `否` 说明标记没写成功 |
| （仅异常时出现的 `⚠ steam 不是原版 ELF` 行） | 不出现 | 出现即旧 wrapper 残留，点「安装」自动恢复 |

### 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| 状态一直是 `⚪ 未安装` | 还没点「安装」 | 点「安装」，然后重启 Steam 会话 |
| 状态停在 `🔄` | 本次会话没重新加载，或 `LD_AUDIT` 未指向 `libsls-shim.so` | 完全退出 Steam 会话再进；若「注入方式」提示 `LD_AUDIT 未指向它`，重新点一次「安装」 |
| 状态回到 `⚪` 且诊断显示"缺少" | 文件被删了 | 重新点「安装」 |
| shim 状态提示 `LD_AUDIT 未指向它` | `droiddeck-env` 位置不对或没被读到 | 检查诊断区的 env 路径是否在 `Android/data/<包名>/files/` 下，并确认 `LD_AUDIT` 行指向 `libsls-shim.so` |
| 大屏/菜单/屏保闪烁 | 还在用旧方案（`LD_AUDIT=SLSsteam.so` + `libddcef-soft.so` 软件 CEF） | 重新点一次「安装」，env 中 `LD_AUDIT` 必须是 `libsls-shim.so` |
| deck 模式按键失效 | `steam` 被换成了脚本（旧 wrapper 残留） | 诊断区会出现 `⚠ steam 不是原版 ELF` 行；点一次「安装」会自动恢复 |
| 启用后 Steam 会话立刻退出（0.8 会话退出码 141） | `LD_PRELOAD` 里缺少 `libddnatv-hook.so`，hook 丢失导致 guest 路径翻译失效 | 重新点一次「安装」（新版脚本会自动带上 hook），或确认诊断区 `LD_PRELOAD` 行末尾包含 `libddnatv-hook.so` |

### 设备上的日志

| 文件 | 用途 |
|---|---|
| `~/.SLSsteam.log` | SLS 注入日志，出现 `Loaded successfully` 表示注入成功 |
| `~/ddcef-soft.log` | 旧方案遗留（2026-12-20 起不再产生，可删除） |
| `<插件目录>/install.log` | 每次点「安装」的完整输出，含 `ENV_FILE=` 和 `校验通过` |
| `/data/data/<包名>/files/logs/<会话>/app.log` | DroidDeck 自己的会话日志 |

验证 DroidDeck 是否读到配置（**最关键的一条判据**）：

```bash
grep -i 'extra environment' /data/data/<包名>/files/logs/<最近会话>/app.log
```

有输出且路径指向 `Android/data/<包名>/files/droiddeck-env` → 说明配置被正确读取。

---

## 卸载与回滚

| 方式 | 操作 |
|---|---|
| 插件内 | 面板点「卸载（还原原版）」 |
| 命令行 | `bash ~/homebrew/plugins/slssteam-decky/uninstall.sh` |
| 彻底清除 | 卸载后删掉 `~/.config/SLSsteam/`（配置）与插件目录 |

`uninstall.sh` 会：摘掉 `droiddeck-env` 里的 4 行注入项并移除本插件加入的 `glibc.rtld.optional_static_tls`（保留其它 `GLIBC_TUNABLES` 项）、从 `LD_PRELOAD` 中只清理本插件相关项（保留其它 preload 库及其所需的 `libddnatv-hook.so`）、删除两个 `.so`、删除两份日志、清理 `steam.cfg` / `repaired` / `steam-channel` / 触发文件，**保留** `~/.config/SLSsteam/config.yaml`。

卸载后需要完全退出并重启 Steam 会话才生效。

---

## 已知限制

- **不能下载游戏**：SLSsteam 没有 depot 解密密钥的 hook，只能做运行时授权伪装。
- **不能读取已安装游戏列表**：SLSsteam 内部没有 `BIsAppInstalled` / `GetAppInstallDir` 之类的调用，认不出"装了哪些游戏"。
- **`AdditionalApps` 有副作用**：配置在里面的 AppId 会被**阻止更新**，且会从 `ClientGetLastPlayedTimes` 的**本地响应副本**中剔除（仅本地视图，服务器数据不受影响）。所以不要把所有游戏一股脑塞进去。
- **`buildid` 会变 0**：`LD_AUDIT` 在场时的附带现象，原因未知，但不影响大屏与授权。
- **两个 `.so` 无法在 Windows 上构建**：必须从设备构建后拷回。

---

## 宿主路径自动探测

插件会按以下顺序寻找 `/data/data/<包名>/files/linuxfs`：

1. `SLSSTEAM_HOST_PREFIX` 环境变量
2. `~/.config/slssteam-decky/host-prefix` 文件
3. `PROOT_TMP_DIR` / `PROOT_LOADER`
4. `/proc/self/environ`、`/proc/self/mountinfo`
5. 已知包名兜底（`com.antutu.benchmark.full`、`com.droiddeck.launcher`）

都不行时，在终端写一次：

```bash
mkdir -p ~/.config/slssteam-decky
echo /data/data/<DroidDeck 包名>/files/linuxfs > ~/.config/slssteam-decky/host-prefix
```

然后回插件页重新点「安装」。

---

## 开发说明

- 后端方法名与前端 `callable()` 一致：`install`、`uninstall`、`enable`、`disable`、`status`
- 脚本统一通过 `bash <script>` 调用，不依赖可执行位
- 所有脚本必须是 **LF 换行**（CRLF 会导致设备上报 `$'\r': command not found`）
- `main.py` 里每个探测函数都包了 `try/except Exception`：任何一个函数抛异常都会让 `status()` 整体失败，前端拿到空对象后所有字段显示为 N、按钮变灰
- `pack-decky.ps1` 必须保存为 **UTF-8 with BOM**：Windows PowerShell 5.1 在无 BOM 时按 GBK 解析，中文会破坏语法
- 所有前端依赖（React、`@decky/ui`、`@decky/api`）由 Decky 运行时提供，rollup 会把它们外部化，`dist/index.js` 体积很小
