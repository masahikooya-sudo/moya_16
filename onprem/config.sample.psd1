# Sync-TempAdmin.ps1 / New-LocalAdminGroups.ps1 の設定ファイル
# config.psd1 という名前でコピーして環境に合わせて編集してください。
@{
    # GAS Web アプリの URL（.../exec）
    ApiUrl            = 'https://script.google.com/macros/s/XXXXXXXXXXXXXXXX/exec'

    # API キーの保存先。
    #   *.txt : 平文（NTFS ACL でサービスアカウントと Administrators のみに制限すること）
    #   *.xml : Export-Clixml で保存した SecureString（DPAPI。保存したアカウントでのみ復号可）
    ApiKeyFile        = 'C:\TempAdmin\secret\apikey.txt'

    # 一時管理者用グループ（PC ごとに <GroupPrefix><PC名> を作る。例: LA_PC-0123）
    GroupPrefix       = 'LA_'
    # 一時管理者用グループを置く OU（このOUだけをサービスアカウントに委任する）
    GroupOU           = 'OU=TempLocalAdmin,OU=Groups,DC=corp,DC=example,DC=local'

    # 権限付与を許可するコンピューターの OU（サーバーやDCのOUは絶対に含めない）
    AllowedComputerOUs = @(
        'OU=Clients,DC=corp,DC=example,DC=local'
    )
    # 権限付与を許可するユーザーの OU
    AllowedUserOUs    = @(
        'OU=Users,OU=Corp,DC=corp,DC=example,DC=local'
    )

    # 申請時点でグループが無い場合に自動作成するか
    # （作成直後は PC 側の GPO がまだ反映されていないため、当日中に効かない可能性がある。
    #   New-LocalAdminGroups.ps1 で全PC分を事前作成しておくのが推奨）
    AutoCreateGroup   = $true

    # AD の Privileged Access Management 機能（フォレスト機能レベル 2016 以上で有効化）を使い、
    # メンバーシップに有効期限（当日 24:00）を付けるか。
    # 同期サーバーが停止しても日付が変われば AD 側で自動的に外れるため、有効にできるなら推奨。
    UsePamTtl         = $false

    # 1つのグループに同時に入れてよいメンバー数の上限（異常検知用）
    MaxMembersPerGroup = 3

    # ログ出力先と保持日数
    LogDir            = 'C:\TempAdmin\logs'
    LogRetentionDays  = 400

    # 使用するドメインコントローラー（空なら自動）
    Server            = ''
}
