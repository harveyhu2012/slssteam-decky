-- auto-apps.lua —— SLSsteam 插件：自动扫描已安装游戏并加入 AdditionalApps
--
-- 版本 1.0.4（确定性路径方案）：
--   1.0.4 修复 ACF 名称解析：原先用 find 的 a/b（整段匹配位置）截取 name，
--   会把制表符与开引号带进名称，导致系统工具过滤未生效。
--   唯一路径来源：SLSSTEAM_CONFIG_DIR（CConfig::getDir() 的宿主真实路径）。
--     hostHome      = SLSSTEAM_CONFIG_DIR 去掉 /.config/SLSsteam
--     linuxfsRoot   = hostHome 去掉末尾 /root（或 /home/<user>）
--     steamRootHost = hostHome/.local/share/Steam
--   目录枚举：LuaJIT FFI opendir/readdir 直接访问宿主真实路径；
--     依据：CConfig 自身已用宿主路径成功读取 config.yaml 与插件文件，
--     证明同进程 libc 访问宿主路径可行（proot 不翻译 LD_AUDIT 库 syscall；
--     native hook 对 /data 前缀原样放行）。
--   副库来源：<steamRootHost>/steamapps/libraryfolders.vdf；
--     Steam 客户端日志确认加载的就是
--     /root/.local/share/Steam/steamapps/libraryfolders.vdf。
--   不使用 io.popen、不尝试 guest 路径、不做多路径候选。
--   过滤 Steam Runtime / Proton 等系统工具。
--
-- 放置位置（必须是宿主真实路径）：
--   /data/data/<包名>/files/linuxfs/root/.config/SLSsteam/plugins/auto-apps.lua
-- 前置条件：config.yaml 必须设 Plugins: yes，否则本文件不会执行
--           （见 src/lua.cpp:560 的 g_config.plugins 检查）。
--
-- 可用 API 依据（已核对源码）：
--   lua.cpp:359  luaL_openlibs()  → io/os/string 全部可用
--   lua.cpp:454  config:getAdditionalApps()
--   lua.cpp:455  config:setAdditionalApps()
--   config.hpp:232  setAdditionalApps(apps, firstLoad = false)
--   docs/Lua/README.md 明确 LuaJIT 可使用 FFI

local AutoApps = AutoApps or {}
AutoApps.setup = false

-- 系统工具名称前缀（沿用 sff-dd-decky/sff_dd/library.py 的 _TOOL_NAME_PREFIXES）
local TOOL_NAME_PREFIXES = {
	"Steam Linux Runtime",
	"Steam Runtime",
	"Steamworks",
	"Proton ",
	"Proton-",
	"Steam Client",
	"Steam Bootstrapper",
	"FEX",
	"FexLoad",
	"Box86",
	"Box64",
	"Wine ",
	"DXVK",
	"VKD3D",
}

local function trim(s)
	return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function isToolName(name)
	if not name then
		return false
	end
	local n = trim(name)
	for _, p in ipairs(TOOL_NAME_PREFIXES) do
		if n:sub(1, #p) == p then
			return true
		end
	end
	return false
end

-- 读取整个文件（宿主真实路径），失败返回 nil
local function readFile(path)
	local f = io.open(path, "r")
	if not f then
		return nil
	end
	local ok, data = pcall(f.read, f, "*a")
	f:close()
	if not ok or type(data) ~= "string" then
		return nil
	end
	return data
end

-- 从 appmanifest 的 VDF 文本提取 "name"
-- 注意：必须用 string.match 取捕获；find 返回的 a/b 是含引号的整段匹配位置
local function extractName(text)
	if not text then
		return "?"
	end
	local s = text:find('"name"')
	if not s then
		return "?"
	end
	local rest = text:sub(s + 6)
	local name = rest:match('^%s*"([^"]*)"')
	if not name then
		return "?"
	end
	return trim(name)
end

-- ─────────────────────────────────────────────────────────────
-- LuaJIT FFI 目录枚举（不走 shell / io.popen）
-- ─────────────────────────────────────────────────────────────
local ffiLib = nil
local ffiLoaded = false

local function loadFfi()
	if ffiLoaded then
		return ffiLib
	end
	ffiLoaded = true
	local ok, mod = pcall(require, "ffi")
	if not ok or not mod then
		ffiLib = nil
		return nil
	end
	-- Linux aarch64 glibc 的 struct dirent 布局：
	--   ino(8) + off(8) + reclen(2) + type(1) + name[256]
	-- 使用自定义结构名，避免与上游已声明的 struct dirent 冲突。
	pcall(mod.cdef, [[
		struct sls_dirent {
			unsigned long d_ino;
			long d_off;
			unsigned short d_reclen;
			unsigned char d_type;
			char d_name[256];
		};
	]])
	-- 分开声明，某个符号已被上游声明时不影响其余符号。
	pcall(mod.cdef, "void *opendir(const char *name);")
	pcall(mod.cdef, "void *readdir(void *dirp);")
	pcall(mod.cdef, "int closedir(void *dirp);")
	ffiLib = mod
	return mod
end

-- 列出目录项（返回文件名数组）；失败返回 nil, err
local function listDirectory(path)
	local ffi = loadFfi()
	if not ffi then
		return nil, "LuaJIT FFI 不可用"
	end
	local ok, dir = pcall(ffi.C.opendir, path)
	if not ok or dir == nil then
		return nil, "opendir 失败（errno=" .. tostring(ffi.errno()) .. "）"
	end
	local names = {}
	while true do
		local okRead, raw = pcall(ffi.C.readdir, dir)
		if not okRead then
			pcall(ffi.C.closedir, dir)
			return nil, "readdir 调用失败: " .. tostring(raw)
		end
		if raw == nil then
			break
		end
		local ent = ffi.cast("struct sls_dirent *", raw)
		local name = ffi.string(ent.d_name)
		if name ~= "." and name ~= ".." then
			names[#names + 1] = name
		end
	end
	pcall(ffi.C.closedir, dir)
	return names
end

-- ─────────────────────────────────────────────────────────────
-- 路径解析：唯一来源 SLSSTEAM_CONFIG_DIR
-- ─────────────────────────────────────────────────────────────
local function resolveHostPaths()
	local cfgDir = (os.getenv("SLSSTEAM_CONFIG_DIR") or ""):gsub("/+$", "")
	if cfgDir == "" then
		return nil, "SLSSTEAM_CONFIG_DIR 未设置"
	end
	local hostHome = cfgDir:match("^(.*)/%.config/SLSsteam$")
	if not hostHome then
		return nil, "SLSSTEAM_CONFIG_DIR 不是 .../.config/SLSsteam 形式: " .. cfgDir
	end
	local linuxfsRoot = hostHome:match("^(.*)/root$")
	if not linuxfsRoot then
		linuxfsRoot = hostHome:match("^(.*)/home/[^/]+$")
	end
	if not linuxfsRoot then
		return nil, "无法从 home 推导 linuxfs 根: " .. hostHome
	end
	return {
		cfg_dir = cfgDir,
		home_host = hostHome,
		linuxfs_root = linuxfsRoot,
		steam_root_host = hostHome .. "/.local/share/Steam",
	}
end

-- 从 libraryfolders.vdf 提取库路径（Steam 写出的 guest 路径）
local function extractLibraryPaths(text)
	local out = {}
	if not text then
		return out
	end
	for p in text:gmatch('"path"%s+"([^"]+)"') do
		if #p > 0 then
			out[#out + 1] = p
		end
	end
	return out
end

-- 扫描一个库的 steamapps 目录（libHost 必须是宿主真实路径）
local function scanLibrary(libHost, acc, stats)
	local appsDir = libHost:gsub("/+$", "") .. "/steamapps"
	local names, err = listDirectory(appsDir)
	if not names then
		log.info("auto-apps: 无法枚举 " .. appsDir .. "（" .. tostring(err) .. "）")
		return
	end
	local count = 0
	for _, name in ipairs(names) do
		local idStr = name:match("^appmanifest_(%d+)%.acf$")
		if idStr then
			count = count + 1
			local acfPath = appsDir .. "/" .. name
			local text = readFile(acfPath)
			if not text or #text == 0 then
				stats.readFail = stats.readFail + 1
			else
				local id = tonumber(idStr)
				if id then
					local idKey = tostring(id)
					if not acc[idKey] then
						local gameName = extractName(text)
						if isToolName(gameName) then
							stats.skippedTools = stats.skippedTools + 1
						else
							acc[idKey] = gameName
							stats.unique = stats.unique + 1
						end
					end
				end
			end
		end
	end
	stats.files = stats.files + count
	log.info("auto-apps: 枚举 " .. appsDir .. " -> " .. count .. " 个 appmanifest")
end

-- 扫描所有库，返回 appId(string) -> name
local function scanInstalled()
	local acc = {}
	local stats = { libs = 0, files = 0, unique = 0, skippedTools = 0, readFail = 0 }

	local paths, err = resolveHostPaths()
	if not paths then
		log.error("auto-apps: 路径解析失败: " .. tostring(err))
		return acc, stats
	end
	log.info("auto-apps: SLSSTEAM_CONFIG_DIR=" .. paths.cfg_dir)
	log.info("auto-apps: hostHome=" .. paths.home_host
		.. " linuxfsRoot=" .. paths.linuxfs_root
		.. " steamRoot=" .. paths.steam_root_host)

	local seen = {}
	local function scan(libHost)
		if not libHost or libHost == "" then
			return
		end
		local key = libHost:gsub("/+$", "")
		if seen[key] then
			return
		end
		seen[key] = true
		stats.libs = stats.libs + 1
		scanLibrary(key, acc, stats)
	end

	-- 主库：由 SLSSTEAM_CONFIG_DIR 推导出的确定路径
	scan(paths.steam_root_host)

	-- 副库：Steam 实际加载的库配置（steamapps/libraryfolders.vdf）
	local vdfPath = paths.steam_root_host .. "/steamapps/libraryfolders.vdf"
	local vdfText = readFile(vdfPath)
	if vdfText and #vdfText > 0 then
		local libs = extractLibraryPaths(vdfText)
		log.info("auto-apps: " .. vdfPath .. " -> " .. #libs .. " 个库路径")
		for _, guestPath in ipairs(libs) do
			scan(paths.linuxfs_root .. guestPath)
		end
	else
		log.info("auto-apps: 未读到 " .. vdfPath .. "，仅扫描主库")
	end

	log.info(string.format(
		"auto-apps: 扫描完成 libs=%d files=%d unique=%d 跳过工具=%d 读取失败=%d",
		stats.libs, stats.files, stats.unique, stats.skippedTools, stats.readFail))
	return acc, stats
end

-- ─────────────────────────────────────────────────────────────
-- 主流程
-- ─────────────────────────────────────────────────────────────
AutoApps.initialized = function()
	if AutoApps.setup then
		return
	end
	AutoApps.setup = true

	local config = SLS.config
	local engine = SLS.steamEngine
	if not config or not engine then
		log.warn("auto-apps: SLS config/engine 不可用，跳过")
		return
	end

	local user = engine:getUser(0)
	if not user then
		log.warn("auto-apps: 拿不到 CUser，跳过")
		return
	end

	local installed
	local ok, res = pcall(scanInstalled)
	if not ok then
		log.error("auto-apps: 扫描失败: " .. tostring(res))
		return
	end
	installed = res

	local ids = {}
	for idStr in pairs(installed) do
		local id = tonumber(idStr)
		if id then
			ids[#ids + 1] = id
		end
	end
	table.sort(ids)
	log.info("auto-apps: 发现已安装 AppId " .. #ids .. " 个")

	-- 现有列表 → 纯 Lua 数组 + 字符串集合
	local rawList = config:getAdditionalApps()
	local list, present = {}, {}
	if type(rawList) == "table" then
		for _, v in ipairs(rawList) do
			table.insert(list, v)
			present[tostring(v)] = true
		end
	end

	local added, skippedPresent, skippedOwned = 0, 0, 0
	for _, id in ipairs(ids) do
		local idStr = tostring(id)
		local name = installed[idStr] or "?"
		if present[idStr] then
			skippedPresent = skippedPresent + 1
		else
			local owned = false
			local okOwned, r = pcall(function()
				return user:isSubscribed(id)
			end)
			if okOwned and r then
				owned = true
			end
			if owned then
				skippedOwned = skippedOwned + 1
			else
				table.insert(list, id)
				present[idStr] = true
				added = added + 1
				log.info(string.format("auto-apps: +%d (%s)", id, name))
			end
		end
	end

	if added > 0 then
		local okSet, errSet = pcall(function()
			config:setAdditionalApps(list)
		end)
		if not okSet then
			log.error("auto-apps: setAdditionalApps 失败: " .. tostring(errSet))
			return
		end
		log.info("auto-apps: 自动解锁 " .. added .. " 个已安装游戏")
		log.notify("auto-apps: 自动解锁 " .. added .. " 个已安装游戏")
	else
		log.info("auto-apps: 无需新增（已在列表 " .. skippedPresent ..
			"，已拥有 " .. skippedOwned .. "）")
	end
end

SLS.registerCallback("SLSsteam::initialized", AutoApps.initialized)

log.info("auto-apps.lua loaded")
