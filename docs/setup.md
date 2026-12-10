# 構築手順

ドメインを `CORP`、配布用の共有フォルダを `\\fs01\TempAdminDist$` として説明します。実際の値に読み替えてください。

構成要素は 2 つだけです。

| 構成要素 | 役割 |
|---|---|
| Google Workspace（フォーム + スプレッドシート + Apps Script） | 申請・承認・台帳・メール通知、PC からの問い合わせに答える API |
| 社員 PC（TempAdmin.exe + エージェント） | 「付与」「完了」ボタン、ローカル Administrators の操作、期限切れの自動解除 |

---

## 1. Google Workspace 側（申請・承認）

> スプレッドシートと Apps Script は、**情シスの共有アカウント**（個人ではなく部署用のアカウント）で作成することを推奨します。
> Web アプリは「デプロイしたユーザー」の権限で動くため、担当者の退職・異動で止まらないようにするためです。

### 1-1. スプレッドシートとスクリプトの作成

1. Google ドライブで新しいスプレッドシートを作成（例: `管理者権限申請_管理台帳`）
2. `拡張機能 → Apps Script` を開く
3. `プロジェクトの設定` → 「`appsscript.json` マニフェスト ファイルをエディタで表示する」にチェック
4. 本リポジトリの `gas/Code.gs`、`gas/Approval.html`（`+` → HTML、名前は `Approval`）、`gas/appsscript.json` の内容をそれぞれ貼り付けて保存

### 1-2. スクリプト プロパティの設定

`プロジェクトの設定 → スクリプト プロパティ` に以下を追加します。

| プロパティ | 例 | 説明 |
|---|---|---|
| `IT_APPROVERS` | `it-a@example.co.jp,it-b@example.co.jp` | 情シス承認者（カンマ区切り）。上長承認後、**各自に個別の承認リンク**が届く。誰か1人が承認すればよい |
| `IT_NOTIFY` | `it-team@example.co.jp` | 警告（想定外の管理者検知・剥奪未確認など）の通知先（省略時は `IT_APPROVERS`） |
| `MAX_DAYS_AHEAD` | `30` | 何日先まで申請可能か（省略時 30） |

### 1-3. setup() の実行

エディタ上部の関数選択で `setup` を選び「実行」。初回は権限の承認を求められるので許可します。実行後に次ができます。

- シート `Requests`（申請台帳）/ `Employees`（従業員マスタ）/ `AuditLog`（監査ログ）
- 申請用 Googleフォーム（URL は実行ログに表示。フォームの回答シートも自動で追加されますが、システムは `Requests` を使います）
- スクリプト プロパティ `API_KEY`（PC エージェント用）、`FORM_ID`、`SPREADSHEET_ID`
- トリガー（フォーム送信時、毎日 12 時の期限切れ処理・剥奪漏れチェック）

### 1-4. Web アプリとしてデプロイ

1. `デプロイ → 新しいデプロイ → 種類: ウェブアプリ`
2. 次のユーザーとして実行: **自分**、アクセスできるユーザー: **全員**
3. 表示された URL（`https://script.google.com/macros/s/..../exec`）を、スクリプト プロパティ `WEBAPP_URL` に設定

> **「全員」にする理由**: PC のエージェント（SYSTEM 権限で動き、Google にログインしていない）が API を呼ぶためです。
> API は `API_KEY` で保護されており、できるのは「指定 PC・ユーザーの本日の承認有無の確認」と「付与・解除の報告」だけです（承認状態は変更できません）。
> 承認画面は、承認者ごとに発行した推測不能なトークン（シートにはハッシュのみ保存）で保護しています。
> メールのリンクを開いただけでは承認されず、画面上のボタンを押す必要があります。
>
> Google Workspace の管理ポリシーで「全員」アクセスが禁止されている場合は、管理コンソール側で許可が必要です。

> **コードを修正したとき**: `デプロイ → デプロイを管理 → 編集（鉛筆）→ バージョン: 新バージョン` で更新してください。
> 「新しいデプロイ」にすると URL が変わり、PC 側の設定変更が必要になります。

### 1-5. 従業員マスタ（Employees シート）

| メール | 氏名 | ADユーザー名 | 上長メール | 有効 |
|---|---|---|---|---|
| taro.yamada@example.co.jp | 山田 太郎 | t.yamada | hanako.sato@example.co.jp | TRUE |

- **メール**: Google アカウントのメール（フォームで自動収集されるもの）
- **ADユーザー名**: PC にサインインするときのユーザー名（`sAMAccountName`、ドメイン名は付けない）。PC 側はこの名前で本人確認します
- **有効**: `FALSE` にするとその人は申請できなくなります

AD の `mail` / `manager` 属性が整備されていれば、次で CSV を作ってシートに貼り付けられます（RSAT の AD モジュールが必要）。

```powershell
.\tools\Export-EmployeeMaster.ps1 -SearchBase 'OU=Users,OU=Corp,DC=corp,DC=example,DC=local' -OutFile .\employees.csv
```

### 1-6. 権限の設定（重要）

- スプレッドシートの**編集者は情シスの最小限のメンバーに限定**してください。
  編集者は `状態` 列を書き換えて承認を経ずに「承認済み」にできてしまいます。
- `Requests` シートは `データ → シートと範囲を保護` で編集者を限定することを推奨します。

---

## 2. 配布物の準備

### 2-1. TempAdmin.exe のビルド

任意の Windows PC（管理者権限不要）で実行します。Windows 標準の .NET Framework 4.x の C# コンパイラを使うので、Visual Studio 等のインストールは不要です。

```cmd
cd client\exe
build.cmd
```

`client\exe\TempAdmin.exe` ができます。

> 社内のコード署名証明書があれば、EXE と PowerShell スクリプトに署名することを推奨します（`signtool sign` / `Set-AuthenticodeSignature`）。
> スマートスクリーンや EDR で警告・ブロックされる場合は、配布先パスや署名で許可してください。

### 2-2. 設定ファイル

`client\config.sample.psd1` をコピーして `config.psd1` を作り、`ApiUrl` に 1-4 の Web アプリ URL を設定します。

| 設定 | 説明 |
|---|---|
| `ApiUrl` | GAS Web アプリの URL |
| `Proxy` | 社内プロキシ経由でインターネットに出る場合のプロキシ URL（SYSTEM で動くためブラウザの設定は使われない） |
| `ExpireRebootMinutes` | 期限切れ・取消時、サインイン中なら何分後に再起動するか（既定 10） |
| `UnknownAdminAction` | 許可されていない Administrators メンバーを見つけたときの動作。導入初期は `Report`（通知のみ）、運用が安定したら `Remove`（削除）を推奨 |
| `AllowedAdmins` / `AllowedAdminSids` | 常に許可する管理者（ヘルプデスク用グループなど）。ローカル Administrator（RID 500）と Domain Admins は自動で許可 |

### 2-3. 配布用共有フォルダ

`\\fs01\TempAdminDist$` を作成し、次のファイルを置きます。

| ファイル | 元 |
|---|---|
| `Install-TempAdminClient.ps1` | `client\Install-TempAdminClient.ps1` |
| `TempAdminAgent.ps1` | `client\TempAdminAgent.ps1` |
| `TempAdmin.exe` | 2-1 でビルドしたもの |
| `config.psd1` | 2-2 で作成したもの |
| `apikey.txt` | スクリプト プロパティ `API_KEY` の値だけを書いたテキスト |

**アクセス権**: `apikey.txt` を含むため、共有・NTFS とも **`Domain Computers` に読み取り、情シスにフルコントロール** とし、
`Domain Users` / `Authenticated Users` には権限を与えないでください（スタートアップスクリプトは PC のコンピューターアカウントで読み込みます）。

---

## 3. GPO で PC に配布

社員 PC の OU にリンクした GPO（例: `TempAdmin - Client`）を作成します。

### 3-1. スタートアップスクリプト

`コンピューターの構成 → ポリシー → Windows の設定 → スクリプト（スタートアップ/シャットダウン）→ スタートアップ → PowerShell スクリプト`

| 項目 | 値 |
|---|---|
| スクリプト名 | `\\fs01\TempAdminDist$\Install-TempAdminClient.ps1` |
| パラメーター | `-SourceDir \\fs01\TempAdminDist$` |

PC の起動ごとに実行され、未インストールならインストール、配布物が更新されていれば更新します。インストール内容:

- `C:\Program Files\TempAdmin\`: `TempAdmin.exe`、`TempAdminAgent.ps1`、`config.psd1`（一般ユーザーは読み取りのみ）
- `C:\ProgramData\TempAdmin\`: 状態表示・結果ファイル（一般ユーザーは読み取りのみ）
- `C:\ProgramData\TempAdmin\private\`: API キー、付与状態、ログ、未送信の報告（SYSTEM / Administrators のみ）
- タスク `\TempAdmin\Grant`、`\TempAdmin\Complete`（SYSTEM で実行、**一般ユーザーが起動だけできる**よう権限設定）
- タスク `\TempAdmin\Enforce`（SYSTEM、起動時と毎日 0:00:30 から 1 時間ごと）
- スタートメニューとデスクトップに「管理者権限ツール」のショートカット

あわせて次の設定を推奨します。

- `コンピューターの構成 → ポリシー → 管理用テンプレート → システム → ログオン →「コンピューターの起動時およびログオン時に常にネットワークを待つ」`: 有効
  （スタートアップスクリプトが共有フォルダを読めるように）
- PowerShell のスクリプト実行がポリシーで禁止されている場合は、署名するか `AllSigned` / `RemoteSigned` 等で許可してください。タスクは `-ExecutionPolicy Bypass` で実行しています。

> テスト時は、PC 上で管理者として手動実行してもインストールできます:
> `powershell -ExecutionPolicy Bypass -File \\fs01\TempAdminDist$\Install-TempAdminClient.ps1 -SourceDir \\fs01\TempAdminDist$`

### 3-2. 既存の GPO との競合に注意

**「制限されたグループ」や GPP の「すべてのメンバーを削除する」で Administrators の中身を固定している場合**、
GPO 更新（約 90 分ごと）のたびに一時的に追加したユーザーが外れてしまいます。対象 PC ではそれらの設定を外し、
代わりにエージェントの `UnknownAdminAction = 'Remove'` で許可リスト外のメンバーを削除する運用にしてください。

---

## 4. 動作確認

テスト用の PC とユーザーで、以下を確認します。

| # | 手順 | 期待結果 |
|---|---|---|
| 1 | 申請せずに「管理者権限ツール」→「付与」 | 「本日この PC で承認済みの申請がありません」 |
| 2 | 利用日 = **今日** で申請 → 上長承認 → 情シス承認 | 各段階でメール。`Requests` の状態が「承認済み」 |
| 3 | 「付与」 | 「再起動するとAdmin権限が付きます」→「はい」で再起動。`Requests` の付与状況が「付与済み」 |
| 4 | 再起動後、インストーラーを実行 | UAC で「はい」を押すだけで昇格できる（パスワード入力不要） |
| 5 | 「完了」 | 「Admin権限の解除を行います。PCを再起動します。」→ OK → 再起動。付与状況が「剥奪済み（完了ボタン）」 |
| 6 | 再起動後、インストーラーを実行 | 管理者の資格情報を求められる（昇格できない） |
| 7 | 同じ日にもう一度「付与」 | 「本日の申請はすでに完了済みです」 |
| 8 | 別の申請で付与 → `Requests` の状態を「取消」に変更 → タスク `\TempAdmin\Enforce` を手動実行 | 解除され、10 分後の再起動予告が表示される |
| 9 | 付与したまま 0:00 をまたぐ（または PC の電源を切って翌日起動） | 自動で解除。付与状況が「剥奪済み（日付変更による自動剥奪）」 |
| 10 | 付与中に `net localgroup Administrators testuser2 /add` → Enforce を手動実行 | 情シスに警告メール（`Remove` 設定なら削除も） |

エージェントのログ: `C:\ProgramData\TempAdmin\private\logs\agent_yyyyMM.log` と、イベントビューアー（アプリケーション、ソース `TempAdmin`）。
