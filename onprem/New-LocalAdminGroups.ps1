#Requires -Version 5.1
#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    付与対象 OU の全コンピューターについて、一時管理者グループ LA_<PC名> を事前作成する。

.DESCRIPTION
    PC 側の GPO（ローカルユーザーとグループ）は、AD にグループが存在しないと
    Administrators への追加に失敗する。PC の新規導入時に間に合うよう、1日1回程度実行する。
    -RemoveOrphans を付けると、対応するコンピューターが無くなったグループ（メンバー無しのもの）を削除する。

.EXAMPLE
    .\New-LocalAdminGroups.ps1 -WhatIf
    .\New-LocalAdminGroups.ps1 -RemoveOrphans
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.psd1'),
    [switch]$RemoveOrphans
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TempAdminCommon.ps1')
Import-Module ActiveDirectory -Verbose:$false

$cfg = Import-TempAdminConfig -Path $ConfigPath
Initialize-Log -Config $cfg -Name 'groups'
$ad = Get-AdParams $cfg

$computers = foreach ($ou in $cfg.AllowedComputerOUs) { Get-ADComputer @ad -SearchBase $ou -Filter * }
$computerNames = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
foreach ($c in $computers) { [void]$computerNames.Add($c.Name) }

$prefix = $cfg.GroupPrefix
$existing = @{}
foreach ($g in Get-ADGroup @ad -SearchBase $cfg.GroupOU -LDAPFilter "(sAMAccountName=$prefix*)" -Properties member) {
    $existing[$g.SamAccountName.ToUpperInvariant()] = $g
}

$created = 0
foreach ($name in $computerNames) {
    $gname = Get-TempAdminGroupName -Config $cfg -ComputerName $name
    if ($existing.ContainsKey($gname)) { continue }
    if ($name -notmatch '^[A-Za-z0-9-]{1,15}$') { Write-Log "スキップ（名前が不正）: $name" 'WARN'; continue }
    try {
        New-TempAdminGroup -Config $cfg -ComputerName $name | Out-Null
        Write-Log "作成: $gname"
        $created++
    }
    catch { Write-Log "作成失敗: $gname : $($_.Exception.Message)" 'ERROR' }
}

$removed = 0
if ($RemoveOrphans) {
    foreach ($kv in $existing.GetEnumerator()) {
        $pc = $kv.Key.Substring($prefix.Length)
        if ($computerNames.Contains($pc)) { continue }
        if (@($kv.Value.member).Count -gt 0) { Write-Log "孤立グループですがメンバーがいるため残します: $($kv.Key)" 'WARN'; continue }
        if ($PSCmdlet.ShouldProcess($kv.Key, 'Remove-ADGroup')) {
            Remove-ADGroup @ad -Identity $kv.Value -Confirm:$false
        }
        Write-Log "削除（孤立）: $($kv.Key)"
        $removed++
    }
}
Write-Log "完了: 作成 $created 件 / 削除 $removed 件 / 対象PC $($computerNames.Count) 台"
