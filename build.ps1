<#
.SYNOPSIS
  一键构建 new-api：前端产物 -> 版本注入 -> 交叉编译 -> 产物校验。

.DESCRIPTION
  解决三个反复踩的坑：
    1. 忘记先构建 web/dist，导致 //go:embed web/dist 编译失败；
    2. 忘记 -X common.Version，二进制里永远是 v0.0.0；
    3. 忘记给前端注入 VITE_REACT_APP_VERSION，dist 的 build-id 里没有版本。
  构建完成后会自动扫描 buildinfo 校验，校验不过直接以非 0 退出。

.PARAMETER Version
  版本号，如 1.2.0。省略时依次取 VERSION 文件、git describe。

.PARAMETER Target
  目标系统，默认 linux（部署目标）。

.PARAMETER Arch
  目标架构，默认 amd64；ARM 服务器用 arm64。

.PARAMETER SkipFrontend
  跳过前端构建，复用现有 web/dist（只改后端时用，快很多）。

.PARAMETER SkipInstall
  跳过 bun install（依赖没变化时用）。

.EXAMPLE
  .\build.ps1 -Version 1.2.0

.EXAMPLE
  .\build.ps1 -Version 1.2.0 -Arch arm64

.EXAMPLE
  .\build.ps1 -Version 1.2.0 -SkipFrontend
#>
[CmdletBinding()]
param(
    [string]$Version,
    [ValidateSet('linux', 'windows', 'darwin')][string]$Target = 'linux',
    [ValidateSet('amd64', 'arm64')][string]$Arch = 'amd64',
    [switch]$SkipFrontend,
    [switch]$SkipInstall,
    [string]$OutputDir = 'build'
)

$ErrorActionPreference = 'Stop'
Set-Location $PSScriptRoot

function Write-Step($msg) { Write-Host "`n=== $msg ===" -ForegroundColor Cyan }
function Write-Ok($msg) { Write-Host "  [ok] $msg" -ForegroundColor Green }
function Fail($msg) {
    Write-Host "`n[FAIL] $msg" -ForegroundColor Red
    exit 1
}

# ---------------------------------------------------------------- 1. 版本号
Write-Step '1/5 解析版本号'

if (-not $Version) {
    $versionFile = Join-Path $PSScriptRoot 'VERSION'
    if ((Test-Path $versionFile) -and (Get-Item $versionFile).Length -gt 0) {
        $Version = (Get-Content $versionFile -Raw).Trim()
    }
}
if (-not $Version) {
    $Version = (git describe --tags --always --dirty 2>$null | Out-String).Trim()
}
if (-not $Version) {
    Fail '无法确定版本号。请显式指定，例如：.\build.ps1 -Version 1.2.0'
}
if ($Version -notmatch '^[0-9A-Za-z][0-9A-Za-z._+-]*$') {
    Fail "版本号 '$Version' 含非法字符，只允许字母、数字和 . _ + -"
}
Write-Ok "版本号: $Version"

# ---------------------------------------------------------------- 2. 前端
Write-Step '2/5 构建前端 (web/dist)'

if ($SkipFrontend) {
    Write-Host '  跳过（-SkipFrontend）'
} else {
    if (-not (Get-Command bun -ErrorAction SilentlyContinue)) {
        Fail '未找到 bun。安装：npm i -g bun@1.4.4'
    }
    Push-Location (Join-Path $PSScriptRoot 'web')
    try {
        # 前端构建期版本（dist 的 build-id），与后端版本保持一致
        $env:VITE_REACT_APP_VERSION = $Version
        if (-not $SkipInstall) {
            bun install
            if ($LASTEXITCODE -ne 0) { Fail "bun install 失败（exit $LASTEXITCODE）" }
            Write-Ok 'bun install 完成'
        }
        bun run build
        if ($LASTEXITCODE -ne 0) { Fail "bun run build 失败（exit $LASTEXITCODE）" }
        Write-Ok "bun run build 完成（VITE_REACT_APP_VERSION=$Version）"
    } finally {
        Remove-Item Env:VITE_REACT_APP_VERSION -ErrorAction SilentlyContinue
        Pop-Location
    }
}

$distIndex = Join-Path $PSScriptRoot 'web\dist\index.html'
if (-not (Test-Path $distIndex)) {
    Fail 'web/dist/index.html 不存在。//go:embed web/dist 需要真实前端产物，请先构建前端（去掉 -SkipFrontend）。'
}
$distSizeMb = ((Get-ChildItem (Join-Path $PSScriptRoot 'web\dist') -Recurse -File | Measure-Object Length -Sum).Sum / 1MB)
Write-Ok ('web/dist 就绪，{0:N1} MB' -f $distSizeMb)

# ---------------------------------------------------------------- 3. 编译
Write-Step "3/5 交叉编译 $Target/$Arch"

if (-not (Get-Command go -ErrorAction SilentlyContinue)) { Fail '未找到 go 命令' }
if (-not (Test-Path (Join-Path $PSScriptRoot '.git'))) {
    Write-Warning '当前目录不是 git 仓库根目录，版本号可能不准确'
}

$outDir = Join-Path $PSScriptRoot $OutputDir
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir | Out-Null }

$binaryName = "new-api-$Version"
if ($Target -eq 'windows') { $binaryName = "$binaryName.exe" }
$outFile = Join-Path $outDir $binaryName

$ldVersionPath = 'github.com/QuantumNous/new-api/common.Version'
$ldflags = "-s -w -X $ldVersionPath=$Version"

$savedEnv = @{
    GOOS        = $env:GOOS
    GOARCH      = $env:GOARCH
    CGO_ENABLED = $env:CGO_ENABLED
}
try {
    $env:GOOS = $Target
    $env:GOARCH = $Arch
    $env:CGO_ENABLED = '0'          # 项目无 cgo 依赖（SQLite 走 modernc 纯 Go），可完全静态编译
    Write-Host "  go build -trimpath -tags timetzdata -ldflags `"$ldflags`" -o $binaryName"
    go build -trimpath -tags timetzdata -ldflags $ldflags -o $outFile
    if ($LASTEXITCODE -ne 0) { Fail "go build 失败（exit $LASTEXITCODE）" }
} finally {
    foreach ($key in 'GOOS', 'GOARCH', 'CGO_ENABLED') {
        if ($savedEnv[$key]) { Set-Item "Env:$key" $savedEnv[$key] }
        else { Remove-Item "Env:$key" -ErrorAction SilentlyContinue }
    }
}
Write-Ok '编译完成'

# ---------------------------------------------------------------- 4. 校验
Write-Step '4/5 校验产物'

# 分块扫描二进制中的 ASCII 片段，避免把上百 MB 一次性读进内存
function Test-BinaryContainsText {
    param([string]$Path, [string[]]$Needles)

    $found = [hashtable]::new()
    foreach ($needle in $Needles) { $found[$needle] = $false }
    $remaining = $Needles.Count

    $stream = [IO.File]::OpenRead($Path)
    try {
        $buffer = [byte[]]::new(4MB)
        $carry = [byte[]]::new(0)
        while ($remaining -gt 0) {
            $read = $stream.Read($buffer, 0, $buffer.Length)
            if ($read -le 0) { break }

            $chunk = [byte[]]::new($carry.Length + $read)
            [Array]::Copy($carry, 0, $chunk, 0, $carry.Length)
            [Array]::Copy($buffer, 0, $chunk, $carry.Length, $read)
            $text = [Text.Encoding]::ASCII.GetString($chunk)

            foreach ($needle in $Needles) {
                if (-not $found[$needle] -and $text.IndexOf($needle, [StringComparison]::Ordinal) -ge 0) {
                    $found[$needle] = $true
                    $remaining--
                }
            }

            # 保留尾部，防止目标串被分块边界截断
            $keep = [Math]::Min(256, $chunk.Length)
            $carry = [byte[]]::new($keep)
            [Array]::Copy($chunk, $chunk.Length - $keep, $carry, 0, $keep)
        }
    } finally {
        $stream.Close()
    }

    return $found
}

# 4.1 构建参数（这些会写进 buildinfo）
$buildSettings = @(
    "GOOS=$Target",
    "GOARCH=$Arch",
    'CGO_ENABLED=0',
    '-tags=timetzdata',
    '-trimpath=true'
)
$settingsFound = Test-BinaryContainsText -Path $outFile -Needles $buildSettings

$missing = @()
foreach ($item in $buildSettings) {
    if ($settingsFound[$item]) { Write-Ok "buildinfo 含 $item" }
    else { $missing += $item }
}
if ($missing.Count -gt 0) {
    Fail ("buildinfo 校验失败，缺少：" + ($missing -join '、') + "。产物不可用于发布。")
}

# 4.2 -X 的目标包路径必须真实存在：路径写错时 -X 静默失效，编译不报错
$resolvedCommonPath = (go list -f '{{.ImportPath}}' ./common | Out-String).Trim()
$resolvedSymbol = "$resolvedCommonPath.Version"
if ($resolvedSymbol -ne $ldVersionPath) {
    Fail "common.Version 的实际符号为 $resolvedSymbol，与 -X 使用的 $ldVersionPath 不一致，版本注入会失效"
}
Write-Ok "-X 目标符号有效: $ldVersionPath"

# 4.3 版本字面量必须存在于产物中
#     注意：ldflags 带 -s 时 Go 不会把 -ldflags 写进 buildinfo（Go 1.26 实测），
#     因此这里用「版本字面量 + 符号路径 + 同平台实跑」三重校验，而不是查 -ldflags。
$versionFound = Test-BinaryContainsText -Path $outFile -Needles @($Version)
if (-not $versionFound[$Version]) {
    Fail "产物中找不到版本字面量 $Version，-X 注入很可能未生效"
}
Write-Ok "产物内含版本字面量: $Version"

# 4.4 目标平台能在本机执行时，实跑 --version 做最终确认
if ($Target -eq 'windows') {
    Push-Location $env:TEMP      # 避开仓库根目录的 .env：运行期 VERSION 会覆盖编译注入值
    try {
        $actualVersion = (& $outFile --version | Out-String).Trim()
    } finally {
        Pop-Location
    }
    if ($actualVersion -ne $Version) {
        Fail "实跑 --version 得到 '$actualVersion'，期望 '$Version'"
    }
    Write-Ok "实跑 --version 校验通过: $actualVersion"
} else {
    Write-Host "  [note] $Target 产物无法在本机执行；部署后可用 ./new-api --version 复核（注意 server 侧 .env 的 VERSION 会覆盖注入值）。" -ForegroundColor Yellow
}

# ---------------------------------------------------------------- 5. 汇总
Write-Step '5/5 完成'

$fileInfo = Get-Item $outFile
$hash = (Get-FileHash $outFile -Algorithm SHA256).Hash
Write-Host ''
Write-Host ("  产物 : " + $fileInfo.FullName)
Write-Host ("  大小 : {0:N1} MB" -f ($fileInfo.Length / 1MB))
Write-Host ("  SHA256: " + $hash)
Write-Host ''
if ($Target -eq 'windows') {
    Write-Host '  windows 产物仅用于本机验证；部署目标通常是 linux（用 -Target linux）。'
} else {
    Write-Host '  部署（示例，路径按你的环境改）：'
    Write-Host ("    scp `"$outFile`" user@server:/opt/new-api/new-api")
    Write-Host '    ssh user@server "chmod +x /opt/new-api/new-api"   # 然后用你自己的守护方式重启（systemd / 宝塔）'
}
Write-Host ''
Write-Host '  提醒：server 侧 .env 的 VERSION 会覆盖编译注入值（common/init.go:35），请保持两处一致。'
Write-Host '       前端顶栏版本读的就是 /api/status 的 version 字段，无需重建前端即可刷新。'
