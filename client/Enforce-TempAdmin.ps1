#Requires -Version 5.1
<#
.SYNOPSIS
    クライアントPC側の「剥奪漏れ」対策（GPO のスケジュールされたタスクで配布）。

.DESCRIPTION
    AD グループからの削除だけでは、次の2つのケースで管理者権限が残りうる。
      (a) 付与日にサインインしたまま日付をまたいだ  → セッションのトークンに権限が残る
      (b) 社外でオフライン（VPN 未接続）            → キャッシュ済みの資格情報に権限が残る
    これを塞ぐためのスクリプト。3 つのモードで動く。

    -Mode System  （SYSTEM で実行: 起動時 / 毎日 0:05）
        ローカル Administrators から LA_<PC名> を外す。DC に到達できる場合は
        gpupdate で GPO を再適用して元に戻す（AD 側で既に剥奪済みなので安全）。
        オフラインの間は外れたままになるため、(b) を防げる。

    -Mode Logon   （ユーザーで実行: サインイン時）
        サインインした日付を記録する。

    -Mode Check   （ユーザーで実行: 毎日 0:05 / ロック解除時 / サインイン時）
        自分のトークンに LA_<PC名> が含まれているのに、AD 上はもうメンバーでない
        （オフラインの場合は、サインインが今日より前）なら、警告を出して一定時間後にサインアウトさせる。
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidateSet('System', 'Logon', 'Check')][string]$Mode,
    [string]$GroupPrefix = 'LA_',
    [int]$LogoffDelayMinutes = 10
)
$ErrorActionPreference = 'Stop'

$groupName = $GroupPrefix + $env:COMPUTERNAME.ToUpperInvariant()
$stateDir = Join-Path $env:LOCALAPPDATA 'TempAdmin'
$logonMarker = Join-Path $stateDir 'logon-date.txt'

function Test-DomainReachable {
    try {
        $ctx = New-Object System.DirectoryServices.ActiveDirectory.DirectoryContext('Domain')
        [void][System.DirectoryServices.ActiveDirectory.DomainController]::FindOne($ctx)
        return $true
    }
    catch { return $false }
}

function Write-EventSafe([string]$msg, [string]$type = 'Information') {
    try {
        if (-not [Diagnostics.EventLog]::SourceExists('TempAdmin')) { New-EventLog -LogName Application -Source 'TempAdmin' }
        Write-EventLog -LogName Application -Source 'TempAdmin' -EventId 1000 -EntryType $type -Message $msg
    }
    catch { }
}

switch ($Mode) {
    'System' {
        # ローカル Administrators（言語非依存で SID から名前を引く）
        $adminsName = (New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-544').Translate([Security.Principal.NTAccount]).Value.Split('\')[1]
        $grp = [ADSI]"WinNT://./$adminsName,group"
        $removed = $false
        foreach ($m in @($grp.Invoke('Members'))) {
            $path = $m.GetType().InvokeMember('ADsPath', 'GetProperty', $null, $m, $null)   # WinNT://CORP/LA_PC01
            if ($path -match "/$([regex]::Escape($groupName))$") {
                $grp.Remove($path)
                $removed = $true
                Write-EventSafe "ローカル Administrators から $path を削除しました"
            }
        }
        if (Test-DomainReachable) {
            # GPO（ローカルユーザーとグループ）で LA_<PC名> を再追加。AD 側では既に剥奪済み。
            & gpupdate.exe /target:computer /force /wait:120 | Out-Null
            Write-EventSafe 'DC に到達可能なため GPO を再適用しました'
        }
        elseif ($removed) {
            Write-EventSafe 'DC に到達できないため、オンラインになるまで LA グループを外したままにします' 'Warning'
        }
    }

    'Logon' {
        if (-not (Test-Path $stateDir)) { New-Item -ItemType Directory -Path $stateDir -Force | Out-Null }
        Set-Content -LiteralPath $logonMarker -Value (Get-Date -Format 'yyyy-MM-dd') -Encoding ASCII
    }

    'Check' {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $inToken = $false
        foreach ($sid in $id.Groups) {
            try {
                $n = $sid.Translate([Security.Principal.NTAccount]).Value
                if ($n -match "\\$([regex]::Escape($groupName))$") { $inToken = $true; break }
            }
            catch { }
        }
        if (-not $inToken) { return }   # 一時管理者としてサインインしていない → 何もしない

        $stillValid = $false
        if (Test-DomainReachable) {
            # AD 上で今もメンバーか（＝今日の申請が承認済みか）
            $user = ([adsisearcher]"(&(objectCategory=person)(objectClass=user)(sAMAccountName=$env:USERNAME))").FindOne()
            $g = ([adsisearcher]"(&(objectClass=group)(sAMAccountName=$groupName))").FindOne()
            if ($user -and $g) {
                $members = @($g.Properties['member'])
                $stillValid = $members -contains [string]$user.Properties['distinguishedname'][0]
            }
        }
        else {
            # オフライン: サインインが今日なら、今日 DC から取得した権限なので有効とみなす
            $logonDate = if (Test-Path $logonMarker) { (Get-Content -LiteralPath $logonMarker -Raw).Trim() } else { '' }
            $stillValid = ($logonDate -eq (Get-Date -Format 'yyyy-MM-dd'))
        }
        if ($stillValid) { return }

        $msg = "管理者権限の利用期間が終了しました。`n`n" +
            "$LogoffDelayMinutes 分後に自動的にサインアウトします。作業中のファイルを保存してください。"
        try {
            $wsh = New-Object -ComObject WScript.Shell
            [void]$wsh.Popup($msg, 60, '管理者権限の期限切れ', 0x30)
        }
        catch { }
        Start-Sleep -Seconds ($LogoffDelayMinutes * 60)
        & shutdown.exe /l /f
    }
}
