# Sync-TempAdmin.ps1 / New-LocalAdminGroups.ps1 共通関数（dot-source して使用）

function Import-TempAdminConfig {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { throw "設定ファイルがありません: $Path" }
    $cfg = Import-PowerShellDataFile -LiteralPath $Path
    foreach ($k in 'ApiUrl', 'ApiKeyFile', 'GroupPrefix', 'GroupOU', 'AllowedComputerOUs', 'AllowedUserOUs', 'LogDir') {
        if (-not $cfg.ContainsKey($k) -or -not $cfg[$k]) { throw "設定 $k が未設定です" }
    }
    if (-not $cfg.ContainsKey('MaxMembersPerGroup')) { $cfg.MaxMembersPerGroup = 3 }
    if (-not $cfg.ContainsKey('LogRetentionDays')) { $cfg.LogRetentionDays = 400 }
    return $cfg
}

function Get-AdParams {
    param([hashtable]$Config)
    $p = @{}
    if ($Config.Server) { $p.Server = $Config.Server }
    return $p
}

$script:LogFile = $null
function Initialize-Log {
    param([hashtable]$Config, [string]$Name)
    if (-not (Test-Path -LiteralPath $Config.LogDir)) { New-Item -ItemType Directory -Path $Config.LogDir -Force | Out-Null }
    $script:LogFile = Join-Path $Config.LogDir ('{0}_{1}.log' -f $Name, (Get-Date -Format 'yyyyMMdd'))
    # 古いログの削除
    Get-ChildItem -LiteralPath $Config.LogDir -Filter "$Name`_*.log" -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays( - [int]$Config.LogRetentionDays) } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Write-Log {
    param([string]$Message, [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Write-Host $line
    if ($script:LogFile) { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 }
}

# DN が許可 OU 配下か（大文字小文字無視、OU 境界で判定）
function Test-UnderOU {
    param([string]$DistinguishedName, [string[]]$OUs)
    foreach ($ou in $OUs) {
        if ($DistinguishedName.EndsWith(',' + $ou, [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }
    return $false
}

function Get-TempAdminGroupName {
    param([hashtable]$Config, [string]$ComputerName)
    return ($Config.GroupPrefix + $ComputerName.ToUpperInvariant())
}

function New-TempAdminGroup {
    [CmdletBinding(SupportsShouldProcess)]
    param([hashtable]$Config, [string]$ComputerName)
    $ad = Get-AdParams $Config
    $name = Get-TempAdminGroupName -Config $Config -ComputerName $ComputerName
    if ($PSCmdlet.ShouldProcess($name, 'New-ADGroup')) {
        New-ADGroup @ad -Name $name -SamAccountName $name -GroupScope Global -GroupCategory Security `
            -Path $Config.GroupOU `
            -Description "一時ローカル管理者 ($ComputerName) - 管理者権限申請システムが自動管理。手動でメンバーを追加しないこと" `
            -PassThru
    }
}
