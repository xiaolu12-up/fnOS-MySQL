<#
.SYNOPSIS
    下载 MySQL 社区版 Linux 通用二进制，并以 mysql.tar.xz 放入应用包目录 fnmysql/app。

.DESCRIPTION
    飞牛 fnOS 官方没有提供 MySQL 运行时（文档中的运行时环境仅有 Python / Node.js / Java，
    中间件服务仅有 Redis / MinIO / RabbitMQ），因此本应用把 MySQL 官方 tarball 一并打包。
    本脚本只负责下载与校验，不执行包内任何程序；官方 tar.xz 完整保留，安装时由
    cmd/install_callback 解压到应用目录的 mysql/ 下。

.PARAMETER Version
    MySQL 版本号（当前可用：8.4.13，属于 8.4 LTS 系列）。Oracle 已改用日历版本号，
    新版本见 MySQL 26.x；本工程固定使用 8.4 LTS。CDN 目录按主次版本划分
    （8.4.13 -> MySQL-8.4）。请在发布前核对安全公告。

.PARAMETER Arch
    x86 对应 x86_64，arm 对应 aarch64。一个应用包只能包含一种架构，
    脚本会同步修改 manifest 的 platform 字段。

.PARAMETER Tarball
    可选。指定本地已下载的 .tar.xz，跳过下载（适用于内网构建）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts/fetch-mysql.ps1 -Version 8.4.13 -Arch x86
#>
[CmdletBinding()]
param(
    [string]$Version = "8.4.13",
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
# CDN 目录按主次版本划分，例如 8.4.13 -> MySQL-8.4
$versionParts = @($Version -split '\.')
if ($versionParts.Count -lt 2) { throw "版本号需要形如 8.4.13，当前值：$Version" }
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

# 完整保留官方二进制：直接把官方 tar.xz 随包分发，安装时由 install_callback
# 解压到 ${APPDEST}/mysql。不经过 Windows 解包与重压，文件内容、权限位和
# 符号链接与官方包完全一致，安装包体积也最小（xz 已是最优压缩）。
$archiveOut = Join-Path $packApp "mysql.tar.xz"
if (Test-Path $targetDir) { Remove-Item -Recurse -Force $targetDir }
New-Item -ItemType Directory -Force -Path $packApp | Out-Null
Copy-Item -Path $archive -Destination $archiveOut -Force

# 校验归档可读且确实包含 mysqld 与许可证
# 用 Windows 自带的 bsdtar（System32），避免 PATH 里的 GNU tar 把 "C:\..." 当远程主机
$tarExe = Join-Path $env:SystemRoot "System32\tar.exe"
if (-not (Test-Path $tarExe)) { $tarExe = "tar.exe" }
$listing = & $tarExe -tJf $archiveOut 2>&1
if ($LASTEXITCODE -ne 0) { throw "MySQL 归档无法读取：$archiveOut" }
if (-not ($listing -match '/bin/mysqld$')) {
    throw "MySQL 归档中未找到 bin/mysqld：$archiveOut"
}
if (-not ($listing -match '/LICENSE$')) {
    Write-Warning "未在压缩包中找到 LICENSE 文件，发布前请手动补充 MySQL 的 GPLv2 许可证文本"
}

# 同步 manifest 的 platform，避免声明与二进制架构不一致；用无 BOM 写入
$manifestPath = Join-Path $root "fnmysql\manifest"
$manifest = [System.IO.File]::ReadAllText($manifestPath)
$manifest = [regex]::Replace($manifest, "(?m)^platform=.*$", "platform=$Arch")
[System.IO.File]::WriteAllText($manifestPath, $manifest, (New-Object System.Text.UTF8Encoding($false)))

$archiveMb = [math]::Round((Get-Item $archiveOut).Length / 1MB, 1)
Write-Host ""
Write-Host "完成：$archiveOut"
Write-Host "归档体积约 $archiveMb MB，manifest.platform 已设为 $Arch"
Write-Host "安装时由 cmd/install_callback 解压到 APPDEST/mysql"
Write-Host "下一步：powershell -ExecutionPolicy Bypass -File scripts/build.ps1"