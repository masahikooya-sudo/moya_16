# 一時的ローカル管理者権限 申請・付与ツール

社員が申請フォームで「管理者権限を使いたい日」を申請し、**上長承認 → 情シス承認** が完了すると、
その日に自分の PC で **管理者権限ツール（TempAdmin.exe）** の「付与」ボタンから管理者権限を付けられる仕組みです。
作業が終わったら「完了」ボタンで解除します。押し忘れても日付が変わると自動で解除されます。

- 対象: **Windows PC（AD ドメイン参加）** / 申請基盤: **Google Workspace（Googleフォーム + スプレッドシート + Apps Script）**
- 情シスの作業は「申請内容を見て承認ボタンを押す」だけ（手動・リモートでのインストール対応が不要に）
- 同期サーバーや AD の変更は不要。PC はインターネット（Google）に繋がっていれば使える（VPN 不要）

## 社員の操作

```mermaid
sequenceDiagram
  actor U as 社員
  participant F as 申請フォーム
  participant A as 上長・情シス
  participant T as 管理者権限ツール<br>(TempAdmin.exe)
  participant S as エージェント<br>(SYSTEM 権限)
  participant G as Google (承認台帳)
  U->>F: 利用日・PC名・ソフトを申請
  F->>A: 承認依頼メール
  A->>G: 上長承認 → 情シス承認
  Note over U,G: ── 利用日 ──
  U->>T: 「付与」
  T->>S: タスク \TempAdmin\Grant を起動
  S->>G: 本日・この PC・このユーザーの承認を確認
  S->>S: ローカル Administrators に追加
  T-->>U: 「再起動するとAdmin権限が付きます」
  U->>U: PC 再起動 → インストール作業
  U->>T: 「完了」
  T-->>U: 「Admin権限の解除を行います。PCを再起動します。」
  T->>S: タスク \TempAdmin\Complete を起動
  S->>S: Administrators から削除
  S->>G: 完了を報告
  T->>U: PC 再起動
```

## 押し忘れ・不正への対策

| 状況 | 動作 |
|---|---|
| 「完了」を押し忘れた | エージェント（毎日 0:00・1 時間ごと・起動時）が利用日を過ぎた付与を自動で解除。サインイン中なら警告を出して 10 分後に再起動 |
| PC の電源が切れていた / オフライン | 次回起動時に PC 内だけで判定して解除（ネット接続不要）。報告は後で再送 |
| 利用日の途中で情シスが申請を取り消した | 1 時間以内に検知して解除・再起動 |
| 管理者の日に、別の管理者アカウントを作る・状態ファイルを消す等 | 許可リスト外の Administrators メンバーを検知して情シスへメール（設定で自動削除も可） |
| PC から剥奪の報告が来ない | 翌日 12:00 に情シスへ警告メール |
| 承認なしで「付与」 / 他人の PC・他人の申請 | Google 側で「本日・PC 名・AD ユーザー名」が一致する承認済み申請がなければ付与しない |
| 一般ユーザーによるエージェントの改ざん | プログラムは `C:\Program Files`、状態・API キーは SYSTEM/Administrators だけが書き込めるフォルダに置く |

## ディレクトリ構成

```
gas/                          Google Apps Script（スプレッドシートにバインド）
  Code.gs                       申請受付・承認フロー・メール・PC エージェント向け API
  Approval.html                 承認画面
  appsscript.json               マニフェスト
client/                       社員 PC 側
  exe/TempAdmin.cs              管理者権限ツール（WinForms）のソース
  exe/build.cmd                 TempAdmin.exe のビルド（Windows 標準の csc.exe を使用、追加インストール不要）
  exe/app.manifest
  TempAdminAgent.ps1            SYSTEM 権限で動くエージェント（付与・完了・自動解除・監視）
  Install-TempAdminClient.ps1   PC へのインストール（GPO スタートアップスクリプトで配布）
  config.sample.psd1            エージェント設定のひな形
tools/
  Export-EmployeeMaster.ps1     AD から従業員マスタ CSV を出力
docs/
  setup.md                      構築手順（Google / EXE ビルド / 配布 / テスト）
  operations.md                 運用手順・セキュリティ上の注意・既知の制約
  user-guide.md                 社員向け利用マニュアル（社内ポータル掲載用）
```

## 導入の流れ（概要）

1. **Google**: スプレッドシート + Apps Script、`setup()` 実行、Web アプリのデプロイ、従業員マスタ登録 → [docs/setup.md 1章](docs/setup.md#1-google-workspace-側申請承認)
2. **EXE のビルドと配布物の準備** → [2章](docs/setup.md#2-配布物の準備)
3. **GPO で PC に配布** → [3章](docs/setup.md#3-gpo-で-pc-に配布)
4. **テスト** → [4章](docs/setup.md#4-動作確認)
5. 社員へ [利用マニュアル](docs/user-guide.md) を案内

運用中の取消・緊急停止・監査・既知の制約は [docs/operations.md](docs/operations.md) を参照してください。
