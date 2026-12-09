# 構築手順

以下、ドメインを `CORP`（`corp.example.local`）、グループのプレフィックスを `LA_` として説明します。
実際の値に読み替えてください。

---

## 1. Active Directory の準備

### 1-1. OU の作成

一時管理者グループ専用の OU を作ります。**このOUには他のグループを置かないでください**
（同期スクリプトは、この OU 内の `LA_*` グループのメンバーのうち「本日有効な申請」に該当しないものを全て削除します）。

```powershell
New-ADOrganizationalUnit -Name 'TempLocalAdmin' -Path 'OU=Groups,DC=corp,DC=example,DC=local' -ProtectedFromAccidentalDeletion $true
```

### 1-2. サービスアカウント（推奨: gMSA）

```powershell
# gMSA を使う場合（同期サーバー名を SYNC01 とする）
New-ADServiceAccount -Name 'gmsa-tempadmin' -DNSHostName 'gmsa-tempadmin.corp.example.local' `
  -PrincipalsAllowedToRetrieveManagedPassword 'SYNC01$'
# 同期サーバー上で
Install-ADServiceAccount gmsa-tempadmin
Test-ADServiceAccount gmsa-tempadmin
```

gMSA が使えない場合は通常のユーザーアカウント（例: `svc-tempadmin`、パスワード無期限・対話ログオン拒否）でも構いません。
いずれの場合も、同期サーバーのローカルセキュリティポリシーで **「バッチジョブとしてログオン」** 権限を付与してください。

### 1-3. 権限の委任（最小権限）

サービスアカウントには **TempLocalAdmin OU 内のグループの作成と、member 属性の書き込みだけ** を委任します。
Domain Admins などの強い権限は不要です（付けないでください）。

```cmd
dsacls "OU=TempLocalAdmin,OU=Groups,DC=corp,DC=example,DC=local" /I:T /G "CORP\gmsa-tempadmin$:CCDC;group"
dsacls "OU=TempLocalAdmin,OU=Groups,DC=corp,DC=example,DC=local" /I:S /G "CORP\gmsa-tempadmin$:WP;member;group"
```

### 1-4. （任意・推奨）PAM 機能でメンバーシップに有効期限を付ける

フォレスト機能レベルが Windows Server 2016 以上なら、AD の Privileged Access Management 機能を有効化すると、
グループメンバーシップに有効期限（TTL）を付けられます。同期サーバーが停止していても 24:00 に AD 側で自動的に外れるため、
剥奪の確実性が上がります。

```powershell
Enable-ADOptionalFeature 'Privileged Access Management Feature' -Scope ForestOrConfigurationSet -Target 'corp.example.local'
```

> **注意**: この機能は一度有効化すると**無効化できません**。影響を確認のうえ判断してください。
> 有効化した場合は `config.psd1` の `UsePamTtl = $true` にします。

---

## 2. GPO の作成

社員 PC がある OU（例: `OU=Clients`）にリンクする GPO を作成します（例: `TempAdmin - Client`）。
**サーバーや DC の OU にはリンクしないでください。**

### 2-1. LA グループをローカル Administrators に追加

`コンピューターの構成 → 基本設定 → コントロールパネルの設定 → ローカル ユーザーとグループ`
→ 新規作成 → ローカル グループ

| 項目 | 値 |
|---|---|
| 操作 | 更新 |
| グループ名 | `Administrators (ビルトイン)` |
| メンバー | 追加 → 名前に **`CORP\LA_%ComputerName%`** と直接入力（「...」ボタンで検索しない）、操作「このグループに追加」 |

- `%ComputerName%` は各 PC 上で PC 名に展開されます。1つの GPO で全 PC に対応できます。
- AD にグループが存在しないと適用時にエラーになるため、事前に `New-LocalAdminGroups.ps1` で全 PC 分を作成しておきます（手順 4）。

#### （推奨）Administrators の構成を強制する

管理者権限がある日に、社員が自分のアカウントを直接 Administrators に追加すると、翌日以降も権限が残ってしまいます。
これを防ぐには、上記の項目で **「すべてのメンバー ユーザーを削除する」「すべてのメンバー グループを削除する」** にチェックを入れ、
残すべきメンバーを明示的に追加します。GPO 更新のたびに Administrators の中身がリセットされます。

- `CORP\LA_%ComputerName%`
- `CORP\Domain Admins`（またはヘルプデスク用グループ）
- ローカルの `Administrator`（Windows LAPS で管理している場合は必須。名前を変えている場合はその名前）
- その他、業務上必要な管理アカウント

> いきなり全 PC に適用せず、検証用 OU でテストしてから展開してください。リストの漏れがあると管理アカウントが外れます。

### 2-2. UAC の設定（既定値の確認）

`コンピューターの構成 → ポリシー → Windows の設定 → セキュリティの設定 → ローカル ポリシー → セキュリティ オプション`

| ポリシー | 値 |
|---|---|
| ユーザー アカウント制御: 標準ユーザーに対する昇格時のプロンプトの動作 | **資格情報を要求する**（既定値） |
| ユーザー アカウント制御: 管理者承認モードですべての管理者を実行する | 有効（既定値） |

標準ユーザーが UAC で**自分の ID/パスワード**を入力すると、新しいログオンとして DC からグループ情報が取り直されるため、
**サインアウトし直さなくても**当日付与された権限で昇格できます。

### 2-3. （推奨）PC 側の取り残し対策タスク

AD グループから外しても、次のケースでは権限が残る可能性があります。

| ケース | 理由 | 対策 |
|---|---|---|
| 利用日にサインインし直し、そのまま日付をまたいだ | サインイン時のトークンに権限が入ったまま | `-Mode Check`: 0:05 / ロック解除時に検知し、警告後サインアウト |
| 社外で VPN 未接続のまま翌日以降に使う | キャッシュ資格情報にグループ情報が残る | `-Mode System`: 0:05 / 起動時に Administrators から LA グループを外す。DC に繋がったら GPO で戻す |

#### スクリプトの配布

`コンピューターの構成 → 基本設定 → Windows の設定 → ファイル`

| 項目 | 値 |
|---|---|
| ソース | `\\corp.example.local\NETLOGON\TempAdmin\Enforce-TempAdmin.ps1` |
| 宛先 | `C:\Program Files\TempAdmin\Enforce-TempAdmin.ps1` |

> **重要**: SYSTEM で実行するスクリプトは、一般ユーザーが書き換えられない場所（`C:\Program Files` 配下）に置いてください。
> `C:\ProgramData` 配下などユーザーが書き込める場所に置くと、権限昇格の穴になります。

#### タスク 1: SYSTEM（コンピューターの構成）

`コンピューターの構成 → 基本設定 → コントロールパネルの設定 → スケジュールされたタスク` → 新規 → スケジュールされたタスク (Windows 7 以降)

- 全般: 名前 `TempAdmin-System`、ユーザー `NT AUTHORITY\System`、「最上位の特権で実行する」
- トリガー: ① スタートアップ時（遅延 2 分） ② 毎日 0:05
- 操作: `powershell.exe`
  引数: `-NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Program Files\TempAdmin\Enforce-TempAdmin.ps1" -Mode System`
- 設定: 「スケジュールされた時刻にタスクを開始できなかった場合、すぐにタスクを実行する」

#### タスク 2・3: ユーザー（ユーザーの構成）

`ユーザーの構成 → 基本設定 → コントロールパネルの設定 → スケジュールされたタスク` → 新規 → スケジュールされたタスク (Windows 7 以降)
（この GPO を社員ユーザーの OU にもリンクするか、別 GPO にしてください）

| | TempAdmin-Logon | TempAdmin-Check |
|---|---|---|
| ユーザー | `%LogonDomain%\%LogonUser%`、「ユーザーがログオンしているときのみ実行する」 | 同左 |
| トリガー | ログオン時 | ① 毎日 0:05 ② ワークステーションのロック解除時 |
| 引数 | `-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "C:\Program Files\TempAdmin\Enforce-TempAdmin.ps1" -Mode Logon` | `... -Mode Check` |
| 設定 | ― | 「スケジュールされた時刻に…すぐにタスクを実行する」 |

---

## 3. Google Workspace 側（申請・承認）

> スプレッドシートと Apps Script は、**情シスの共有アカウント**（個人ではなく部署用のアカウント）で作成することを推奨します。
> Web アプリは「デプロイしたユーザー」の権限で動くため、担当者の退職・異動で止まらないようにするためです。

### 3-1. スプレッドシートとスクリプトの作成

1. Google ドライブで新しいスプレッドシートを作成（例: `管理者権限申請_管理台帳`）
2. `拡張機能 → Apps Script` を開く
3. `プロジェクトの設定` → 「`appsscript.json` マニフェスト ファイルをエディタで表示する」にチェック
4. 本リポジトリの `gas/Code.gs`、`gas/Approval.html`（`+` → HTML、名前は `Approval`）、`gas/appsscript.json` の内容をそれぞれ貼り付けて保存

### 3-2. スクリプト プロパティの設定

`プロジェクトの設定 → スクリプト プロパティ` に以下を追加します。

| プロパティ | 例 | 説明 |
|---|---|---|
| `IT_APPROVERS` | `it-a@example.co.jp,it-b@example.co.jp` | 情シス承認者（カンマ区切り）。上長承認後、**各自に個別の承認リンク**が届く。誰か1人が承認すればよい |
| `IT_NOTIFY` | `it-team@example.co.jp` | 無効な申請・付与エラーなどの通知先（省略時は `IT_APPROVERS`） |
| `MAX_DAYS_AHEAD` | `30` | 何日先まで申請可能か（省略時 30） |

### 3-3. setup() の実行

エディタ上部の関数選択で `setup` を選び「実行」。初回は権限の承認を求められるので許可します。

実行後に次ができます。

- シート `Requests` / `Employees` / `AuditLog`
- 申請用 Googleフォーム（フォームの URL は実行ログに表示されます。フォームの回答シートも自動で追加されますが、システムは `Requests` シートを使います）
- スクリプト プロパティ `API_KEY`（同期サーバー用）、`FORM_ID`、`SPREADSHEET_ID`
- トリガー（フォーム送信時、毎日 1 時の期限切れ処理）

### 3-4. Web アプリとしてデプロイ

1. `デプロイ → 新しいデプロイ → 種類: ウェブアプリ`
2. 次のユーザーとして実行: **自分**、アクセスできるユーザー: **全員**
3. デプロイして表示された URL（`https://script.google.com/macros/s/..../exec`）を、スクリプト プロパティ `WEBAPP_URL` に設定

> **「全員」にする理由**: 同期サーバーが Google ログインなしで API を呼ぶためです。
> 承認画面は、承認者ごとに発行した推測不能なトークン（256bit 相当、シートにはハッシュのみ保存）で保護しています。
> また、メールのリンクを開いただけでは承認されず、画面上のボタンを押す必要があります（メールセキュリティ製品のリンク自動スキャンで誤承認されない）。
>
> Google Workspace の管理ポリシーで「全員」アクセスが禁止されている場合は、管理コンソール側で許可するか、
> API 部分を別プロジェクトに分ける等の対応が必要です。

> **コードを修正したとき**: `デプロイ → デプロイを管理 → 編集（鉛筆）→ バージョン: 新バージョン` で更新してください。
> 「新しいデプロイ」にすると URL が変わります。

### 3-5. 従業員マスタ（Employees シート）

| メール | 氏名 | ADユーザー名 | 上長メール | 有効 |
|---|---|---|---|---|
| taro.yamada@example.co.jp | 山田 太郎 | t.yamada | hanako.sato@example.co.jp | TRUE |

- **メール**: Google アカウントのメール（フォームで自動収集されるもの）
- **ADユーザー名**: `sAMAccountName`（ドメイン名は付けない）
- **有効**: `FALSE` にするとその人は申請できなくなります

AD の `mail` / `manager` 属性が整備されていれば、同期サーバーで次を実行して CSV を作り、シートに貼り付けられます。

```powershell
.\Export-EmployeeMaster.ps1 -SearchBase 'OU=Users,OU=Corp,DC=corp,DC=example,DC=local' -OutFile .\employees.csv
```

### 3-6. 権限の設定（重要）

- スプレッドシートの**編集者は情シスの最小限のメンバーに限定**してください。
  編集者は `状態` 列を書き換えて承認を経ずに権限を付与できてしまいます。
- `Requests` シートは `データ → シートと範囲を保護` で編集者を限定することを推奨します。
- Apps Script のスクリプト プロパティ（API キー）も、編集者なら閲覧できます。

---

## 4. 同期サーバー

### 4-1. 前提

- ドメイン参加の Windows Server（既存の管理サーバーで可）
- RSAT の AD PowerShell モジュール: `Install-WindowsFeature RSAT-AD-PowerShell`
- 外向き HTTPS で `script.google.com` と `script.googleusercontent.com` に接続できること（プロキシ経由の場合は WinHTTP / .NET のプロキシ設定を確認）
- サーバーの時刻・タイムゾーンが正しいこと（日本時間）

### 4-2. 配置

```powershell
New-Item -ItemType Directory C:\TempAdmin, C:\TempAdmin\secret, C:\TempAdmin\logs
Copy-Item .\onprem\* C:\TempAdmin\
Copy-Item C:\TempAdmin\config.sample.psd1 C:\TempAdmin\config.psd1
notepad C:\TempAdmin\config.psd1    # ApiUrl, GroupOU, AllowedComputerOUs, AllowedUserOUs などを設定
```

`ApiUrl` は手順 3-4 の Web アプリ URL です。

### 4-3. API キーの保存

スクリプト プロパティ `API_KEY` の値をファイルに保存し、サービスアカウントと Administrators だけが読めるようにします。

```powershell
Set-Content C:\TempAdmin\secret\apikey.txt -Value '<API_KEYの値>' -NoNewline
icacls C:\TempAdmin\secret /inheritance:r /grant:r "Administrators:(OI)(CI)F" "SYSTEM:(OI)(CI)F" "CORP\gmsa-tempadmin$:(OI)(CI)R"
icacls C:\TempAdmin\logs /grant "CORP\gmsa-tempadmin$:(OI)(CI)M"
```

### 4-4. グループの事前作成

```powershell
cd C:\TempAdmin
.\New-LocalAdminGroups.ps1 -WhatIf   # 作成予定の確認
.\New-LocalAdminGroups.ps1
```

作成後、PC 側で GPO が反映されるまで（再起動または最大 90 分程度）待ちます。PC 上で次のように確認できます。

```cmd
net localgroup Administrators
```

`CORP\LA_<PC名>` が表示されれば OK です。

> サービスアカウント以外（管理者）で実行した場合、作成したグループの所有者が実行者になります。動作に支障はありません。

### 4-5. タスクの登録

```powershell
.\Register-SyncTask.ps1 -Account 'CORP\gmsa-tempadmin$'
```

`\TempAdmin\TempAdmin-Sync`（0:00:30 から 15 分ごと）と `\TempAdmin\TempAdmin-Groups`（毎日 6:00）が登録されます。

---

## 5. 動作確認

テスト用の PC とユーザーで、以下を確認します。

| # | 手順 | 期待結果 |
|---|---|---|
| 1 | テストユーザーで、利用日 = **今日** で申請 | 申請者に受付メール、上長に承認依頼メール |
| 2 | 上長メールのリンク → 承認 | 情シス承認者全員に個別の承認依頼メール |
| 3 | 情シスメールのリンク → 承認 | 申請者に承認メール。`Requests` の状態が「承認済み」 |
| 4 | 同期サーバーで `.\Sync-TempAdmin.ps1 -WhatIf` → 問題なければ `.\Sync-TempAdmin.ps1` | `LA_<PC名>` にユーザーが追加、付与状況が「付与済み」、申請者に付与メール |
| 5 | テスト PC で適当なインストーラーを実行し、UAC で自分の ID/パスワードを入力 | 昇格できる |
| 6 | `Requests` の状態を「取消」に変更 → `.\Sync-TempAdmin.ps1` | グループから削除、付与状況が「剥奪済み」 |
| 7 | 再度 UAC で昇格を試す | 昇格できない |
| 8 | 手動で別ユーザーを `LA_<PC名>` に追加 → `.\Sync-TempAdmin.ps1` | 自動で削除される |
| 9 | 0:00 をまたいだ実運用テスト（実際の翌日剥奪、`TempAdmin-Check` の警告とサインアウト） | 翌日 0:15 までに剥奪 |

ログは `C:\TempAdmin\logs\sync_yyyyMMdd.log` に出力されます。
