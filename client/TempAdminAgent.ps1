#Requires -Version 5.1
<#
.SYNOPSIS
    一時管理者権限 PC 側エージェント（SYSTEM 権限のタスクスケジューラから実行）

.DESCRIPTION
    -Action Grant    TempAdmin.exe の「付与」から起動（タスク \TempAdmin\Grant）
                     サインイン中のユーザーに「本日・このPC」の承認済み申請があるか API で確認し、
                     ローカル Administrators に追加する。反映には再起動（サインインし直し）が必要。
    -Action Complete TempAdmin.exe の「完了」から起動（タスク \TempAdmin\Complete）
                     付与中のユーザーを Administrators から外す。反映には再起動が必要。
    -Action Enforce  起動時・毎日 0:00・1時間ごとに実行（タスク \TempAdmin\Enforce）
                     ・付与日を過ぎた付与を自動で剥奪（ログオン中なら 10 分後に再起動）
                     ・申請が取り消された付与を剥奪
                     ・未送信の報告を再送
                     ・許可されていない Administrators メンバーを検知（報告 or 削除）

    TempAdmin.exe には、C:\ProgramData\TempAdmin\ の status.txt / result-<Action>.txt で結果を返す。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('Grant', 'Complete', 'Enforce')][string]$Action
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

# -------------------------------------------------------------------
# パス・設定
# -------------------------------------------------------------------
$DataDir = Join-Path $env:ProgramData 'TempAdmin'          # 一般ユーザーは読み取りのみ
$PrivDir = Join-Path $DataDir 'private'                    # SYSTEM / Administrators のみ
$LogDir = Join-Path $PrivDir 'logs'
$StateFile = Join-Path $PrivDir 'state.json'
$QueueFile = Join-Path $PrivDir 'queue.json'
$AlertFile = Join-Path $PrivDir 'alerted.json'
$KeyFile = Join-Path $PrivDir 'apikey.txt'
$StatusFile = Join-Path $DataDir 'status.txt'
$ResultFile = Join-Path $DataDir "result-$Action.txt"

$Config = Import-PowerShellDataFile -LiteralPath (Join-Path $PSScriptRoot 'config.psd1')
$Today = Get-Date -Format 'yyyy-MM-dd'
$Pc = $env:COMPUTERNAME.ToUpperInvariant()
$AdminsSid = 'S-1-5-32-544'

foreach ($d in $DataDir, $PrivDir, $LogDir) { if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }

function Write-Log([string]$Message, [string]$Level = 'INFO') {
    $line = '{0} [{1}] [{2}] {3}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Action, $Message
    Add-Content -LiteralPath (Join-Path $LogDir ("agent_{0}.log" -f (Get-Date -Format 'yyyyMM'))) -Value $line -Encoding UTF8
    try {
        if (-not [Diagnostics.EventLog]::SourceExists('TempAdmin')) { New-EventLog -LogName Application -Source 'TempAdmin' }
        $type = @{ INFO = 'Information'; WARN = 'Warning'; ERROR = 'Error' }[$Level]
        Write-EventLog -LogName Application -Source 'TempAdmin' -EventId 1000 -EntryType $type -Message "[$Action] $Message"
    }
    catch { }
}

function Write-Result([bool]$Ok, [string]$Message) {
    $head = if ($Ok) { 'OK' } else { 'NG' }
    Set-Content -LiteralPath $ResultFile -Value ($head + "`r`n" + $Message) -Encoding UTF8
}

function Read-JsonFile($Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    $t = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    if (-not $t -or -not $t.Trim()) { return $null }
    return $t | ConvertFrom-Json
}
function Write-JsonFile($Path, $Obj) {
    ConvertTo-Json -InputObject $Obj -Depth 5 | Set-Content -LiteralPath $Path -Encoding UTF8
}

# -------------------------------------------------------------------
# API
# -------------------------------------------------------------------
function Get-ApiKey { (Get-Content -LiteralPath $KeyFile -Raw).Trim() }

# プロキシ（config.psd1 の Proxy が指定されていれば使用。SYSTEM はユーザーの IE/Edge のプロキシ設定を使わないため）
$Net = @{ TimeoutSec = 30; UseBasicParsing = $true }
if ($Config.ContainsKey('Proxy') -and $Config.Proxy) { $Net.Proxy = $Config.Proxy; $Net.ProxyUseDefaultCredentials = $true }

function Invoke-ApiCheck([string]$User) {
    $q = 'action=check&pc={0}&user={1}&date={2}&key={3}' -f [uri]::EscapeDataString($Pc), [uri]::EscapeDataString($User), $Today, [uri]::EscapeDataString((Get-ApiKey))
    $r = Invoke-RestMethod -Uri ($Config.ApiUrl + '?' + $q) -Method Get @Net
    if ($r -is [string] -or -not $r.ok) { throw "承認システムの応答が不正です" }
    return $r
}

function Send-Report([hashtable]$Report) {
    $Report.action = 'client_report'
    $Report.key = Get-ApiKey
    $Report.pc = $Pc
    $body = ConvertTo-Json -InputObject $Report -Depth 5
    $r = Invoke-RestMethod -Uri $Config.ApiUrl -Method Post @Net `
        -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
    if ($r -is [string]) { throw '応答が不正です' }
    if (-not $r.ok -and $r.error -ne 'request not found') { throw "報告が拒否されました: $($r.error)" }
}

# 報告はいったんキューに入れてから送る（オフラインでも後で再送される）
function Add-Report([hashtable]$Report) {
    $Report.at = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $q = @(Read-JsonFile $QueueFile)
    $q = @($q | Where-Object { $_ }) + [pscustomobject]$Report
    Write-JsonFile $QueueFile $q
    Sync-ReportQueue
}

function Sync-ReportQueue {
    $q = @(Read-JsonFile $QueueFile | Where-Object { $_ })
    if (-not $q) { return }
    $rest = @()
    foreach ($item in $q) {
        $h = @{}
        $item.PSObject.Properties | ForEach-Object { $h[$_.Name] = $_.Value }
        try { Send-Report $h }
        catch { $rest += $item; Write-Log "報告の送信に失敗（後で再送）: $($_.Exception.Message)" 'WARN' }
    }
    Write-JsonFile $QueueFile $rest
}

# -------------------------------------------------------------------
# ユーザー・Administrators 操作
# -------------------------------------------------------------------
function Get-ConsoleUser {
    $cs = Get-CimInstance Win32_ComputerSystem
    if (-not $cs.UserName) { return $null }       # 例: CORP\yamada
    $sid = $null
    try { $sid = (New-Object Security.Principal.NTAccount($cs.UserName)).Translate([Security.Principal.SecurityIdentifier]).Value }
    catch {
        # 名前解決できない場合は explorer.exe の所有者から取得
        foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'")) {
            $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner
            if ("$($o.Domain)\$($o.User)" -ieq $cs.UserName) { $sid = (Invoke-CimMethod -InputObject $p -MethodName GetOwnerSid).Sid; break }
        }
    }
    if (-not $sid) { return $null }
    return [pscustomobject]@{ Account = $cs.UserName; Sam = $cs.UserName.Split('\')[-1].ToLowerInvariant(); Sid = $sid }
}

function Get-AdminsGroup {
    $name = (New-Object Security.Principal.SecurityIdentifier $AdminsSid).Translate([Security.Principal.NTAccount]).Value.Split('\')[-1]
    return [ADSI]"WinNT://./$name,group"
}

function Get-AdminMembers {
    $g = Get-AdminsGroup
    foreach ($m in @($g.Invoke('Members'))) {
        $path = $m.GetType().InvokeMember('ADsPath', 'GetProperty', $null, $m, $null)
        $sid = $null
        try {
            $bytes = $m.GetType().InvokeMember('objectSid', 'GetProperty', $null, $m, $null)
            $sid = (New-Object Security.Principal.SecurityIdentifier($bytes, 0)).Value
        }
        catch { }
        [pscustomobject]@{ Path = $path; Sid = $sid }
    }
}

function Test-AdminMember([string]$Sid) { return [bool](@(Get-AdminMembers) | Where-Object { $_.Sid -eq $Sid }) }

function Add-AdminMember([string]$Sid) {
    if (Test-AdminMember $Sid) { return }
    try { Add-LocalGroupMember -SID $AdminsSid -Member (New-Object Security.Principal.SecurityIdentifier $Sid) }
    catch { (Get-AdminsGroup).Add("WinNT://$Sid") }
    if (-not (Test-AdminMember $Sid)) { throw "Administrators への追加を確認できませんでした" }
}

function Remove-AdminMember([string]$Sid) {
    if (-not (Test-AdminMember $Sid)) { return }
    try { Remove-LocalGroupMember -SID $AdminsSid -Member (New-Object Security.Principal.SecurityIdentifier $Sid) }
    catch { (Get-AdminsGroup).Remove("WinNT://$Sid") }
    if (Test-AdminMember $Sid) { throw "Administrators からの削除を確認できませんでした" }
}

# -------------------------------------------------------------------
# 状態
# -------------------------------------------------------------------
function Write-Status {
    $s = Read-JsonFile $StateFile
    $lines = if ($s) {
        @('state=ACTIVE', "user=$($s.account)", "date=$($s.date)", "software=$($s.software)", "requestId=$($s.requestId)", "grantedAt=$($s.grantedAt)")
    }
    else { @('state=NONE') }
    Set-Content -LiteralPath $StatusFile -Value $lines -Encoding UTF8
}

# 付与を取り消す。$Kind: completed / expired / cancelled
function Revoke-Grant($State, [string]$Kind, [string]$Message) {
    Remove-AdminMember $State.sid
    Remove-Item -LiteralPath $StateFile -Force
    Write-Log "剥奪 ($Kind): $($State.account) $Message"
    Add-Report @{ id = $State.requestId; user = $State.user; event = $Kind; message = $Message }
}

# -------------------------------------------------------------------
# 各アクション
# -------------------------------------------------------------------
function Invoke-Grant {
    $u = Get-ConsoleUser
    if (-not $u) { throw 'サインイン中のユーザーを確認できませんでした。' }

    $state = Read-JsonFile $StateFile
    if ($state) {
        if ($state.sid -eq $u.Sid -and $state.date -eq $Today) {
            if (Test-AdminMember $u.Sid) {
                return '管理者権限はすでに付与されています。まだ再起動していない場合は、PC を再起動してください。'
            }
            # 状態ファイルだけ残っている（誰かが Administrators から外した）→ 改めて承認を確認して付与し直す
            Remove-Item -LiteralPath $StateFile -Force
        }
        else {
            # 前日以前の付与、または別ユーザーの付与が残っている → 剥奪してから処理する
            $kind = if ($state.date -ne $Today) { 'expired' } else { 'completed' }
            Revoke-Grant $state $kind '別ユーザーの付与操作により剥奪'
        }
    }
    if (Test-AdminMember $u.Sid) { throw 'このアカウントはすでに管理者権限を持っています。' }

    try { $r = Invoke-ApiCheck $u.Sam }
    catch { throw "承認システムに接続できませんでした。インターネットに接続されているか確認してください。`n($($_.Exception.Message))" }
    if (-not $r.found) { throw $r.reason }

    Add-AdminMember $u.Sid
    $newState = [ordered]@{
        requestId = $r.request.id; user = $u.Sam; account = $u.Account; sid = $u.Sid
        date = $Today; software = $r.request.software; grantedAt = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
    }
    Write-JsonFile $StateFile $newState
    Write-Log "付与: $($u.Account) ($($u.Sid)) 申請 $($r.request.id)"
    Add-Report @{ id = $r.request.id; user = $u.Sam; event = 'granted'; message = "$($u.Account) を Administrators に追加" }
    return "管理者権限を付与しました。`n`nPC を再起動すると管理者権限が有効になります。`n本日 23:59 まで、または「完了」を押すまで有効です。"
}

function Invoke-Complete {
    $state = Read-JsonFile $StateFile
    if (-not $state) {
        Write-Status
        throw '付与中の管理者権限はありません。'
    }
    Revoke-Grant $state 'completed' ''
    return "管理者権限を解除しました。PC を再起動します。"
}

function Invoke-Enforce {
    Sync-ReportQueue

    # 1. 付与中の状態チェック
    $state = Read-JsonFile $StateFile
    if ($state) {
        $ev = $null
        if ($state.date -ne $Today) { $ev = 'expired' }
        else {
            try {
                $r = Invoke-ApiCheck $state.user
                if (-not $r.found -or $r.request.id -ne $state.requestId) { $ev = 'cancelled' }
            }
            catch { Write-Log "承認確認に失敗（オフライン？）。付与を継続: $($_.Exception.Message)" 'WARN' }
        }
        if ($ev) {
            Revoke-Grant $state $ev ''
            $cu = Get-ConsoleUser
            if ($cu -and $cu.Sid -eq $state.sid) {
                # サインイン中のトークンには権限が残っているので再起動させる
                $min = [int]$Config.ExpireRebootMinutes
                $reason = if ($ev -eq 'expired') { '管理者権限の利用期間（当日 23:59 まで）が終了しました。' } else { '管理者権限の申請が取り消されました。' }
                & shutdown.exe /r /t ($min * 60) /c "$reason $min 分後に PC を再起動します。作業中のファイルを保存してください。" | Out-Null
                Write-Log "サインイン中のため $min 分後に再起動を予約しました"
            }
        }
    }
    # 状態ファイルを消して権限を残そうとした場合も、2. で「許可されていないメンバー」として検知される

    # 2. 許可されていない Administrators メンバーの検知
    $mode = [string]$Config.UnknownAdminAction
    if ($mode -eq 'None') { return }
    $allowed = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($s in @($Config.AllowedAdminSids)) { if ($s) { [void]$allowed.Add($s) } }
    $resolveFailed = $false
    foreach ($n in @($Config.AllowedAdmins)) {
        if (-not $n) { continue }
        try { [void]$allowed.Add((New-Object Security.Principal.NTAccount $n).Translate([Security.Principal.SecurityIdentifier]).Value) }
        catch { $resolveFailed = $true }
    }
    $state = Read-JsonFile $StateFile
    if ($state) { [void]$allowed.Add($state.sid) }

    $unknown = @(Get-AdminMembers | Where-Object {
            -not ($_.Sid -and ($allowed.Contains($_.Sid) -or $_.Sid -match '-500$' -or $_.Sid -match '^S-1-5-21-.*-512$'))
        })
    if (-not $unknown) { return }

    # 同じ内容は 1 日 1 回だけ報告
    $sig = $Today + '|' + (($unknown | ForEach-Object { "$($_.Path)" }) -join ',')
    $alerted = Read-JsonFile $AlertFile
    $already = ($alerted -and $alerted.sig -eq $sig)

    $text = ($unknown | ForEach-Object { "$($_.Path) ($($_.Sid))" }) -join "`n"
    if ($mode -eq 'Remove' -and -not $resolveFailed) {
        foreach ($m in $unknown) {
            if (-not $m.Sid) { continue }
            try { Remove-AdminMember $m.Sid; Write-Log "許可されていない管理者を削除: $($m.Path)" 'WARN' }
            catch { Write-Log "許可されていない管理者の削除に失敗: $($m.Path) $($_.Exception.Message)" 'ERROR' }
        }
        $text = "以下を削除しました:`n$text"
    }
    if (-not $already) {
        Write-Log "許可されていない管理者を検知: $text" 'WARN'
        $cu = Get-ConsoleUser
        Add-Report @{ user = $(if ($cu) { $cu.Sam } else { '' }); event = 'alert'; message = $text }
        Write-JsonFile $AlertFile @{ sig = $sig }
    }
}

# -------------------------------------------------------------------
# メイン（同時実行を排他）
# -------------------------------------------------------------------
$mutex = New-Object Threading.Mutex($false, 'Global\TempAdminAgent')
[void]$mutex.WaitOne(120000)
try {
    switch ($Action) {
        'Grant' { Write-Result $true (Invoke-Grant) }
        'Complete' { Write-Result $true (Invoke-Complete) }
        'Enforce' { Invoke-Enforce }
    }
}
catch {
    Write-Log $_.Exception.Message 'ERROR'
    if ($Action -ne 'Enforce') { Write-Result $false $_.Exception.Message }
    exit 1
}
finally {
    try { Write-Status } catch { }
    $mutex.ReleaseMutex()
}
