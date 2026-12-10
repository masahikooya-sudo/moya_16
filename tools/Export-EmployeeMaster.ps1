#Requires -Version 5.1
#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    AD から従業員マスタ（Employees シート）用の CSV を出力する。

.DESCRIPTION
    出力列: メール, 氏名, ADユーザー名, 上長メール, 有効
    上長は AD の manager 属性から取得する。manager 未設定のユーザーは上長メールが空になるので、
    シートに貼り付けた後で補完すること（空のままだと申請は「無効」になる）。
    Excel で開いてシートにコピー、または Google スプレッドシートの「ファイル → インポート」で
    Employees シートを置き換える。

.EXAMPLE
    .\Export-EmployeeMaster.ps1 -SearchBase 'OU=Users,OU=Corp,DC=corp,DC=example,DC=local' -OutFile .\employees.csv
#>
param(
    [Parameter(Mandatory)][string]$SearchBase,
    [string]$OutFile = (Join-Path $PWD 'employees.csv')
)
$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

$users = Get-ADUser -SearchBase $SearchBase -Filter 'Enabled -eq $true' -Properties mail, displayName, manager |
    Where-Object { $_.mail }

$mailByDn = @{}
foreach ($u in $users) { $mailByDn[$u.DistinguishedName] = $u.mail }

$users | ForEach-Object {
    $mgr = ''
    if ($_.manager) {
        if ($mailByDn.ContainsKey($_.manager)) { $mgr = $mailByDn[$_.manager] }
        else { $mgr = (Get-ADUser -Identity $_.manager -Properties mail).mail }
    }
    [pscustomobject]@{
        'メール'       = $_.mail.ToLowerInvariant()
        '氏名'         = $_.displayName
        'ADユーザー名' = $_.SamAccountName
        '上長メール'   = if ($mgr) { $mgr.ToLowerInvariant() } else { '' }
        '有効'         = 'TRUE'
    }
} | Sort-Object 'メール' | Export-Csv -LiteralPath $OutFile -NoTypeInformation -Encoding UTF8

Write-Host "出力しました: $OutFile"
