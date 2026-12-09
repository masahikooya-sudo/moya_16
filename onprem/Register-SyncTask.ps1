#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
    同期サーバーにタスクスケジューラのタスクを登録する。

.DESCRIPTION
    TempAdmin-Sync   : 毎日 0:00:30 から 15 分ごとに Sync-TempAdmin.ps1 を実行
    TempAdmin-Groups : 毎日 6:00 に New-LocalAdminGroups.ps1 を実行

    実行アカウントはグループ OU のメンバー管理だけを委任したサービスアカウント（推奨: gMSA）。

.EXAMPLE
    # gMSA で登録（パスワード不要）
    .\Register-SyncTask.ps1 -Account 'CORP\gmsa-tempadmin$'

    # 通常のサービスアカウントで登録（パスワードを聞かれる）
    .\Register-SyncTask.ps1 -Account 'CORP\svc-tempadmin'
#>
param(
    [Parameter(Mandatory)][string]$Account,
    [string]$ScriptDir = $PSScriptRoot,
    [int]$IntervalMinutes = 15
)
$ErrorActionPreference = 'Stop'

$ps = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
$isGmsa = $Account.EndsWith('$')

if ($isGmsa) {
    $principal = New-ScheduledTaskPrincipal -UserId $Account -LogonType Password -RunLevel Limited
}
else {
    $cred = Get-Credential -UserName $Account -Message 'サービスアカウントのパスワード'
}

$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -MultipleInstances IgnoreNew `
    -ExecutionTimeLimit (New-TimeSpan -Minutes 10) -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 1)

function Register-One($name, $script, $args2, $trigger, $desc) {
    $action = New-ScheduledTaskAction -Execute $ps -WorkingDirectory $ScriptDir `
        -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$(Join-Path $ScriptDir $script)`" $args2"
    if ($isGmsa) {
        Register-ScheduledTask -TaskName $name -TaskPath '\TempAdmin\' -Action $action -Trigger $trigger `
            -Principal $principal -Settings $settings -Description $desc -Force | Out-Null
    }
    else {
        Register-ScheduledTask -TaskName $name -TaskPath '\TempAdmin\' -Action $action -Trigger $trigger `
            -User $cred.UserName -Password $cred.GetNetworkCredential().Password -RunLevel Limited `
            -Settings $settings -Description $desc -Force | Out-Null
    }
    Write-Host "登録しました: \TempAdmin\$name"
}

# 0:00:30 開始、15 分ごとに 24 時間繰り返し
$syncTrigger = New-ScheduledTaskTrigger -Daily -At '00:00:30'
$rep = New-ScheduledTaskTrigger -Once -At '00:00:30' -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) `
    -RepetitionDuration (New-TimeSpan -Hours 23 -Minutes 59)
$syncTrigger.Repetition = $rep.Repetition

Register-One 'TempAdmin-Sync' 'Sync-TempAdmin.ps1' '' $syncTrigger '一時ローカル管理者グループの付与・剥奪を同期'
Register-One 'TempAdmin-Groups' 'New-LocalAdminGroups.ps1' '-RemoveOrphans' (New-ScheduledTaskTrigger -Daily -At '06:00') '一時ローカル管理者グループの事前作成'
