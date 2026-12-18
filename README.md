# SLSsteam Decky 插件（DroidDeck 专用）

在 **DroidDeck**（Android + arm64 Steam Runtime）里一键部署 SLSsteam 注入，让以下三件事**同时**成立：

- **大屏模式（Deck UI）能正常进入**
- **SLSsteam 授权伪装生效**
- **deck 模式的 A/B/X/Y 与方向键正常**

---

## 这个插件干什么

它本身**不实现**任何注入逻辑，只做三件事：

1. 把两个预编译好的注入库放到设备上正确位置
2. 往 DroidDeck 的配置文件 `droiddeck-env` 里写入 4 个环境变量
3. 装好防 Steam 自我修复的状态标记

真正干活的是 `sls-upstream` 仓库里编译出来的两个 `.so`：

| 库 | 注入方式 | 作用 |
|---|---|---|
| `SLSsteam.so` | `LD_AUDIT` | 拦截 `dlsym(CreateInterface)`，接管 Steam 的授权判断 |
| `libddcef-soft.so` | `LD_PRELOAD` | 改写 Steam 的启动参数，把 CEF 从 GPU 合成改成软件合成 |

---

## 为什么必须这样注入

这两点都不是设计选择，而是被环境逼出来的：

**1. SLSsteam 只能用 `LD_AUDIT`**
`SLSsteam.so` 要实现的是 hook 住 `dlsym(CreateInterface)`。`LD_PRELOAD` 拦不住 `dlsym` 动态解析，只有 `LD_AUDIT` 的 `la_symbind64` 能做到。

**2. 但 `LD_AUDIT` 在场时，CEF 的 GPU 合成路径必定失败**
所以必须把 CEF 切到软件合成。这件事只能改 Steam 的启动参数（`-cef-force-gpu` → `-cef-disable-gpu`、`-cef-use-gl=angle` → `-cef-disable-gpu-compositing`）。

**3. 而改参数又不能靠包装脚本**
早期方案是把 `steam` 改名成 `steam.real`，再放一个 bash 脚本冒充 `steam`。问题在于 DroidDeck 的手柄输入层是**严格按进程名 `strcmp(name, "steam")`** 匹配的，进程名一变，deck 模式的按键全部失效。

`libddcef-soft.so` 的做法绕过了这个问题：它作为 `LD_PRELOAD` 在进程启动极早期运行，直接改写 `_dl_argv` 里的参数，**不 exec 新进程**，所以进程名始终是 `steam`。

> 附带现象：`LD_AUDIT` 注入后 Steam 的 `buildid` 会变成 `0`。原因未知，但实测与"大屏能否载入"**没有因果关系**（成功会话里同样是 `0`）。详见 `sls-upstream/docs/droiddeck-方案说明.md`。

---

## 快速开始

### 设备侧（使用者）

1. 把 `slssteam-decky.zip` 传到手机
2. DroidDeck → More → Decky → 插件 → **从 ZIP 安装**，确认第三方插件风险提示
3. 重启 Steam 会话（让插件被加载）
4. Quick Access → Decky → **SLSsteam**
5. 第一次使用：确认 Steam 已安装完成，点 **「安装」**
6. **完全退出并重新启动 Steam 会话**
7. 回到插件页，状态应变为 **`✅ 运行中`**

### 开发侧（打包）

```powershell
# 1) 先把两个 .so 放进插件 bin\ 目录（见下节）
# 2) 打包
powershell -ExecutionPolicy Bypass -File slssteam-decky\pack-decky.ps1
# 产物：d:\code\decksteamtools\slssteam-decky.zip
```

打包前请确保 `dist/index.js` 是最新的（改了 `src/index.tsx` 就要重新构建）：

```bash
cd slssteam-decky
npm install     # 或 pnpm install
npm run build   # 产出 dist/index.js
```

---

## 两个 .so 从哪来（重要）

这两个文件是 **Android aarch64 二进制**，**Windows 上无法编译**，只能在设备内构建：

```bash
# 在 DroidDeck 的终端里
cd /root/.../sls-upstream/droiddeck
./build.sh          # 同时构建两个
./build.sh soft     # 只构建 libddcef-soft.so
./build.sh sls      # 只构建 SLSsteam.so
```

产物位置：

| 文件 | build.sh 输出位置 |
|---|---|
| `libddcef-soft.so` | `sls-upstream/droiddeck/libddcef-soft.so` |
| `SLSsteam.so` | `sls-upstream/bin/SLSsteam.so` |

把这两个文件**手工复制**到 `slssteam-decky/bin/`，然后再打包。这一步目前没有自动化。

`pack-decky.ps1` 会校验它们：

- 必须存在（缺任何一个直接报错退出，不产出 zip）
- 体积下限：`SLSsteam.so` ≥ 1 MB、`libddcef-soft.so` ≥ 1 KB
  （只挡空文件/占位文件/错文件，**不写死精确大小**，所以重编后大小变化不会误报）
- 必须是 aarch64 ELF（魔数 `7f454c46` + `e_machine=183`），防止误放成 x86_64 或文本文件
- 打包后回验 zip 内条目大小与源文件一致

---

## 面板说明

界面只有三块：

```
┌─ 状态 ─────────────────────────────┐
│ ✅ 运行中                          │
│    SLS 注入与 CEF 软件合成均已生效  │
└────────────────────────────────────┘
┌─ 操作 ─────────────────────────────┐
│ [ 卸载（还原原版） ]   ← 已部署时   │
│ [ 刷新状态 ]                        │
└────────────────────────────────────┘
┌─ 诊断 ─────────────────────────────┐
│ steam 前4字节：... ｜ steam.real：...│
│ CEF 改写：...                       │
│ env 行数：4 行 ｜ 防 repair：是      │
│ （env 文件全文）                     │
└────────────────────────────────────┘
```

### 四种状态

| 显示 | 含义 | 该做什么 |
|---|---|---|
| `❌ 未就绪：请先启动一次 Steam` | 还没装完 Steam | 先启动一次 Steam，等下载完 |
| `⚪ 未安装` | 文件没部署 | 点「安装」 |
| `🔄 已安装，重启 Steam 后生效` | 配置写好了，但本次会话还没加载 | 完全退出并重启 Steam 会话 |
| `✅ 运行中` | SLS 注入 + CEF 软件合成都被日志证实 | 无需操作 |

### 主按钮是动态的

- 未部署时显示 **「安装」**
- 已部署后变成 **「卸载（还原原版）」**

卸载只删除两个 `.so` 和 `droiddeck-env` 里的 4 行，**不动游戏文件，也不删 `config.yaml`**，误点也能一键装回。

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

写入的 4 行（路径为宿主真实路径）：

```
LD_AUDIT=/data/data/<包名>/files/linuxfs/root/.local/share/SLSsteam/SLSsteam.so
SLSSTEAM_CONFIG_DIR=/data/data/<包名>/files/linuxfs/root/.config/SLSsteam
SLSSTEAM_LOG=/data/data/<包名>/files/linuxfs/root/.SLSsteam.log
LD_PRELOAD=/data/data/<包名>/files/linuxfs/root/libddcef-soft.so
```

> **踩过的坑**：DroidDeck 读的是 `context.getExternalFilesDir(null)`，即 `/storage/emulated/0/Android/data/<包名>/files/`。这**不是** `/data/data/<包名>/files/`（那是 `getFilesDir()` 内部目录）。写错位置时 DroidDeck 完全不读，日志里连 `extra environment` 都不会出现。

写入后会**回读校验**：4 个键缺任何一个都直接失败，不会留下半成品。

脚本还会自动清理两个历史错误位置：`/data/data/<包名>/files/droiddeck-env` 和 `/data/data/<包名>/droiddeck-env`。

### 2. 两个注入库

```
~/.local/share/SLSsteam/SLSsteam.so
~/libddcef-soft.so
```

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
│  └─ libddcef-soft.so  # 需手工放入，不进 Git
├─ config.yaml          # 可选：完整 SLS 配置，不进 Git
└─ README.md
```

---

## 故障排查

### 先看诊断区

不需要终端，面板「诊断」区已经能看到：

| 字段 | 正常值 | 异常说明 |
|---|---|---|
| `steam 前4字节` | `7f454c46`（ELF） | `2321` = `#!`，说明是旧 wrapper 脚本 |
| `CEF 改写` | `改写成功：...` | `日志不存在：LD_PRELOAD 未生效` |
| `env 行数` | `4 行` | 少于 4 行说明写入失败 |
| `防 repair` | `是` | 为 `否` 说明标记没写成功 |

### 常见问题

| 现象 | 原因 | 处理 |
|---|---|---|
| 状态一直是 `⚪ 未安装` | 还没点「安装」 | 点「安装」，然后重启 Steam 会话 |
| 状态停在 `🔄` | 本次会话没重新加载 | 完全退出 Steam 会话再进 |
| 状态回到 `⚪` 且诊断显示"缺少" | 文件被删了 | 重新点「安装」 |
| CEF 改写显示「日志不存在」 | `droiddeck-env` 位置不对或没被读到 | 检查诊断区的 env 路径是否在 `Android/data/<包名>/files/` 下 |
| 大屏进不去 | CEF 走了 GPU 合成 | 确认 `CEF 改写` 是"改写成功"，不是"日志不存在" |
| deck 模式按键失效 | `steam` 被换成了脚本 | 看诊断区 `steam 前4字节` 是否为 `7f454c46`；若不是，点一次「安装」会自动恢复 |

### 设备上的日志

| 文件 | 用途 |
|---|---|
| `~/.SLSsteam.log` | SLS 注入日志，出现 `Loaded successfully` 表示注入成功 |
| `~/ddcef-soft.log` | CEF 参数改写日志，出现 `CEF -> software` 表示改写成功 |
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

`uninstall.sh` 会：摘掉 `droiddeck-env` 里的 4 行、删除两个 `.so`、删除两份日志、清理 `steam.cfg` / `repaired` / `steam-channel` / 触发文件，**保留** `~/.config/SLSsteam/config.yaml`。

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
