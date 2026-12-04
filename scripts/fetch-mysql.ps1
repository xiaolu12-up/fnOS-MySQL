<#
.SYNOPSIS
    下载并解包 MySQL 社区版 Linux 通用二进制到应用包目录 fnmysql/app/mysql。

.DESCRIPTION
    飞牛 fnOS 官方没有提供 MySQL 运行时（文档中的运行时环境仅有 Python / Node.js / Java，
    中间件服务仅有 Redis / MinIO / RabbitMQ），因此本应用把 MySQL 官方 tarball 一并打包。
    本脚本只负责下载与解包，不执行包内任何程序。

.PARAMETER Version
    MySQL 版本号（当前可用：26.10.0.1）。Oracle 已改用日历版本号，CDN 目录按
    主次版本划分（26.10.0.1 -> MySQL-26.10）。请在发布前核对安全公告。

.PARAMETER Arch
    x86 对应 x86_64，arm 对应 aarch64。一个应用包只能包含一种架构，
    脚本会同步修改 manifest 的 platform 字段。

.PARAMETER Tarball
    可选。指定本地已下载的 .tar.xz，跳过下载（适用于内网构建）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts/fetch-mysql.ps1 -Version 26.10.0.1 -Arch x86
#>
[CmdletBinding()]
param(
    [string]$Version = "26.10.0.1",
    [ValidateSet("x86", "arm")]
    [string]$Arch = "x86",
    [string]$Tarball = ""
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$vendorDir = Join-Path $root "_vendor"
$packApp = Join-Path $root "fnmysql\app"
$targetDir = Join-Path $packApp "mysql"

$platform = if ($Arch -eq "arm") { "aarch64" } else { "x86_64" }
$baseName = "mysql-$Version-linux-glibc2.28-$platform"
# CDN 目录按主次版本划分，例如 26.10.0.1 -> MySQL-26.10
$versionParts = @($Version -split '\.')
if ($versionParts.Count -lt 2) { throw "版本号需要形如 26.10.0.1，当前值：$Version" }
$cdnFolder = "MySQL-$($versionParts[0]).$($versionParts[1])"

New-Item -ItemType Directory -Force -Path $vendorDir | Out-Null

# 返回下载后的文件路径；下载失败抛错
function Get-MySqlArchive([string[]]$Urls, [string]$FileName) {
    $outFile = Join-Path $vendorDir $FileName
    foreach ($url in @($Urls)) {
        Write-Host "下载 $url"
        # -C - 支持断点续传；--retry 处理 CDN 偶发重置
        & curl.exe -L --fail --retry 5 --retry-all-errors --retry-delay 3 `
            --connect-timeout 20 -C - -o $outFile $url
        if ($LASTEXITCODE -eq 0 -and (Test-Path $outFile)) {
            $len = (Get-Item $outFile).Length
            if ($len -gt 1MB) {
                Write-Host "完成：$([math]::Round($len / 1MB, 1)) MB"
                return $outFile
            }
        }
        Write-Warning "下载失败或文件过小，尝试下一个地址"
    }
    throw "无法下载 MySQL $Version（$platform）。请确认版本号存在，或用 -Tarball 指定本地文件。"
}

if ($Tarball -ne "") {
    if (-not (Test-Path $Tarball)) { throw "指定的 tarball 不存在：$Tarball" }
    $archive = (Resolve-Path $Tarball).Path
}
else {
    # minimal 包不含调试符号与文档，体积约为完整包的十分之一，优先使用
    # 注意：aarch64 目前没有 minimal 包，会回退到完整包（约 1.1GB）
    $urls = @(
        "https://cdn.mysql.com/Downloads/$cdnFolder/$baseName-minimal.tar.xz",
        "https://cdn.mysql.com/Downloads/$cdnFolder/$baseName.tar.xz"
    )
    $archive = Get-MySqlArchive -Urls $urls -FileName "$baseName.tar.xz"
}

Write-Host "解包 $(Split-Path -Leaf $archive)"
$extractRoot = Join-Path $vendorDir "extract-$Arch"
if (Test-Path $extractRoot) { Remove-Item -Recurse -Force $extractRoot }
New-Item -ItemType Directory -Force -Path $extractRoot | Out-Null

& tar.exe -xf $archive -C $extractRoot 2>$null
if ($LASTEXITCODE -ne 0) {
    Write-Warning "tar.exe 解包未完全成功（通常是符号链接权限问题），改用 Python 解包器重试"
    Remove-Item -Recurse -Force $extractRoot -ErrorAction SilentlyContinue
    New-Item -ItemType Directory -Force -Path $extractRoot | Out-Null
    $python = Get-Command python -ErrorAction SilentlyContinue
    if ($null -eq $python) {
        throw "解包失败：Windows 需要 Python 3 才能把 MySQL 包内的符号链接实体化。请安装 Python 后重试。"
    }
    & $python.Source -I (Join-Path $root "scripts\extract-mysql.py") $archive $extractRoot
    if ($LASTEXITCODE -ne 0) { throw "解包失败：$archive" }
}

$entries = @(Get-ChildItem -Path $extractRoot -Directory)
if ($entries.Count -eq 0) { throw "解包结果为空，压缩包可能不完整" }

if (Test-Path $targetDir) { Remove-Item -Recurse -Force $targetDir }
New-Item -ItemType Directory -Force -Path $packApp | Out-Null
Move-Item -Path $entries[0].FullName -Destination $targetDir

# 精简体积：运行期不需要的目录
foreach ($trim in @("include", "man", "docs", "support-files", "lib\pkgconfig")) {
    $p = Join-Path $targetDir $trim
    if (Test-Path $p) { Remove-Item -Recurse -Force $p }
}

# 分发 GPL 二进制需随包提供许可证文本
$licenses = @(Get-ChildItem -Path $targetDir -Filter "LICENSE*" -File)
if ($licenses.Count -eq 0) {
    Write-Warning "未在压缩包中找到 LICENSE 文件，发布前请手动补充 MySQL 的 GPLv2 许可证文本"
}

# 同步 manifest 的 platform，避免声明与二进制架构不一致；用无 BOM 写入
$manifestPath = Join-Path $root "fnmysql\manifest"
$manifest = [System.IO.File]::ReadAllText($manifestPath)
$manifest = [regex]::Replace($manifest, "(?m)^platform=.*$", "platform=$Arch")
[System.IO.File]::WriteAllText($manifestPath, $manifest, (New-Object System.Text.UTF8Encoding($false)))

$totalBytes = (Get-ChildItem -Recurse -File $targetDir | Measure-Object -Property Length -Sum).Sum
$sizeMb = [math]::Round($totalBytes / 1MB, 1)
Write-Host ""
Write-Host "完成：$targetDir"
Write-Host "解包后体积约 $sizeMb MB，manifest.platform 已设为 $Arch"
Write-Host "下一步：powershell -ExecutionPolicy Bypass -File scripts/build.ps1"