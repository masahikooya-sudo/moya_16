#Requires -Version 5.1
<#
.SYNOPSIS
    管理者権限ツール（TempAdmin.exe + エージェント）を PC にインストール／更新する。

.DESCRIPTION
    GPO のコンピューター スタートアップ スクリプト（SYSTEM 権限）として毎回実行する想定。冪等。
      1. C:\Program Files\TempAdmin\ に TempAdmin.exe / TempAdminAgent.ps1 / config.psd1 を配置
      2. C:\ProgramData\TempAdmin\（一般ユーザー読み取りのみ）と private\（SYSTEM/Administrators のみ）を作成し、API キーを配置
      3. タスク \TempAdmin\Grant, \TempAdmin\Complete（一般ユーザーが起動可能）, \TempAdmin\Enforce を登録
      4. スタートメニューとデスクトップ（全ユーザー）にショートカットを作成

    配布元フォルダ（-SourceDir）に以下を置く:
      TempAdmin.exe, TempAdminAgent.ps1, config.psd1, apikey.txt
    ※ apikey.txt を含むため、配布元は Domain Computers（と情シス）だけが読める共有にすること。

.EXAMPLE
    # GPO スタートアップスクリプト（パラメーター欄に -SourceDir を指定）
    Install-TempAdminClient.ps1 -SourceDir \\fs01\TempAdminDist$

    # アンインストール
    Install-TempAdminClient.ps1 -Uninstall
#>
[CmdletBinding()]
param(
    [string]$SourceDir = $PSScriptRoot,
    [switch]$Uninstall
)
$ErrorActionPreference = 'Stop'

$InstallDir = Join-Path $env:ProgramFiles 'TempAdmin'
$DataDir = Join-Path $env:ProgramData 'TempAdmin'
$PrivDir = Join-Path $DataDir 'private'
$TaskPath = '\TempAdmin\'
$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$StartMenuLnk = Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\管理者権限ツール.lnk'
$DesktopLnk = Join-Path $env:PUBLIC 'Desktop\管理者権限ツール.lnk'

# SID で指定（言語に依存しない）
$SY = '*S-1-5-18'       # SYSTEM
$BA = '*S-1-5-32-544'   # Administrators
$BU = '*S-1-5-32-545'   # Users

if ($Uninstall) {
    Get-ScheduledTask -TaskPath $TaskPath -ErrorAction SilentlyContinue | Unregister-ScheduledTask -Confirm:$false
    # 付与中のユーザーがいれば外す
    if (Test-Path (Join-Path $InstallDir 'TempAdminAgent.ps1')) {
        & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallDir 'TempAdminAgent.ps1') -Action Complete | Out-Null
    }
    Remove-Item $StartMenuLnk, $DesktopLnk -Force -ErrorAction SilentlyContinue
    Remove-Item $InstallDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Host 'アンインストールしました（ログ保全のため C:\ProgramData\TempAdmin は残しています）'
    return
}

foreach ($f in 'TempAdmin.exe', 'TempAdminAgent.ps1', 'config.psd1', 'apikey.txt') {
    if (-not (Test-Path (Join-Path $SourceDir $f))) { throw "配布元に $f がありません: $SourceDir" }
}

# ---------------------------------------------------------------
# 1. プログラム（Program Files: 一般ユーザーは読み取り・実行のみ）
# ---------------------------------------------------------------
function Copy-IfChanged($Src, $Dst) {
    if ((Test-Path $Dst) -and (Get-FileHash $Src).Hash -eq (Get-FileHash $Dst).Hash) { return $false }
    Copy-Item -LiteralPath $Src -Destination $Dst -Force
    return $true
}
New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
foreach ($f in 'TempAdmin.exe', 'TempAdminAgent.ps1', 'config.psd1') {
    if (Copy-IfChanged (Join-Path $SourceDir $f) (Join-Path $InstallDir $f)) { Write-Host "更新: $f" }
}

# ---------------------------------------------------------------
# 2. データフォルダと ACL
#    ProgramData の既定 ACL は一般ユーザーが書き込めるため、継承を切って明示的に設定する
# ---------------------------------------------------------------
# インストール前に一般ユーザーがフォルダを作り、偽の状態ファイル等を仕込んでいた場合に備え、
# 所有者が SYSTEM / Administrators 以外なら丸ごと作り直す
if (Test-Path $DataDir) {
    $owner = (Get-Acl $DataDir).Owner
    $ok = @('S-1-5-18', 'S-1-5-32-544') -contains (New-Object Security.Principal.NTAccount $owner).Translate([Security.Principal.SecurityIdentifier]).Value
    if (-not $ok) {
        Write-Warning "$DataDir の所有者が不正 ($owner) のため作り直します"
        Remove-Item $DataDir -Recurse -Force
    }
}
New-Item -ItemType Directory -Path $DataDir, $PrivDir -Force | Out-Null
& icacls.exe $DataDir /setowner $BA /T /C /Q | Out-Null
& icacls.exe $DataDir /inheritance:r /grant:r "${SY}:(OI)(CI)F" "${BA}:(OI)(CI)F" "${BU}:(OI)(CI)RX" /C /Q | Out-Null
& icacls.exe $PrivDir /inheritance:r /grant:r "${SY}:(OI)(CI)F" "${BA}:(OI)(CI)F" /C /Q | Out-Null
& icacls.exe $PrivDir /remove:g $BU /T /C /Q | Out-Null
if (Copy-IfChanged (Join-Path $SourceDir 'apikey.txt') (Join-Path $PrivDir 'apikey.txt')) { Write-Host '更新: apikey.txt' }

# ---------------------------------------------------------------
# 3. タスク
# ---------------------------------------------------------------
$principal = New-ScheduledTaskPrincipal -UserId 'S-1-5-18' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew -AllowStartIfOnBatteries `
    -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)

function New-AgentAction([string]$AgentAction) {
    New-ScheduledTaskAction -Execute $ps -Argument ("-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass " +
        "-File `"$InstallDir\TempAdminAgent.ps1`" -Action $AgentAction")
}

# Grant / Complete: トリガーなし（TempAdmin.exe から起動）
foreach ($name in 'Grant', 'Complete') {
    Register-ScheduledTask -TaskName $name -TaskPath $TaskPath -Action (New-AgentAction $name) -Principal $principal `
        -Settings $settings -Description "管理者権限ツールから起動（$name）" -Force | Out-Null
}

# Enforce: 起動時 + 毎日 0:00:30 から 1 時間ごと
$daily = New-ScheduledTaskTrigger -Daily -At '00:00:30'
$daily.Repetition = (New-ScheduledTaskTrigger -Once -At '00:00:30' -RepetitionInterval (New-TimeSpan -Hours 1) `
        -RepetitionDuration (New-TimeSpan -Hours 23 -Minutes 59)).Repetition
$startup = New-ScheduledTaskTrigger -AtStartup
$startup.Delay = 'PT1M'
Register-ScheduledTask -TaskName 'Enforce' -TaskPath $TaskPath -Action (New-AgentAction 'Enforce') -Principal $principal `
    -Trigger @($startup, $daily) -Settings $settings -Description '期限切れの管理者権限の自動剥奪・監視' -Force | Out-Null

# 一般ユーザー（Authenticated Users）が Grant / Complete を「実行」できるようにする
$svc = New-Object -ComObject 'Schedule.Service'
$svc.Connect()
$folder = $svc.GetFolder($TaskPath.TrimEnd('\'))
try { $folder.SetSecurityDescriptor('D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GR;;;AU)', 0) } catch { Write-Warning "タスクフォルダの権限設定に失敗: $($_.Exception.Message)" }
foreach ($name in 'Grant', 'Complete') {
    $folder.GetTask($name).SetSecurityDescriptor('D:(A;;FA;;;SY)(A;;FA;;;BA)(A;;GRGX;;;AU)', 0)
}

# ---------------------------------------------------------------
# 4. ショートカット
# ---------------------------------------------------------------
$wsh = New-Object -ComObject WScript.Shell
foreach ($lnk in $StartMenuLnk, $DesktopLnk) {
    $s = $wsh.CreateShortcut($lnk)
    $s.TargetPath = Join-Path $InstallDir 'TempAdmin.exe'
    $s.WorkingDirectory = $InstallDir
    $s.Description = '一時的な管理者権限の付与・解除'
    $s.Save()
}

# 初回は状態ファイルを作っておく
if (-not (Test-Path (Join-Path $DataDir 'status.txt'))) {
    & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallDir 'TempAdminAgent.ps1') -Action Enforce | Out-Null
}
Write-Host 'インストール完了'
