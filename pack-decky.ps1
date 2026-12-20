<#
  打包 Decky 插件为可安装 zip：<插件目录的上一层>\slssteam-decky.zip

  本脚本放在插件目录内部，随插件源码一起纳入 git。
  zip 输出到插件目录的上一层。

  前置要求：两个注入库必须先手工放到 .\bin\
    SLSsteam.so       由 sls-upstream\droiddeck\build.sh 在设备内构建（Android aarch64）
    libsls-shim.so    同上，build.sh 的 shim 目标
  Windows 无法编译这两个文件，只能从设备构建后拷回。

  校验策略（任一不通过即中止，不产出 zip）：
    1) 文件必须存在
    2) 体积不得小于下限（只挡空文件/占位文件/错文件，不限制具体大小，方便随版本更新）
    3) 必须是 aarch64 ELF（魔数 7f454c46 + e_machine=183）
    4) 打包后回验：zip 内条目大小必须与源文件一致

  注意：本文件必须保存为 UTF-8 with BOM，否则 Windows PowerShell 5.1
        会按 GBK 解析中文并报语法错误。
#>
$ErrorActionPreference = 'Stop'

# $PSScriptRoot 就是插件目录（本脚本所在目录）
$src = $PSScriptRoot
if ([string]::IsNullOrEmpty($src)) { $src = 'd:\code\decksteamtools\slssteam-decky' }

$parent = Split-Path -Parent $src
if ([string]::IsNullOrEmpty($parent)) { $parent = $src }

$binDir = Join-Path $src 'bin'
$out    = Join-Path $parent 'slssteam-decky.zip'

# 需要打包的顶层条目（不含 src / node_modules / pnpm-lock）
$items = @('main.py', 'install.sh', 'uninstall.sh', 'toggle.sh',
           'plugin.json', 'package.json', 'config.yaml', 'README.md',
           'auto-apps.lua', 'dist', 'bin')

# 注入库下限：只用于识别明显的坏文件，实际大小随构建变化
#   SLSsteam.so      现约 26 MB，下限 1 MB
#   libsls-shim.so   现约 70 KB，下限 1 KB
$libs = @(
    [pscustomobject]@{ Name = 'SLSsteam.so';      MinSize = 1MB }
    [pscustomobject]@{ Name = 'libsls-shim.so';   MinSize = 1KB }
)

function Read-HeadBytes {
    param([string]$Path, [int]$Count)
    $fs = [IO.File]::OpenRead($Path)
    try {
        $buf = New-Object byte[] $Count
        $read = $fs.Read($buf, 0, $Count)
        if ($read -lt $Count) { return $buf[0..($read - 1)] }
        return $buf
    } finally { $fs.Dispose() }
}

# 校验 ELF 魔数 + e_machine（偏移 18，2 字节小端；AArch64 = 183）
function Test-Aarch64Elf {
    param([string]$Path)
    $b = Read-HeadBytes -Path $Path -Count 20
    if ($null -eq $b -or $b.Length -lt 20) { return '文件过短，不是有效 ELF' }
    $magic = ($b[0..3] | ForEach-Object { $_.ToString('x2') }) -join ''
    if ($magic -ne '7f454c46') { return "非 ELF 文件（前4字节=$magic）" }
    $machine = [int]$b[18] + [int]$b[19] * 256
    if ($machine -ne 183) { return "架构不符：e_machine=$machine，aarch64 应为 183" }
    return ''
}

# ---------------------------------------------------------------
# 1) 校验两个 .so
# ---------------------------------------------------------------
Write-Output '=== 检查注入库 ==='
$sizes = @{}
foreach ($l in $libs) {
    $p = Join-Path $binDir $l.Name

    if (-not (Test-Path -LiteralPath $p)) {
        Write-Output ''
        Write-Output ("ERROR: 缺少 {0}" -f $p)
        Write-Output '请先把该文件放到插件 bin\ 目录（在设备内跑 sls-upstream\droiddeck\build.sh 后拷回）：'
        Write-Output ("    {0}" -f $p)
        exit 1
    }

    $f = Get-Item -LiteralPath $p
    if ($f.Length -lt $l.MinSize) {
        Write-Output ''
        Write-Output ("ERROR: {0} 体积异常，拒绝打包" -f $l.Name)
        Write-Output ("    实际 {0:N0} 字节，下限 {1:N0} 字节（可能是空文件或占位文件）" -f $f.Length, $l.MinSize)
        exit 1
    }

    $why = Test-Aarch64Elf -Path $p
    if ($why -ne '') {
        Write-Output ''
        Write-Output ("ERROR: {0} 校验失败：{1}" -f $l.Name, $why)
        exit 1
    }

    $sizes[$l.Name] = $f.Length
    Write-Output ("  OK   {0,-18} {1,12:N0} 字节   {2}   aarch64 ELF" -f $l.Name, $f.Length, $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
}

# ---------------------------------------------------------------
# 2) 暂存并压缩
# ---------------------------------------------------------------
$stage = Join-Path $env:TEMP ('decky-stage-' + [guid]::NewGuid().ToString('N'))
$dst   = Join-Path $stage 'slssteam-decky'
New-Item -ItemType Directory -Path $dst -Force | Out-Null

$skipped = @()
foreach ($n in $items) {
    $p = Join-Path $src $n
    if (Test-Path -LiteralPath $p) {
        Copy-Item -LiteralPath $p -Destination $dst -Recurse -Force
    } else {
        $skipped += $n
    }
}
if ($skipped.Count -gt 0) {
    Write-Output ''
    Write-Output ('提示：以下条目不存在，已跳过（config.yaml 缺失时 install.sh 会生成最小配置）: ' + ($skipped -join ', '))
}

Write-Output ''
Write-Output '=== 包内文件 ==='
Get-ChildItem -Recurse -File $dst |
    ForEach-Object { '{0,-40} {1,10}' -f $_.FullName.Substring($dst.Length + 1), $_.Length }

Add-Type -AssemblyName System.IO.Compression.FileSystem
if (Test-Path -LiteralPath $out) { Remove-Item -LiteralPath $out -Force }
# 用 Compress-Archive，与已验证可用的 wrapper 时代包（ORIGIN\slssteam-decky.zip）一致：
#   create_system=0(FAT)、create_version=20、extract_version=20、无目录条目、store/deflate 混合。
# 已用 Python zipfile 确认 zip 内真实路径是正斜杠（slssteam-decky/config.yaml），符合 ZIP 规范。
# 不要用 PowerShell 的 ZipArchiveEntry.FullName 判断：.NET Framework 读取时会把 "/" 改显示成 "\"。
Compress-Archive -Path $dst -DestinationPath $out -Force
Remove-Item -Recurse -Force $stage

# ---------------------------------------------------------------
# 3) 回验 zip：两个 .so 必须在包内，且大小与源文件一致
# ---------------------------------------------------------------
Write-Output ''
Write-Output '=== 回验 zip ==='
$zip = [IO.Compression.ZipFile]::OpenRead($out)
try {
    foreach ($l in $libs) {
        $want = "slssteam-decky/bin/$($l.Name)"
        # .NET Framework 下 FullName 返回反斜杠，这里先归一化再比较
        $entry = $zip.Entries | Where-Object { ($_.FullName -replace '\\', '/') -eq $want }
        if ($null -eq $entry) {
            Write-Output ("  ERROR: zip 内缺少 bin/{0}" -f $l.Name)
            exit 1
        }
        if ($entry.Length -ne $sizes[$l.Name]) {
            Write-Output ("  ERROR: zip 内 bin/{0} 大小与源文件不一致：{1} != {2}" -f $l.Name, $entry.Length, $sizes[$l.Name])
            exit 1
        }
        Write-Output ("  OK   bin/{0}  {1:N0} 字节" -f $l.Name, $entry.Length)
    }
} finally { $zip.Dispose() }

$i = Get-Item -LiteralPath $out
Write-Output ''
Write-Output '=== 产物 ==='
Write-Output ('路径   : {0}' -f $i.FullName)
Write-Output ('大小   : {0:N0} 字节 ({1:N2} MB)' -f $i.Length, ($i.Length / 1MB))
Write-Output ('SHA256 : {0}' -f (Get-FileHash -LiteralPath $out -Algorithm SHA256).Hash)
