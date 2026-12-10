# TempAdminAgent.ps1 の設定。config.psd1 という名前で配布用フォルダに置く。
@{
    # GAS Web アプリの URL（.../exec）
    ApiUrl              = 'https://script.google.com/macros/s/XXXXXXXXXXXXXXXX/exec'

    # 社内プロキシ経由でインターネットに出る場合に指定（例: 'http://proxy.corp.example.local:8080'）。
    # エージェントは SYSTEM で動くため、ユーザーのブラウザのプロキシ設定は使われない。
    Proxy               = ''

    # 期限切れ・取消で剥奪したとき、該当ユーザーがサインイン中なら何分後に再起動するか
    ExpireRebootMinutes = 10

    # ローカル Administrators に「許可されていないメンバー」がいた場合の動作
    #   'Report' : 情シスにメール通知のみ（導入初期はこちらで様子を見る）
    #   'Remove' : 通知したうえで削除（付与日に自分で別の管理者アカウントを作る等の抜け道を塞ぐ）
    #   'None'   : 何もしない
    # 次のものは常に許可: ローカルの Administrator (RID 500)、Domain Admins (RID 512)、付与中のユーザー
    UnknownAdminAction  = 'Report'

    # 上記以外に許可する管理者（名前）。PC 側で SID に解決できない名前が1つでもあると、その回は削除せず通知のみになる
    AllowedAdmins       = @(
        # 'CORP\HelpDesk-Admins'
        # 'CORP\LA_%COMPUTERNAME%' のような変数は使えません
    )
    # 許可する管理者（SID で指定する場合）
    AllowedAdminSids    = @(
        # 'S-1-5-21-xxxxxxxxxx-xxxxxxxxxx-xxxxxxxxxx-1234'
    )
}
