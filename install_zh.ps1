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
        throw "检测到 Claude 还在运行。请完全退出 Claude 后再安装。"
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

function Backup-File {
    param([Parameter(Mandatory = $true)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return }
    [System.IO.Directory]::CreateDirectory($script:BackupRoot) | Out-Null
    $backupPath = Join-Path $script:BackupRoot (Split-Path $Path -Leaf)
    if (-not (Test-Path -LiteralPath $backupPath -PathType Leaf)) {
        Copy-Item -LiteralPath $Path -Destination $backupPath -Force
    }
}

function Copy-PatchFile {
    param(
        [Parameter(Mandatory = $true)][string]$Source,
        [Parameter(Mandatory = $true)][string]$Target
    )
    if (-not (Test-Path -LiteralPath $Source -PathType Leaf)) {
        throw "补丁包缺少文件: $Source"
    }
    $parent = Split-Path -Parent $Target
    [System.IO.Directory]::CreateDirectory($parent) | Out-Null
    Grant-WriteAccess -Path $parent
    if (Test-Path -LiteralPath $Target -PathType Leaf) {
        Grant-WriteAccess -Path $Target
    }
    Copy-Item -LiteralPath $Source -Destination $Target -Force
}

function Apply-Replacements {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][array]$Replacements
    )
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        Write-Host "  [跳过] 未找到: $Path" -ForegroundColor Yellow
        return
    }

    Backup-File -Path $Path
    Grant-WriteAccess -Path $Path

    $content = [System.IO.File]::ReadAllText($Path)
    $changed = 0
    foreach ($pair in $Replacements) {
        $old = [string]$pair[0]
        $new = [string]$pair[1]
        if ($content.Contains($old)) {
            $content = $content.Replace($old, $new)
            $changed++
        }
    }

    if ($changed -gt 0) {
        Write-Utf8File -Path $Path -Content $content
    }
    Write-Host "  $([System.IO.Path]::GetFileName($Path)): $changed"
}

function Patch-LanguageRegistration {
    param([Parameter(Mandatory = $true)][string]$IndexPath)
    if (-not (Test-Path -LiteralPath $IndexPath -PathType Leaf)) { return }
    Backup-File -Path $IndexPath
    Grant-WriteAccess -Path $IndexPath

    $content = [System.IO.File]::ReadAllText($IndexPath)
    if ($content.Contains('"zh-CN"')) {
        Write-Host "  已注册 zh-CN"
        return
    }

    $exactOld = '["en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID"]'
    $exactNew = '["en-US","de-DE","fr-FR","ko-KR","ja-JP","es-419","es-ES","it-IT","hi-IN","pt-BR","id-ID","zh-CN"]'
    if ($content.Contains($exactOld)) {
        $content = $content.Replace($exactOld, $exactNew)
        Write-Utf8File -Path $IndexPath -Content $content
        Write-Host "  已注册 zh-CN"
        return
    }

    $regex = [regex]'((?:\w+)=\["en-US"(?:,"[^"]+")+)\]'
    $newContent = $regex.Replace($content, '$1,"zh-CN"]', 1)
    if ($newContent -ne $content) {
        Write-Utf8File -Path $IndexPath -Content $newContent
        Write-Host "  已注册 zh-CN"
    }
    else {
        Write-Host "  [警告] 未找到语言列表，可能需要更新补丁脚本" -ForegroundColor Yellow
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

function Install-Patch {
    Write-Host ""
    Write-Host "=== Claude Desktop 中文补丁安装 ==="
    Write-Host ""

    Assert-ClaudeClosed

    $claudePath = Find-ClaudePath
    if (-not $claudePath) { throw "未检测到 Claude Desktop。" }

    $resourcesPath = Join-Path $claudePath "app\resources"
    $assetsPath = Join-Path $resourcesPath "ion-dist\assets\v1"
    if (-not (Test-Path -LiteralPath $resourcesPath -PathType Container)) {
        throw "未找到 Claude resources 目录: $resourcesPath"
    }

    $indexPath = Join-Path $assetsPath "index-BTwmnvbq.js"
    $sidebarPath = Join-Path $assetsPath "cc3d7c553-C-OtCldM.js"
    $projectsPath = Join-Path $assetsPath "c1b9abf13-DyjhCwtn.js"

    Write-Host "[1/5] 写入翻译资源"
    Copy-PatchFile -Source (Join-Path $script:Root "resources\ion-dist\zh-CN.json") -Target (Join-Path $resourcesPath "ion-dist\i18n\zh-CN.json")
    Copy-PatchFile -Source (Join-Path $script:Root "resources\desktop-shell\zh-CN.json") -Target (Join-Path $resourcesPath "zh-CN.json")
    Copy-PatchFile -Source (Join-Path $script:Root "resources\statsig\zh-CN.json") -Target (Join-Path $resourcesPath "ion-dist\i18n\statsig\zh-CN.json")

    Write-Host "[2/5] 注册中文语言"
    Patch-LanguageRegistration -IndexPath $indexPath

    Write-Host "[3/5] 修补硬编码文字"
    Apply-Replacements -Path $sidebarPath -Replacements @(
        @('Nd={code:"New session",cowork:"New task"}', 'Nd={code:"新建会话",cowork:"新建任务"}'),
        @('$f={chat:"New chat",cowork:"New task",code:"New session"}', '$f={chat:"新建聊天",cowork:"新建任务",code:"新建会话"}'),
        @('label:"Projects"', 'label:"项目"'),
        @('label:"Scheduled"', 'label:"计划任务"'),
        @('label:"Live artifacts"', 'label:"实时构件"'),
        @('label:"Customize"', 'label:"自定义"'),
        @('label:"Routines"', 'label:"例程"')
    )

    Apply-Replacements -Path $indexPath -Replacements @(
        @('"Scheduled tasks"', '"计划任务"'),
        @('"Run tasks on a schedule or whenever you need them. Type /schedule in any existing task to set one up."', '"按计划或在需要时运行任务。在任何现有任务中输入 /schedule 即可创建。"'),
        @('"Run tasks on a schedule or whenever you need them. Type /schedule in any session to set one up."', '"按计划或在需要时运行任务。在任意会话中输入 /schedule 即可创建。"'),
        @('"New task"', '"新建任务"'),
        @('"Create your first scheduled task"', '"创建你的第一个计划任务"'),
        @('label:"Daily brief"', 'label:"每日简报"'),
        @('label:"Weekly review"', 'label:"每周回顾"'),
        @('prompt:"Set up a scheduled task that gives me a morning brief each weekday: what''s on my calendar, important unread emails, and anything that needs my attention today."', 'prompt:"设置一个计划任务，在每个工作日早上为我生成简报：今天日历上有什么、重要未读邮件有哪些，以及需要我注意的事项。"'),
        @('prompt:"Set up a scheduled task that reviews what I worked on each week and drafts a short status update."', 'prompt:"设置一个计划任务，每周回顾我的工作内容，并起草一份简短的状态更新。"')
    )

    Apply-Replacements -Path $projectsPath -Replacements @(
        @('title:"Projects"', 'title:"项目"'),
        @('placeholder:"Search projects"', 'placeholder:"搜索项目"'),
        @('const Qe="New project"', 'const Qe="新建项目"'),
        @('yours:"Your projects"', 'yours:"你的项目"'),
        @('team:"Team"', 'team:"团队"'),
        @('shared:"Shared with you"', 'shared:"与你共享"'),
        @('yours:"You don\''t have any projects yet."', 'yours:"你还没有任何项目。"'),
        @('team:"No team projects yet."', 'team:"还没有团队项目。"'),
        @('shared:"No projects have been shared with you."', 'shared:"还没有与你共享的项目。"'),
        @('recent:"Recent"', 'recent:"最近"'),
        @('created:"Created"', 'created:"创建时间"'),
        @('alphabetical:"Alphabetical"', 'alphabetical:"按字母排序"')
    )

    Write-Host "[4/5] 切换语言"
    Set-ClaudeLocale -Locale "zh-CN"

    Write-Host "[5/5] 清理缓存"
    Clear-ClaudeCaches

    Write-Host ""
    Write-Host "安装完成。现在重新打开 Claude Desktop 即可。"
}

Ensure-Administrator

$exitCode = 0
try {
    Install-Patch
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


