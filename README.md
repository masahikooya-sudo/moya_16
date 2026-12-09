# 一時的ローカル管理者権限 申請・自動付与システム

社員が申請フォームから「管理者権限を使いたい日」を申請し、**上長承認 → 情シス承認** が完了すると、
**その日の 0:00〜23:59 だけ** 自分の PC のローカル管理者権限が自動で付与され、日付が変わると自動で剥奪される仕組みです。

- 対象環境: **Windows PC（オンプレ AD ドメイン参加）** / 申請基盤: **Google Workspace（Googleフォーム + スプレッドシート + Apps Script）**
- 情シスの作業は「申請内容を見て承認ボタンを押す」だけになります（手動・リモートでのインストール対応が不要に）

## 仕組み

```mermaid
flowchart LR
  subgraph Google Workspace
    F[Googleフォーム<br>申請] --> S[(スプレッドシート<br>Requests / Employees / AuditLog)]
    S <--> G[Apps Script<br>承認画面・メール・API]
  end
  U[社員] -- 申請 --> F
  G -- 承認依頼メール --> M[上長] -- 承認 --> G
  G -- 承認依頼メール --> I[情シス] -- 承認 --> G
  subgraph 社内
    Y[同期サーバー<br>Sync-TempAdmin.ps1<br>15分ごと] -- グループ追加/削除 --> AD[(Active Directory<br>LA_&lt;PC名&gt;)]
    AD -- GPO: LA_%ComputerName% を<br>ローカル Administrators に --> PC[社員PC]
    PC -. 保険: 日付またぎ/オフライン対策<br>Enforce-TempAdmin.ps1 .- PC
  end
  Y -- HTTPS ポーリング<br>（社内→外向きのみ） --> G
```

### ポイント

| 項目 | 方式 |
|---|---|
| 権限を与える単位 | PC ごとの AD グループ `LA_<PC名>`。GPO（基本設定 → ローカルユーザーとグループ）で各 PC の Administrators に `CORP\LA_%ComputerName%` を入れておく。普段は空。 |
| 付与 | 同期サーバーが利用日当日に申請者を `LA_<PC名>` に追加。申請者は UAC の画面で**自分の ID/パスワード**を入力すれば昇格できる（サインアウト不要）。 |
| 剥奪 | 同期サーバーが 0:00 過ぎに「本日有効な申請」に該当しないメンバーを**全員**削除（突き合わせ方式）。手動で入れられたメンバーも消える。 |
| サーバー停止時 | API 不通時は「付与すべき人なし」とみなして全員削除。さらに任意で AD の PAM 機能（メンバーシップ有効期限）を使えば、同期サーバーが止まっていても 24:00 で AD 側が自動失効。 |
| PC 側の取り残し対策 | 日付をまたいでサインインしたままのセッション、オフライン（キャッシュ資格情報）で権限が残る問題を、PC 側のスケジュールタスクで塞ぐ（任意・推奨）。 |
| 通信 | 社内 → Google への HTTPS（ポーリング）のみ。社内へのインバウンド開放は不要。 |
| 承認の本人性 | 承認リンクは承認者ごとに個別のワンタイムトークン（シートにはハッシュのみ保存）。誰が承認したかを記録。 |
| 監査 | スプレッドシートの `AuditLog`、同期サーバーのログ、DC のセキュリティログ（4728/4729）。 |

### 申請の状態遷移

```mermaid
stateDiagram-v2
  [*] --> 上長承認待ち: フォーム送信
  [*] --> 無効: マスタ未登録・日付不正など
  上長承認待ち --> 情シス承認待ち: 上長承認
  上長承認待ち --> 却下
  情シス承認待ち --> 承認済み: 情シス承認
  情シス承認待ち --> 却下
  上長承認待ち --> 期限切れ: 利用日を過ぎた
  情シス承認待ち --> 期限切れ
  承認済み --> 取消: 情シスが手動で変更
  state 承認済み {
    [*] --> 未付与
    未付与 --> 付与済み: 利用日 0:00〜
    付与済み --> 剥奪済み: 翌日 0:00〜
  }
```

## ディレクトリ構成

```
gas/                         Google Apps Script（スプレッドシートにバインド）
  Code.gs                      申請受付・承認フロー・メール・同期サーバー向け API
  Approval.html                承認画面
  appsscript.json              マニフェスト
onprem/                      同期サーバー（ドメイン参加の Windows Server）
  Sync-TempAdmin.ps1           付与・剥奪の同期（15分ごと）
  New-LocalAdminGroups.ps1     全 PC 分の LA_<PC名> グループを事前作成（1日1回）
  Register-SyncTask.ps1        上記をタスクスケジューラに登録
  Export-EmployeeMaster.ps1    AD から従業員マスタ CSV を出力
  TempAdminCommon.ps1          共通関数
  config.sample.psd1           設定ファイルのひな形
client/                      社員 PC（GPO で配布）
  Enforce-TempAdmin.ps1        日付またぎ・オフライン時の権限取り残し対策
docs/
  setup.md                     構築手順（AD / GPO / GAS / 同期サーバー / テスト）
  operations.md                運用手順・セキュリティ上の注意・既知の制約
  user-guide.md                社員向け利用マニュアル（社内ポータル掲載用）
```

## 導入の流れ（概要）

1. **AD**: グループ用 OU 作成、サービスアカウントへの権限委任 → [docs/setup.md#1](docs/setup.md#1-active-directory-の準備)
2. **GPO**: `CORP\LA_%ComputerName%` を Administrators に追加する GPO、UAC 設定、PC 側保険タスク → [docs/setup.md#2](docs/setup.md#2-gpo-の作成)
3. **Google**: スプレッドシート + Apps Script、`setup()` 実行、Web アプリのデプロイ、従業員マスタ登録 → [docs/setup.md#3](docs/setup.md#3-google-workspace-側申請承認)
4. **同期サーバー**: スクリプト配置、API キー設定、タスク登録 → [docs/setup.md#4](docs/setup.md#4-同期サーバー)
5. **テスト** → [docs/setup.md#5](docs/setup.md#5-動作確認)
6. 社員へ [利用マニュアル](docs/user-guide.md) を案内

運用中の取消・緊急停止・監査・既知の制約は [docs/operations.md](docs/operations.md) を参照してください。
