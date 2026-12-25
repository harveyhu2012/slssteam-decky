import { callable, definePlugin } from "@decky/api";
import {
  ButtonItem,
  Field,
  Focusable,
  PanelSection,
  PanelSectionRow,
  Spinner,
  staticClasses,
} from "@decky/ui";
import { useEffect, useState } from "react";

// pack-decky.ps1 打包时替换此标记（buildid，zip 文件名 == 面板显示）
const BUILD_ID = "20261225-102957-8608";
// 插件版本号：pack-decky.ps1 每次打包自动 patch +1 并替换此常量
const VERSION = "1.0.10";

type Status = {
  steam_installed: boolean;
  steam_is_elf: boolean;
  has_real: boolean;
  so_installed: boolean;
  so_size: number;
  soft_installed: boolean;
  soft_size: number;
  shim_installed: boolean;
  shim_size: number;
  audit_is_shim: boolean;
  shim_state: string;
  injected: boolean;
  cef_rewritten: boolean;
  repaired: boolean;
  channel: string;
  steam_cfg: boolean;
  host_prefix: string;
  steam_head4: string;
  real_head4: string;
  ddcef_state: string;
  ddcef_log_path: string;
  env_lines: string[];
  env_path: string;
};

type RunResult = { code: number; out: string };

const getStatus = callable<[], Status>("status");
const runInstall = callable<[], RunResult>("install");
const runUninstall = callable<[], RunResult>("uninstall");

function Content() {
  const [status, setStatus] = useState<Status | null>(null);
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState("");

  const refresh = async () => {
    try {
      setStatus(await getStatus());
    } catch (error) {
      setMessage(`读取状态失败：${String(error)}`);
    }
  };

  useEffect(() => {
    refresh();
  }, []);

  const run = async (label: string, action: () => Promise<RunResult>) => {
    setBusy(true);
    setMessage(`${label}中，请稍候…`);
    try {
      const result = await action();
      if (result.code === 0) {
        setMessage(`${label}完成。请完全退出并重新启动 Steam 会话后生效。\n\n${result.out}`);
      } else {
        setMessage(`${label}失败（退出码 ${result.code}）：\n\n${result.out}`);
      }
    } catch (error) {
      setMessage(`${label}失败：${String(error)}`);
    } finally {
      setBusy(false);
      refresh();
    }
  };

  const steamReady = status?.steam_installed ?? false;
  // 已部署：SLSsteam.so 与 libsls-shim.so 都在（4 行 env 由安装脚本保证）
  const deployed = (status?.so_installed ?? false) && (status?.shim_installed ?? false);
  // 已生效：.SLSsteam.log 里有 Loaded successfully，且 LD_AUDIT 指向 libsls-shim.so
  const active = (status?.injected ?? false) && (status?.audit_is_shim ?? false);

  // 一行总状态：未就绪 / 未安装 / 已安装待重启 / 运行中
  let mark = "❌";
  let summary = "未就绪：请先启动一次 Steam";
  let detail = "Decky 需要 Steam 安装完成后才能部署注入库";
  if (steamReady) {
    if (!deployed) {
      mark = "⚪";
      summary = "未安装";
      detail = "点击下方「安装」开始部署";
    } else if (active) {
      mark = "✅";
      summary = "运行中";
      detail = "SLS 注入已生效（CEF 走原生 GPU，webhelper 不加载 SLSsteam）";
    } else {
      mark = "🔄";
      summary = "已安装，重启 Steam 后生效";
      detail = (status?.audit_is_shim ?? false)
        ? "配置已写入，需要完全退出并重新启动 Steam 会话"
        : "libsls-shim.so 已部署，但 droiddeck-env 的 LD_AUDIT 未指向它，请重新点一次「安装」";
    }
  }

  return (
    <>
      <PanelSection title="状态">
        <PanelSectionRow>
          <Field description={detail}>{`${mark} ${summary}`}</Field>
        </PanelSectionRow>
        <PanelSectionRow>
          <Field description={`build ${BUILD_ID}`}>{`SLSsteam v${VERSION}`}</Field>
        </PanelSectionRow>
      </PanelSection>

      <PanelSection title="操作">
        <PanelSectionRow>
          {deployed ? (
            <ButtonItem
              layout="below"
              disabled={busy}
              onClick={() => run("卸载", runUninstall)}
            >
              卸载（还原原版）
            </ButtonItem>
          ) : (
            <ButtonItem
              layout="below"
              disabled={busy || !steamReady}
              onClick={() => run("安装", runInstall)}
            >
              安装
            </ButtonItem>
          )}
        </PanelSectionRow>
        <PanelSectionRow>
          <ButtonItem layout="below" disabled={busy} onClick={() => refresh()}>
            刷新状态
          </ButtonItem>
        </PanelSectionRow>
        {busy ? (
          <PanelSectionRow>
            <Spinner />
          </PanelSectionRow>
        ) : null}
      </PanelSection>

      <PanelSection title="诊断">
        {steamReady && !(status?.steam_is_elf ?? false) ? (
          <PanelSectionRow>
            <Field description="旧版 wrapper 残留；点一次「安装」会自动把 steam 复原为原版 ELF">
              {`⚠ steam 不是原版 ELF：前4字节 ${status?.steam_head4 || "(无)"}`}
            </Field>
          </PanelSectionRow>
        ) : null}
        <PanelSectionRow>
          <Field description="LD_AUDIT 应指向 ~/libsls-shim.so（webhelper noop，其它进程 dlopen SLSsteam.so）">
            {`注入方式：${status?.shim_state || "(未读取)"}`}
          </Field>
        </PanelSectionRow>
        <PanelSectionRow>
          <Field description={status?.env_path || "droiddeck-env 路径未定位"}>
            {`env 行数：${status?.env_lines?.length ?? 0} 行 ｜ 防 repair：${status?.repaired ? "是" : "否"}`}
          </Field>
        </PanelSectionRow>
        {(status?.env_lines?.length ?? 0) > 0 ? (
          <PanelSectionRow>
            <Focusable
              style={{
                maxHeight: 140,
                overflowY: "auto",
                whiteSpace: "pre-wrap",
                fontSize: 11,
                width: "100%",
              }}
            >
              {(status?.env_lines ?? []).join("\n")}
            </Focusable>
          </PanelSectionRow>
        ) : null}
      </PanelSection>

      {message ? (
        <PanelSection title="输出">
          <PanelSectionRow>
            <Focusable
              style={{
                maxHeight: 200,
                overflowY: "auto",
                whiteSpace: "pre-wrap",
                fontSize: 12,
                width: "100%",
              }}
            >
              {message}
            </Focusable>
          </PanelSectionRow>
        </PanelSection>
      ) : null}
    </>
  );
}

var index = definePlugin(() => ({
  name: "SLSsteam",
  titleView: <div className={staticClasses.Title}>SLSsteam</div>,
  content: <Content />,
  icon: <span />,
  onDismount() {
    // 无需清理：所有状态都在磁盘上
  },
}));

export { index as default };
