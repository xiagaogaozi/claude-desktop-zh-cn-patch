[CmdletBinding()]
param(
    [switch]$PauseAtEnd
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$script:Root = Split-Path -Parent $PSCommandPath
$script:BackupRoot = Join-Path $script:Root "backup"
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

function Test-IsAdministrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Ensure-Administrator {
    if (Test-IsAdministrator) { return }
    $args = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", "`"$PSCommandPath`"")
    if ($PauseAtEnd) { $args += "-PauseAtEnd" }
    Start-Process -FilePath "powershell.exe" -Verb RunAs -ArgumentList $args | Out-Null
    exit
}

function Wait-BeforeExit {
    if ($PauseAtEnd) {
        Write-Host ""
        [void](Read-Host "按回车关闭窗口")
    }
}

function Write-Utf8File {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Content
    )
    $parent = Split-Path -Parent $Path
    if ($parent) { [System.IO.Directory]::CreateDirectory($parent) | Out-Null }
    [System.IO.File]::WriteAllText($Path, $Content, $script:Utf8NoBom)
}

function Find-ClaudePath {
    try {
        $pkg = Get-AppxPackage -Name Claude -ErrorAction Stop |
            Sort-Object Version -Descending |
            Select-Object -First 1
        if ($pkg -and $pkg.InstallLocation -and (Test-Path -LiteralPath $pkg.InstallLocation)) {
            return $pkg.InstallLocation
        }
    }
    catch {}

    $windowsApps = Join-Path ${env:ProgramFiles} "WindowsApps"
    if (Test-Path -LiteralPath $windowsApps) {
        $candidate = Get-ChildItem -LiteralPath $windowsApps -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like "Claude_*__pzs8sxrjxfjjc" } |
            Sort-Object Name -Descending |
            Select-Object -First 1
        if ($candidate) { return $candidate.FullName }
    }

    return $null
}

function Assert-ClaudeClosed {
    $running = Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -ieq "Claude" -or $_.ProcessName -ieq "claude" }
    if ($running) {
        throw "检测到 Claude 还在运行。请完全退出 Claude 后再卸载。"
    }
}

function Grant-WriteAccess {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        $item = Get-Item -LiteralPath $Path -ErrorAction Stop
        $takeownArgs = @("/f", $Path, "/a")
        if ($item.PSIsContainer) { $takeownArgs += @("/r", "/d", "Y") }
        & takeown.exe @takeownArgs | Out-Null

        $user = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        if ($item.PSIsContainer) {
            & icacls.exe $Path "/grant" "${user}:(OI)(CI)F" "/t" "/c" | Out-Null
        }
        else {
            & icacls.exe $Path "/grant" "${user}:F" "/c" | Out-Null
        }
    }
    catch {
        Write-Host "  [警告] 权限处理失败: $Path" -ForegroundColor Yellow
    }
}

function Restore-Backup {
    param([Parameter(Mandatory = $true)][string]$Target)
    $backup = Join-Path $script:BackupRoot (Split-Path $Target -Leaf)
    if (-not (Test-Path -LiteralPath $backup -PathType Leaf)) {
        Write-Host "  [跳过] 没有备份: $backup" -ForegroundColor Yellow
        return
    }
    $parent = Split-Path -Parent $Target
    Grant-WriteAccess -Path $parent
    if (Test-Path -LiteralPath $Target -PathType Leaf) { Grant-WriteAccess -Path $Target }
    Copy-Item -LiteralPath $backup -Destination $Target -Force
    Write-Host "  已恢复: $(Split-Path $Target -Leaf)"
}

function Remove-TranslationFile {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        Grant-WriteAccess -Path $Path
        Remove-Item -LiteralPath $Path -Force
        Write-Host "  已删除: $Path"
    }
}

function Set-ClaudeLocale {
    param([Parameter(Mandatory = $true)][string]$Locale)
    $paths = @(
        (Join-Path ${env:LOCALAPPDATA} "Claude\config.json"),
        (Join-Path ${env:LOCALAPPDATA} "Claude-3p\config.json"),
        (Join-Path ${env:LOCALAPPDATA} "Packages\Claude_pzs8sxrjxfjjc\LocalCache\Roaming\Claude\config.json"),
        (Join-Path ${env:LOCALAPPDATA} "Packages\Claude_pzs8sxrjxfjjc\LocalCache\Roaming\Claude-3p\config.json")
    )
    foreach ($path in $paths) {
        try {
            if (Test-Path -LiteralPath $path -PathType Leaf) {
                $config = (Get-Content -LiteralPath $path -Raw -Encoding UTF8) | ConvertFrom-Json
            }
            else {
                $config = [pscustomobject]@{}
            }
            if ($config.PSObject.Properties.Name -contains "locale") {
                $config.locale = $Locale
            }
            else {
                $config | Add-Member -NotePropertyName "locale" -NotePropertyValue $Locale
            }
            Write-Utf8File -Path $path -Content ($config | ConvertTo-Json -Depth 100)
        }
        catch {
            Write-Host "  [警告] 配置更新失败: $path" -ForegroundColor Yellow
        }
    }
}

function Clear-ClaudeCaches {
    $cacheRoots = @(
        (Join-Path ${env:LOCALAPPDATA} "Claude-3p\Cache"),
        (Join-Path ${env:LOCALAPPDATA} "Claude-3p\Code Cache"),
        (Join-Path ${env:LOCALAPPDATA} "Claude-3p\GPUCache"),
        (Join-Path ${env:LOCALAPPDATA} "Packages\Claude_pzs8sxrjxfjjc\LocalCache\Roaming\Claude-3p\Cache"),
        (Join-Path ${env:LOCALAPPDATA} "Packages\Claude_pzs8sxrjxfjjc\LocalCache\Roaming\Claude-3p\Code Cache"),
        (Join-Path ${env:LOCALAPPDATA} "Packages\Claude_pzs8sxrjxfjjc\LocalCache\Roaming\Claude-3p\GPUCache")
    )
    foreach ($cache in $cacheRoots) {
        if (Test-Path -LiteralPath $cache) {
            Remove-Item -LiteralPath $cache -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Uninstall-Patch {
    Write-Host ""
    Write-Host "=== Claude Desktop 中文补丁卸载 ==="
    Write-Host ""

    Assert-ClaudeClosed

    $claudePath = Find-ClaudePath
    if (-not $claudePath) { throw "未检测到 Claude Desktop。" }

    $resourcesPath = Join-Path $claudePath "app\resources"
    $assetsPath = Join-Path $resourcesPath "ion-dist\assets\v1"
    if (-not (Test-Path -LiteralPath $resourcesPath -PathType Container)) {
        throw "未找到 Claude resources 目录: $resourcesPath"
    }

    Write-Host "[1/4] 删除中文翻译文件"
    Remove-TranslationFile -Path (Join-Path $resourcesPath "ion-dist\i18n\zh-CN.json")
    Remove-TranslationFile -Path (Join-Path $resourcesPath "zh-CN.json")
    Remove-TranslationFile -Path (Join-Path $resourcesPath "ion-dist\i18n\statsig\zh-CN.json")

    Write-Host "[2/4] 恢复备份 JS"
    Restore-Backup -Target (Join-Path $assetsPath "index-BTwmnvbq.js")
    Restore-Backup -Target (Join-Path $assetsPath "cc3d7c553-C-OtCldM.js")
    Restore-Backup -Target (Join-Path $assetsPath "c1b9abf13-DyjhCwtn.js")

    Write-Host "[3/4] 切回英文"
    Set-ClaudeLocale -Locale "en-US"

    Write-Host "[4/4] 清理缓存"
    Clear-ClaudeCaches

    Write-Host ""
    Write-Host "卸载完成。现在重新打开 Claude Desktop 即可。"
}

Ensure-Administrator

$exitCode = 0
try {
    Uninstall-Patch
}
catch {
    Write-Host ""
    Write-Host "[错误] $($_.Exception.Message)" -ForegroundColor Red
    $exitCode = 1
}
finally {
    Wait-BeforeExit
}

exit $exitCode


