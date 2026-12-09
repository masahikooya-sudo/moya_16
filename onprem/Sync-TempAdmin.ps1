#Requires -Version 5.1
#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    承認済みの申請に基づき、一時ローカル管理者グループ (LA_<PC名>) のメンバーを同期する。

.DESCRIPTION
    タスクスケジューラで 0:00 および 15 分ごとに実行する。
      1. GAS API から「今日」付与すべき申請 (active) と、剥奪済みにすべき申請 (revoke) を取得
      2. active の申請者を LA_<PC名> グループに追加（PC/ユーザーの OU 等を検証）
      3. LA_* グループに、active に該当しないメンバーがいれば全て削除（＝日付が変わったら剥奪）
      4. 結果を GAS に報告（シートの付与状況を更新、申請者へ通知）

    API に接続できない場合は、今日取得済みのキャッシュがあればそれを使い、
    無ければ「付与すべき人はいない」とみなして全員を削除する（安全側に倒す）。

.PARAMETER ConfigPath
    設定ファイル（config.psd1）のパス。

.EXAMPLE
    .\Sync-TempAdmin.ps1 -WhatIf     # 変更せずに何が起きるか確認
    .\Sync-TempAdmin.ps1
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.psd1')
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'TempAdminCommon.ps1')
Import-Module ActiveDirectory -Verbose:$false
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$cfg = Import-TempAdminConfig -Path $ConfigPath
Initialize-Log -Config $cfg -Name 'sync'
$ad = Get-AdParams $cfg
$cacheFile = Join-Path $cfg.LogDir 'last-grants.json'

function Get-ApiKey {
    $f = $cfg.ApiKeyFile
    if (-not (Test-Path -LiteralPath $f)) { throw "API キーファイルがありません: $f" }
    if ($f -like '*.xml') {
        $sec = Import-Clixml -LiteralPath $f
        return [Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec))
    }
    return (Get-Content -LiteralPath $f -Raw).Trim()
}

function New-Set { New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase) }

$exitCode = 0
try {
    $today = Get-Date -Format 'yyyy-MM-dd'
    $apiKey = Get-ApiKey
    Write-Log "===== 同期開始 date=$today WhatIf=$([bool]$WhatIfPreference) ====="

    # ---------------------------------------------------------------
    # 1. API から取得（失敗時はキャッシュ → それも無ければ空）
    # ---------------------------------------------------------------
    $apiOk = $false
    $active = @()
    $revoke = @()
    try {
        $uri = '{0}?action=grants&date={1}&key={2}' -f $cfg.ApiUrl, $today, [uri]::EscapeDataString($apiKey)
        $resp = Invoke-RestMethod -Uri $uri -Method Get -TimeoutSec 90 -UseBasicParsing
        if ($resp -is [string] -or -not $resp.ok) { throw "API 応答が不正です: $(([string]$resp).Substring(0, [Math]::Min(200, ([string]$resp).Length)))" }
        if ($resp.date -ne $today) { throw "API 応答の日付が一致しません: $($resp.date)" }
        $active = @($resp.active)
        $revoke = @($resp.revoke)
        $apiOk = $true
        @{ date = $today; active = $active } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $cacheFile -Encoding UTF8
        Write-Log ("API 取得成功 active={0} revoke={1}" -f $active.Count, $revoke.Count)
    }
    catch {
        $exitCode = 1
        Write-Log "API 取得失敗: $($_.Exception.Message)" 'ERROR'
        if (Test-Path -LiteralPath $cacheFile) {
            $cache = Get-Content -LiteralPath $cacheFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($cache.date -eq $today) {
                $active = @($cache.active)
                Write-Log "本日分のキャッシュを使用します (active=$($active.Count))" 'WARN'
            }
        }
        if (-not $active) { Write-Log '有効な付与情報が無いため、全ての一時管理者を剥奪します' 'WARN' }
    }

    $results = New-Object System.Collections.Generic.List[object]
    $desired = @{}   # グループDN -> HashSet(ユーザーDN)

    # ---------------------------------------------------------------
    # 2. 付与
    # ---------------------------------------------------------------
    foreach ($g in $active) {
        $id = [string]$g.id
        try {
            $pc = ([string]$g.pc).Trim().ToUpperInvariant()
            $sam = ([string]$g.user).Trim()
            if ($pc -notmatch '^[A-Z0-9-]{1,15}$') { throw "PC名が不正です: '$pc'" }
            if ($sam -notmatch '^[A-Za-z0-9._-]{1,20}$') { throw "ADユーザー名が不正です: '$sam'" }

            $comp = @(Get-ADComputer @ad -Filter "Name -eq '$pc'")
            if ($comp.Count -ne 1) { throw "コンピューター $pc が AD に見つかりません" }
            if (-not $comp[0].Enabled) { throw "コンピューター $pc は無効化されています" }
            if (-not (Test-UnderOU $comp[0].DistinguishedName $cfg.AllowedComputerOUs)) { throw "コンピューター $pc は付与対象の OU にありません ($($comp[0].DistinguishedName))" }

            $user = @(Get-ADUser @ad -Filter "SamAccountName -eq '$sam'")
            if ($user.Count -ne 1) { throw "ユーザー $sam が AD に見つかりません" }
            if (-not $user[0].Enabled) { throw "ユーザー $sam は無効化されています" }
            if (-not (Test-UnderOU $user[0].DistinguishedName $cfg.AllowedUserOUs)) { throw "ユーザー $sam は付与対象の OU にありません" }
            $userDn = $user[0].DistinguishedName

            $gname = Get-TempAdminGroupName -Config $cfg -ComputerName $pc
            $group = Get-ADGroup @ad -Filter "SamAccountName -eq '$gname'" -SearchBase $cfg.GroupOU -Properties member
            if (-not $group) {
                if (-not $cfg.AutoCreateGroup) { throw "グループ $gname がありません（New-LocalAdminGroups.ps1 で作成してください）" }
                Write-Log "[$id] グループ $gname が無いため作成します（PC 側の GPO 反映まで最大 90 分程度かかります）" 'WARN'
                New-TempAdminGroup -Config $cfg -ComputerName $pc | Out-Null
                if ($WhatIfPreference) { continue }
                $group = Get-ADGroup @ad -Identity $gname -Properties member
            }
            $gdn = $group.DistinguishedName
            if (-not $desired.ContainsKey($gdn)) { $desired[$gdn] = New-Set }
            [void]$desired[$gdn].Add($userDn)
            if ($desired[$gdn].Count -gt [int]$cfg.MaxMembersPerGroup) { throw "グループ $gname の同時付与数が上限 ($($cfg.MaxMembersPerGroup)) を超えています" }

            $isMember = @($group.member) -contains $userDn
            if (-not $isMember) {
                if ($PSCmdlet.ShouldProcess("$gname <- $sam", 'Add-ADGroupMember')) {
                    if ($cfg.UsePamTtl) {
                        $ttl = (Get-Date).Date.AddDays(1) - (Get-Date)
                        Add-ADGroupMember @ad -Identity $group -Members $user[0] -MemberTimeToLive $ttl
                    }
                    else {
                        Add-ADGroupMember @ad -Identity $group -Members $user[0]
                    }
                }
                Write-Log "[$id] 付与: $sam -> $gname"
                $results.Add(@{ id = $id; event = 'granted'; message = "$sam を $gname に追加" })
            }
            elseif (-not $g.granted) {
                $results.Add(@{ id = $id; event = 'granted'; message = "$sam は $gname に追加済み" })
            }
        }
        catch {
            $exitCode = 1
            Write-Log "[$id] 付与エラー: $($_.Exception.Message)" 'ERROR'
            $results.Add(@{ id = $id; event = 'error'; message = $_.Exception.Message })
        }
    }

    # ---------------------------------------------------------------
    # 3. 剥奪（突き合わせ）: 本日有効でないメンバーは全て削除
    # ---------------------------------------------------------------
    $prefix = $cfg.GroupPrefix
    $groups = @(Get-ADGroup @ad -SearchBase $cfg.GroupOU -LDAPFilter "(sAMAccountName=$prefix*)" -Properties member)
    $stillMember = New-Set   # "グループDN|ユーザーDN"（削除に失敗したもの）
    foreach ($grp in $groups) {
        foreach ($m in @($grp.member)) {
            if ($desired.ContainsKey($grp.DistinguishedName) -and $desired[$grp.DistinguishedName].Contains($m)) { continue }
            try {
                if ($PSCmdlet.ShouldProcess("$($grp.Name) -> $m", 'Remove-ADGroupMember')) {
                    Remove-ADGroupMember @ad -Identity $grp -Members $m -Confirm:$false
                }
                Write-Log "剥奪: $m <- $($grp.Name)"
            }
            catch {
                $exitCode = 1
                [void]$stillMember.Add("$($grp.DistinguishedName)|$m")
                Write-Log "剥奪エラー: $m <- $($grp.Name): $($_.Exception.Message)" 'ERROR'
            }
        }
    }

    # ---------------------------------------------------------------
    # 4. 剥奪済みの報告
    # ---------------------------------------------------------------
    foreach ($r in $revoke) {
        $id = [string]$r.id
        try {
            $gname = Get-TempAdminGroupName -Config $cfg -ComputerName ([string]$r.pc)
            $grp = Get-ADGroup @ad -Filter "SamAccountName -eq '$gname'" -SearchBase $cfg.GroupOU
            $user = @(Get-ADUser @ad -Filter "SamAccountName -eq '$([string]$r.user -replace "'", "''")'")
            if ($grp -and $user.Count -eq 1 -and $stillMember.Contains("$($grp.DistinguishedName)|$($user[0].DistinguishedName)")) {
                throw "$($r.user) を $gname から削除できていません"
            }
            $results.Add(@{ id = $id; event = 'revoked'; message = "$($r.user) を $gname から削除" })
        }
        catch {
            $exitCode = 1
            Write-Log "[$id] 剥奪報告エラー: $($_.Exception.Message)" 'ERROR'
            $results.Add(@{ id = $id; event = 'error'; message = "剥奪失敗: $($_.Exception.Message)" })
        }
    }

    # ---------------------------------------------------------------
    # 5. 結果を GAS に報告
    # ---------------------------------------------------------------
    if ($results.Count -gt 0 -and $apiOk -and -not $WhatIfPreference) {
        $body = @{ action = 'report'; key = $apiKey; results = $results.ToArray() } | ConvertTo-Json -Depth 5
        try {
            $rep = Invoke-RestMethod -Uri $cfg.ApiUrl -Method Post -TimeoutSec 90 -UseBasicParsing `
                -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
            if ($rep -is [string] -or -not $rep.ok) { throw "応答が不正です" }
            Write-Log "結果報告: $($results.Count) 件 (更新 $($rep.updated) 件)"
        }
        catch {
            $exitCode = 1
            Write-Log "結果報告失敗（次回実行時に再報告されます）: $($_.Exception.Message)" 'ERROR'
        }
    }
    Write-Log '===== 同期終了 ====='
}
catch {
    $exitCode = 2
    Write-Log "致命的エラー: $($_.Exception.Message)`n$($_.ScriptStackTrace)" 'ERROR'
}
exit $exitCode
