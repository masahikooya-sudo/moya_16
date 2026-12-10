/**
 * 一時的ローカル管理者権限 申請・承認システム (Google Apps Script)
 *
 * スプレッドシートにバインドして使用する。
 *   申請(Googleフォーム) → 上長承認 → 情シス承認 → APPROVED
 * 利用日当日、社員が PC で TempAdmin.exe の「付与」を押すと、PC 側エージェント
 * (client/TempAdminAgent.ps1, SYSTEM 権限) がこの API で承認を確認し、ローカル Administrators に追加する。
 * 「完了」または日付が変わった時点で外され、結果がこの API に報告される。
 *
 * 初回は setup() を手動実行すること（docs/setup.md 参照）。
 */

// ===================================================================
// 定数
// ===================================================================
const TZ = 'Asia/Tokyo';
const SHEET_REQUESTS = 'Requests';
const SHEET_EMPLOYEES = 'Employees';
const SHEET_AUDIT = 'AuditLog';

const STATUS = {
  PENDING_MANAGER: '上長承認待ち',
  PENDING_IT: '情シス承認待ち',
  APPROVED: '承認済み',
  REJECTED: '却下',
  CANCELLED: '取消',
  INVALID: '無効',
  EXPIRED: '期限切れ',
};

const GRANT = {
  NONE: '',
  GRANTED: '付与済み',
  REVOKED: '剥奪済み',
  ERROR: 'エラー',
};

// Requests シートの列定義（key は内部名、header はシート上の見出し）
const FIELDS = [
  ['id', 'ID'],
  ['createdAt', '申請日時'],
  ['email', '申請者メール'],
  ['name', '申請者名'],
  ['adUser', 'ADユーザー名'],
  ['pc', 'PC名'],
  ['useDate', '利用日'],
  ['software', 'ソフトウェア'],
  ['source', '入手元URL'],
  ['purpose', '利用目的'],
  ['managerEmail', '上長メール'],
  ['status', '状態'],
  ['managerBy', '上長判断者'],
  ['managerAt', '上長判断日時'],
  ['managerComment', '上長コメント'],
  ['itBy', '情シス判断者'],
  ['itAt', '情シス判断日時'],
  ['itComment', '情シスコメント'],
  ['grantStatus', '付与状況'],
  ['grantedAt', '付与日時'],
  ['revokedAt', '剥奪日時'],
  ['grantMessage', '付与メッセージ'],
  ['managerTokenHash', '上長トークン(hash)'],
  ['itTokenHashes', '情シストークン(hash)'],
];
const COL = {}; // key -> 1-based column index
FIELDS.forEach(([key], i) => (COL[key] = i + 1));

// フォームの質問タイトル（setupForm() で作成。変更する場合はここも合わせる）
const Q = {
  PC: 'PC名（コンピューター名）',
  DATE: '利用日（この日の 0:00〜23:59 に管理者権限が付与されます）',
  SOFTWARE: 'インストールするソフトウェア名・バージョン',
  SOURCE: '入手元URL',
  PURPOSE: '業務上の利用目的',
};

// ===================================================================
// 設定（スクリプトプロパティ）
// ===================================================================
/**
 * 必須プロパティ:
 *   IT_APPROVERS   情シス承認者のメール（カンマ区切り）。各自に個別の承認リンクが送られる
 *   WEBAPP_URL     Webアプリとしてデプロイした URL（.../exec）
 * 任意プロパティ:
 *   IT_NOTIFY      情シスへの通知先（MLなど）。未設定なら IT_APPROVERS
 *   MAX_DAYS_AHEAD 何日先まで申請可能か（既定 30）
 *   API_KEY        PC 側エージェント用 API キー（setup() で自動生成）
 *   FORM_ID        申請フォームID（setup() で自動設定）
 */
function cfg_(name, def) {
  const v = PropertiesService.getScriptProperties().getProperty(name);
  return v === null || v === '' ? def : v;
}

function itApprovers_() {
  return String(cfg_('IT_APPROVERS', ''))
    .split(',')
    .map((s) => s.trim().toLowerCase())
    .filter(Boolean);
}

// ===================================================================
// セットアップ
// ===================================================================
/** 初回に一度だけ手動実行する。何度実行しても安全（冪等）。 */
function setup() {
  const ss = SpreadsheetApp.getActiveSpreadsheet();
  ss.setSpreadsheetTimeZone(TZ);
  PropertiesService.getScriptProperties().setProperty('SPREADSHEET_ID', ss.getId());

  // Requests
  const req = getOrCreateSheet_(ss, SHEET_REQUESTS, FIELDS.map((f) => f[1]));
  req.getRange(1, COL.useDate, req.getMaxRows(), 1).setNumberFormat('@'); // 利用日は文字列で保持
  req.getRange(1, COL.pc, req.getMaxRows(), 1).setNumberFormat('@');
  req.getRange(1, COL.adUser, req.getMaxRows(), 1).setNumberFormat('@');
  // トークン列は見せる必要がないので非表示
  req.hideColumns(COL.managerTokenHash, 2);

  // Employees（従業員マスタ）
  const emp = getOrCreateSheet_(ss, SHEET_EMPLOYEES, ['メール', '氏名', 'ADユーザー名', '上長メール', '有効']);
  emp.getRange(1, 3, emp.getMaxRows(), 1).setNumberFormat('@');

  // AuditLog
  getOrCreateSheet_(ss, SHEET_AUDIT, ['日時', '申請ID', 'イベント', '実行者', '詳細']);

  // API キー
  const props = PropertiesService.getScriptProperties();
  if (!props.getProperty('API_KEY')) {
    props.setProperty('API_KEY', Utilities.getUuid().replace(/-/g, '') + Utilities.getUuid().replace(/-/g, ''));
  }

  // フォーム
  let formId = props.getProperty('FORM_ID');
  if (!formId) {
    formId = setupForm_(ss).getId();
    props.setProperty('FORM_ID', formId);
  }

  // トリガー
  ScriptApp.getProjectTriggers().forEach((t) => ScriptApp.deleteTrigger(t));
  ScriptApp.newTrigger('onFormSubmitHandler').forForm(formId).onFormSubmit().create();
  ScriptApp.newTrigger('dailyMaintenance').timeBased().atHour(12).everyDays(1).inTimezone(TZ).create();

  const form = FormApp.openById(formId);
  Logger.log('セットアップ完了');
  Logger.log('申請フォームURL: ' + form.getPublishedUrl());
  Logger.log('API_KEY はスクリプトプロパティを参照してください（PC 側エージェントに配布）');
  if (!cfg_('IT_APPROVERS', '')) Logger.log('【要対応】スクリプトプロパティ IT_APPROVERS を設定してください');
  if (!cfg_('WEBAPP_URL', '')) Logger.log('【要対応】Webアプリをデプロイし WEBAPP_URL を設定してください');
}

function getOrCreateSheet_(ss, name, headers) {
  let sh = ss.getSheetByName(name);
  if (!sh) sh = ss.insertSheet(name);
  if (sh.getLastRow() === 0) {
    sh.getRange(1, 1, 1, headers.length).setValues([headers]).setFontWeight('bold');
    sh.setFrozenRows(1);
  }
  return sh;
}

function setupForm_(ss) {
  const form = FormApp.create('一時的な管理者権限 申請フォーム');
  form
    .setDescription(
      'ソフトウェアのインストール等のため、指定日の 0:00〜23:59 に限り自分のPCの管理者権限を付与します。\n' +
        '上長承認 → 情シス承認 の後、利用日に自動で付与され、日付が変わると自動で剥奪されます。\n' +
        'PC名は スタートメニュー →「設定」→「システム」→「バージョン情報」の「デバイス名」、またはコマンド hostname で確認できます。'
    )
    .setRequireLogin(true)
    .setLimitOneResponsePerUser(false)
    .setAllowResponseEdits(false);

  // メールアドレスを「確認済み」で収集（Googleアカウントのメール）
  try {
    form.setEmailCollectionType(FormApp.EmailCollectionType.VERIFIED);
  } catch (e) {
    form.setCollectEmail(true);
  }

  form
    .addTextItem()
    .setTitle(Q.PC)
    .setRequired(true)
    .setValidation(
      FormApp.createTextValidation()
        .requireTextMatchesPattern('^[A-Za-z0-9-]{1,15}$')
        .setHelpText('英数字とハイフン、15文字以内で入力してください')
        .build()
    );
  form.addDateItem().setTitle(Q.DATE).setRequired(true).setIncludesYear(true);
  form.addTextItem().setTitle(Q.SOFTWARE).setRequired(true);
  form.addTextItem().setTitle(Q.SOURCE).setRequired(false);
  form.addParagraphTextItem().setTitle(Q.PURPOSE).setRequired(true);

  form.setDestination(FormApp.DestinationType.SPREADSHEET, ss.getId());
  return form;
}

// ===================================================================
// 申請受付
// ===================================================================
function onFormSubmitHandler(e) {
  const resp = e.response;
  const email = String(resp.getRespondentEmail() || '').toLowerCase();
  const answers = {};
  resp.getItemResponses().forEach((ir) => (answers[ir.getItem().getTitle()] = ir.getResponse()));

  const r = {
    id: newRequestId_(),
    createdAt: now_(),
    email: email,
    pc: String(answers[Q.PC] || '').trim().toUpperCase(),
    useDate: String(answers[Q.DATE] || '').trim(), // DateItem は yyyy-MM-dd
    software: String(answers[Q.SOFTWARE] || '').trim(),
    source: String(answers[Q.SOURCE] || '').trim(),
    purpose: String(answers[Q.PURPOSE] || '').trim(),
    grantStatus: GRANT.NONE,
  };

  const emp = findEmployee_(email);
  const errors = [];
  if (!emp) errors.push('従業員マスタに登録がありません');
  else {
    r.name = emp.name;
    r.adUser = emp.adUser;
    r.managerEmail = emp.managerEmail;
    if (!emp.adUser) errors.push('ADユーザー名がマスタに未登録です');
    if (!emp.managerEmail) errors.push('上長がマスタに未登録です');
    if (emp.managerEmail && emp.managerEmail === email) errors.push('上長が本人になっています');
  }
  if (!/^[A-Z0-9-]{1,15}$/.test(r.pc)) errors.push('PC名の形式が不正です');
  const today = today_();
  const maxDate = addDays_(today, Number(cfg_('MAX_DAYS_AHEAD', 30)));
  if (!/^\d{4}-\d{2}-\d{2}$/.test(r.useDate)) errors.push('利用日の形式が不正です');
  else if (r.useDate < today) errors.push('利用日が過去日です');
  else if (r.useDate > maxDate) errors.push('利用日は ' + maxDate + ' までで指定してください');

  if (errors.length) {
    r.status = STATUS.INVALID;
    r.managerComment = errors.join(' / ');
    appendRequest_(r);
    audit_(r.id, '申請無効', email, r.managerComment);
    sendMail_(
      email,
      `[管理者権限申請] 申請を受け付けできませんでした (${r.id})`,
      `<p>以下の理由により申請を受け付けできませんでした。内容を確認のうえ再申請してください。<br>解消しない場合は情シスへお問い合わせください。</p>` +
        `<p style="color:#b00">${esc_(r.managerComment)}</p>` +
        summaryTable_(r),
      cfg_('IT_NOTIFY', itApprovers_().join(','))
    );
    return;
  }

  const token = newToken_();
  r.status = STATUS.PENDING_MANAGER;
  r.managerTokenHash = hash_(token);
  appendRequest_(r);
  audit_(r.id, '申請', email, `${r.pc} / ${r.useDate} / ${r.software}`);

  sendMail_(
    r.managerEmail,
    `[管理者権限申請] 承認依頼: ${r.name} さん (${r.useDate})`,
    `<p>${esc_(r.name)} さんから一時的な管理者権限の申請がありました。内容を確認し、承認または却下してください。</p>` +
      summaryTable_(r) +
      button_(approvalUrl_(r.id, 'manager', token), '内容を確認して承認・却下する')
  );
  sendMail_(
    email,
    `[管理者権限申請] 申請を受け付けました (${r.id})`,
    `<p>申請を受け付けました。上長（${esc_(r.managerEmail)}）の承認待ちです。</p>` + summaryTable_(r)
  );
}

// ===================================================================
// Web アプリ（承認画面 / PC 側エージェント API）
// ===================================================================
function doGet(e) {
  const p = (e && e.parameter) || {};
  if (p.action === 'check') return apiCheck_(p);

  // 承認画面
  const t = HtmlService.createTemplateFromFile('Approval');
  t.id = p.id || '';
  t.stage = p.stage || '';
  t.token = p.token || '';
  t.view = getApprovalView_(t.id, t.stage, t.token);
  return HtmlService.createHtmlOutput(t.evaluate().getContent())
    .setTitle('管理者権限申請 承認')
    .addMetaTag('viewport', 'width=device-width, initial-scale=1');
}

function doPost(e) {
  let body;
  try {
    body = JSON.parse(e.postData.contents);
  } catch (err) {
    return json_({ ok: false, error: 'invalid json' });
  }
  if (body.action === 'client_report') return apiClientReport_(body);
  return json_({ ok: false, error: 'unknown action' });
}

/** 承認画面に表示する情報。トークンを検証し、判断可能かどうかを返す。 */
function getApprovalView_(id, stage, token) {
  const found = findRequest_(id);
  if (!found) return { ok: false, message: '申請が見つかりません。' };
  const r = found.r;
  const who = verifyToken_(r, stage, token);
  if (!who) return { ok: false, message: 'リンクが無効です。最新のメールのリンクを使用してください。' };

  const expected = stage === 'manager' ? STATUS.PENDING_MANAGER : STATUS.PENDING_IT;
  const pub = publicView_(r);
  if (r.status !== expected) {
    return { ok: false, message: `この申請はすでに処理済みです（現在の状態: ${r.status}）。`, request: pub };
  }
  return { ok: true, request: pub, approver: who, stageLabel: stage === 'manager' ? '上長承認' : '情シス承認' };
}

/** 承認画面のボタンから google.script.run で呼ばれる。 */
function submitDecision(id, stage, token, decision, comment) {
  comment = String(comment || '').slice(0, 1000);
  if (decision !== 'approve' && decision !== 'reject') throw new Error('不正な操作です');
  if (decision === 'reject' && !comment.trim()) throw new Error('却下する場合は理由を入力してください');

  const lock = LockService.getScriptLock();
  lock.waitLock(30000);
  try {
    const found = findRequest_(id);
    if (!found) throw new Error('申請が見つかりません');
    const r = found.r;
    const who = verifyToken_(r, stage, token);
    if (!who) throw new Error('リンクが無効です');

    if (stage === 'manager') {
      if (r.status !== STATUS.PENDING_MANAGER) throw new Error('この申請はすでに処理済みです（' + r.status + '）');
      r.managerBy = who;
      r.managerAt = now_();
      r.managerComment = comment;
      if (decision === 'reject') {
        r.status = STATUS.REJECTED;
        r.managerTokenHash = '';
        writeRequest_(found.row, r);
        audit_(id, '上長却下', who, comment);
        notifyRejected_(r, '上長', comment);
        return '却下しました。申請者に通知しました。';
      }
      // 上長承認 → 情シスへ（承認者ごとに個別トークン。申請者本人は除外）
      const approvers = itApprovers_().filter((a) => a !== r.email && a !== who);
      if (!approvers.length) throw new Error('情シス承認者が設定されていません（IT_APPROVERS）');
      const hashes = {};
      const tokens = {};
      approvers.forEach((a) => {
        tokens[a] = newToken_();
        hashes[a] = hash_(tokens[a]);
      });
      r.status = STATUS.PENDING_IT;
      r.managerTokenHash = '';
      r.itTokenHashes = JSON.stringify(hashes);
      writeRequest_(found.row, r);
      audit_(id, '上長承認', who, comment);
      approvers.forEach((a) =>
        sendMail_(
          a,
          `[管理者権限申請] 情シス承認依頼: ${r.name} さん ${r.pc} (${r.useDate})`,
          `<p>上長承認済みの申請です。ソフトウェアの妥当性（ライセンス・セキュリティ）を確認し、承認または却下してください。</p>` +
            summaryTable_(r) +
            button_(approvalUrl_(r.id, 'it', tokens[a]), '内容を確認して承認・却下する') +
            `<p style="color:#666;font-size:12px">このリンクは ${esc_(a)} さん専用です。転送しないでください。</p>`
        )
      );
      return '承認しました。情シスの承認待ちになります。';
    }

    if (stage === 'it') {
      if (r.status !== STATUS.PENDING_IT) throw new Error('この申請はすでに処理済みです（' + r.status + '）');
      r.itBy = who;
      r.itAt = now_();
      r.itComment = comment;
      r.itTokenHashes = '';
      if (decision === 'reject') {
        r.status = STATUS.REJECTED;
        writeRequest_(found.row, r);
        audit_(id, '情シス却下', who, comment);
        notifyRejected_(r, '情シス', comment);
        return '却下しました。申請者に通知しました。';
      }
      if (r.useDate < today_()) {
        r.status = STATUS.EXPIRED;
        writeRequest_(found.row, r);
        audit_(id, '期限切れ', who, '利用日を過ぎて承認された');
        throw new Error('利用日を過ぎているため承認できません（期限切れにしました）');
      }
      r.status = STATUS.APPROVED;
      writeRequest_(found.row, r);
      audit_(id, '情シス承認', who, comment);
      sendMail_(
        r.email,
        `[管理者権限申請] 承認されました: ${r.useDate} に管理者権限を使えます`,
        `<p>申請が承認されました。<b>${esc_(r.useDate)}</b> に PC <b>${esc_(r.pc)}</b> で管理者権限を使えます。</p>` +
          usageGuideHtml_() +
          summaryTable_(r),
        r.managerEmail
      );
      return '承認しました。申請者は利用日に管理者権限ツールから権限を付与できます。';
    }
    throw new Error('不正な操作です');
  } finally {
    lock.releaseLock();
  }
}

function notifyRejected_(r, by, comment) {
  sendMail_(
    r.email,
    `[管理者権限申請] 却下されました (${r.id})`,
    `<p>申請は${by}により却下されました。</p><p>理由: ${esc_(comment)}</p>` + summaryTable_(r),
    by === '情シス' ? r.managerEmail : ''
  );
}

function usageGuideHtml_() {
  return (
    '<h3 style="font-size:14px">使い方</h3><ol style="font-size:13px">' +
    '<li>利用日に、インターネットに接続した状態でスタートメニューの<b>「管理者権限ツール」</b>を起動し、<b>「付与」</b>をクリックします。</li>' +
    '<li>「再起動すると管理者権限が付きます」と表示されたら PC を再起動します。</li>' +
    '<li>インストール等の作業が終わったら、ツールの<b>「完了」</b>をクリックします。管理者権限が解除され、PC が再起動します。</li>' +
    '<li>「完了」を押し忘れても、日付が変わると自動で解除されます（作業中なら 10 分後に再起動されます）。</li>' +
    '</ol>'
  );
}

// ===================================================================
// PC 側エージェント（TempAdminAgent.ps1）向け API
// ===================================================================
/**
 * GET ?action=check&key=...&pc=PC-01&user=yamada&date=yyyy-MM-dd
 *  指定 PC・ユーザー・日付で「承認済み」かつ「まだ完了/剥奪していない」申請があるか。
 *  → { ok:true, found:true, request:{id, software, useDate} } / { ok:true, found:false, reason }
 */
function apiCheck_(p) {
  if (!checkKey_(p.key)) return json_({ ok: false, error: 'unauthorized' });
  const pc = String(p.pc || '').trim().toUpperCase();
  const user = String(p.user || '').trim().toLowerCase();
  const date = String(p.date || '');
  if (!/^[A-Z0-9-]{1,15}$/.test(pc) || !user || !/^\d{4}-\d{2}-\d{2}$/.test(date)) {
    return json_({ ok: false, error: 'invalid parameter' });
  }
  if (date !== today_()) return json_({ ok: true, found: false, reason: 'PC の日付がサーバーと一致しません（PC の時刻設定を確認してください）' });

  const mine = allRequests_()
    .map((x) => x.r)
    .filter((r) => r.pc === pc && r.adUser.toLowerCase() === user && r.useDate === date);
  const usable = mine.find((r) => r.status === STATUS.APPROVED && r.grantStatus !== GRANT.REVOKED);
  if (usable) {
    return json_({ ok: true, found: true, request: { id: usable.id, software: usable.software, useDate: usable.useDate } });
  }
  let reason = `本日（${date}）この PC（${pc}）で承認済みの申請がありません。`;
  if (mine.some((r) => r.status === STATUS.APPROVED && r.grantStatus === GRANT.REVOKED)) {
    reason = '本日の申請はすでに「完了」済みです。再度必要な場合は新しく申請してください。';
  } else if (mine.some((r) => r.status === STATUS.PENDING_MANAGER || r.status === STATUS.PENDING_IT)) {
    reason = '本日の申請はまだ承認されていません（' + mine.find((r) => r.status === STATUS.PENDING_MANAGER || r.status === STATUS.PENDING_IT).status + '）。';
  } else if (mine.some((r) => r.status === STATUS.CANCELLED)) {
    reason = '本日の申請は取り消されています。';
  }
  return json_({ ok: true, found: false, reason: reason });
}

/**
 * POST { action:'client_report', key, pc, user, id, event, message }
 *  event: granted   … 「付与」で管理者に追加した
 *         completed … 「完了」で管理者から外した
 *         expired   … 日付が変わったため自動で外した
 *         cancelled … 申請が取り消されたため自動で外した
 *         alert     … 想定外の管理者メンバーを検知した（id 不要）
 */
function apiClientReport_(body) {
  if (!checkKey_(body.key)) return json_({ ok: false, error: 'unauthorized' });
  const pc = String(body.pc || '').trim().toUpperCase();
  const user = String(body.user || '').trim().toLowerCase();
  const event = String(body.event || '');
  const msg = String(body.message || '').slice(0, 1000);
  const actor = `PC:${pc} (${user})`;

  if (event === 'alert') {
    audit_('', '警告', actor, msg);
    sendMail_(
      cfg_('IT_NOTIFY', itApprovers_().join(',')),
      `[管理者権限申請] 警告: ${pc} で想定外の管理者を検知`,
      `<p>PC <b>${esc_(pc)}</b> のローカル Administrators に、許可されていないメンバーが見つかりました。</p>` +
        `<p style="color:#b00;white-space:pre-wrap">${esc_(msg)}</p>`
    );
    return json_({ ok: true });
  }

  const lock = LockService.getScriptLock();
  lock.waitLock(30000);
  try {
    const x = findRequest_(String(body.id || ''));
    // 他人・他 PC の申請は更新させない
    if (!x || x.r.pc !== pc || x.r.adUser.toLowerCase() !== user) return json_({ ok: false, error: 'request not found' });
    const r = x.r;
    if (event === 'granted') {
      if (r.grantStatus === GRANT.GRANTED) return json_({ ok: true, updated: 0 });
      r.grantStatus = GRANT.GRANTED;
      r.grantedAt = body.at || now_();
      r.grantMessage = msg;
      audit_(r.id, '権限付与', actor, msg);
    } else if (event === 'completed' || event === 'expired' || event === 'cancelled') {
      if (r.grantStatus === GRANT.REVOKED) return json_({ ok: true, updated: 0 });
      const label = { completed: '完了ボタン', expired: '日付変更による自動剥奪', cancelled: '申請取消による自動剥奪' }[event];
      r.grantStatus = GRANT.REVOKED;
      r.revokedAt = body.at || now_();
      r.grantMessage = label + (msg ? ' / ' + msg : '');
      audit_(r.id, '権限剥奪', actor, r.grantMessage);
    } else if (event === 'error') {
      r.grantMessage = msg;
      audit_(r.id, 'エラー', actor, msg);
    } else {
      return json_({ ok: false, error: 'unknown event' });
    }
    writeRequest_(x.row, r);
    return json_({ ok: true, updated: 1 });
  } finally {
    lock.releaseLock();
  }
}

function checkKey_(key) {
  const expected = cfg_('API_KEY', '');
  return !!expected && typeof key === 'string' && key.length === expected.length && hash_(key) === hash_(expected);
}

// ===================================================================
// 日次メンテナンス（未承認のまま利用日を過ぎた申請を期限切れに / 剥奪漏れの検知）
// ===================================================================
function dailyMaintenance() {
  const lock = LockService.getScriptLock();
  lock.waitLock(30000);
  try {
    const today = today_();
    const unrevoked = [];
    allRequests_().forEach(({ row, r }) => {
      if ((r.status === STATUS.PENDING_MANAGER || r.status === STATUS.PENDING_IT) && r.useDate < today) {
        r.status = STATUS.EXPIRED;
        r.managerTokenHash = '';
        r.itTokenHashes = '';
        writeRequest_(row, r);
        audit_(r.id, '期限切れ', 'system', '利用日までに承認が完了しなかった');
        sendMail_(
          r.email,
          `[管理者権限申請] 承認が間に合わず期限切れになりました (${r.id})`,
          '<p>利用日までに承認が完了しなかったため、申請は期限切れになりました。必要であれば再申請してください。</p>' +
            summaryTable_(r)
        );
      }
      // 前日以前に付与されたのに剥奪の報告が無い → PC 側で解除できていない可能性
      if (r.grantStatus === GRANT.GRANTED && r.useDate < today) {
        unrevoked.push(r);
      }
    });
    if (unrevoked.length) {
      sendMail_(
        cfg_('IT_NOTIFY', itApprovers_().join(',')),
        `[管理者権限申請] 警告: 剥奪が確認できていない付与が ${unrevoked.length} 件あります`,
        '<p>利用日を過ぎても PC から剥奪の報告がありません。PC が起動していない（次回起動時に自動で剥奪されます）か、' +
          'エージェントが停止・改ざんされている可能性があります。PC のローカル Administrators を確認してください。</p>' +
          unrevoked.map((r) => summaryTable_(r)).join('<hr>')
      );
    }
  } finally {
    lock.releaseLock();
  }
}

// ===================================================================
// シート操作
// ===================================================================
/** フォームトリガー/Webアプリからも確実に開けるよう ID で開く */
function ss_() {
  const id = cfg_('SPREADSHEET_ID', '');
  return id ? SpreadsheetApp.openById(id) : SpreadsheetApp.getActiveSpreadsheet();
}

function requestsSheet_() {
  return ss_().getSheetByName(SHEET_REQUESTS);
}

function rowToObj_(values) {
  const r = {};
  FIELDS.forEach(([key], i) => {
    let v = values[i];
    if (v instanceof Date) v = key === 'useDate' ? fmt_(v, 'yyyy-MM-dd') : fmt_(v, 'yyyy-MM-dd HH:mm:ss');
    r[key] = v === null || v === undefined ? '' : String(v);
  });
  return r;
}

function objToRow_(r) {
  return FIELDS.map(([key]) => {
    const v = r[key] === undefined || r[key] === null ? '' : String(r[key]);
    // 数式インジェクション対策: = + - @ で始まる値は文字列として保存
    return /^[=+\-@]/.test(v) ? "'" + v : v;
  });
}

function allRequests_() {
  const sh = requestsSheet_();
  const n = sh.getLastRow() - 1;
  if (n <= 0) return [];
  return sh
    .getRange(2, 1, n, FIELDS.length)
    .getValues()
    .map((v, i) => ({ row: i + 2, r: rowToObj_(v) }))
    .filter((x) => x.r.id);
}

function findRequest_(id) {
  if (!id) return null;
  return allRequests_().find((x) => x.r.id === id) || null;
}

function appendRequest_(r) {
  requestsSheet_().appendRow(objToRow_(r));
}

function writeRequest_(row, r) {
  requestsSheet_().getRange(row, 1, 1, FIELDS.length).setValues([objToRow_(r)]);
}

function findEmployee_(email) {
  const sh = ss_().getSheetByName(SHEET_EMPLOYEES);
  const n = sh.getLastRow() - 1;
  if (n <= 0) return null;
  const rows = sh.getRange(2, 1, n, 5).getValues();
  for (const [mail, name, adUser, manager, enabled] of rows) {
    if (String(mail).trim().toLowerCase() !== email) continue;
    if (enabled === false || String(enabled).toUpperCase() === 'FALSE') return null;
    return {
      name: String(name).trim(),
      adUser: String(adUser).trim(),
      managerEmail: String(manager).trim().toLowerCase(),
    };
  }
  return null;
}

function audit_(id, event, actor, detail) {
  ss_()
    .getSheetByName(SHEET_AUDIT)
    .appendRow([now_(), id, event, actor, detail || '']);
}

// ===================================================================
// トークン
// ===================================================================
function newToken_() {
  return Utilities.getUuid().replace(/-/g, '') + Utilities.getUuid().replace(/-/g, '');
}

function hash_(s) {
  return Utilities.computeDigest(Utilities.DigestAlgorithm.SHA_256, String(s), Utilities.Charset.UTF_8)
    .map((b) => ('0' + (b & 0xff).toString(16)).slice(-2))
    .join('');
}

/** トークンが正しければ判断者のメールを返す。 */
function verifyToken_(r, stage, token) {
  if (!token) return null;
  const h = hash_(token);
  if (stage === 'manager') return r.managerTokenHash && r.managerTokenHash === h ? r.managerEmail : null;
  if (stage === 'it') {
    let map = {};
    try {
      map = JSON.parse(r.itTokenHashes || '{}');
    } catch (e) {
      return null;
    }
    return Object.keys(map).find((email) => map[email] === h) || null;
  }
  return null;
}

function approvalUrl_(id, stage, token) {
  const base = cfg_('WEBAPP_URL', '');
  if (!base) throw new Error('WEBAPP_URL が未設定です');
  return `${base}?id=${encodeURIComponent(id)}&stage=${stage}&token=${token}`;
}

// ===================================================================
// ユーティリティ
// ===================================================================
function now_() {
  return fmt_(new Date(), 'yyyy-MM-dd HH:mm:ss');
}
function today_() {
  return fmt_(new Date(), 'yyyy-MM-dd');
}
function fmt_(d, f) {
  return Utilities.formatDate(d, TZ, f);
}
function addDays_(ymd, n) {
  const [y, m, d] = ymd.split('-').map(Number);
  return fmt_(new Date(Date.UTC(y, m - 1, d + n, 3)), 'yyyy-MM-dd'); // 03:00Z = 12:00 JST
}
function newRequestId_() {
  return 'TA-' + fmt_(new Date(), 'yyyyMMdd-HHmmss') + '-' + Math.floor(Math.random() * 1000).toString().padStart(3, '0');
}
function json_(obj) {
  return ContentService.createTextOutput(JSON.stringify(obj)).setMimeType(ContentService.MimeType.JSON);
}
function esc_(s) {
  return String(s === undefined || s === null ? '' : s)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;');
}
function publicView_(r) {
  return {
    id: r.id,
    createdAt: r.createdAt,
    name: r.name,
    email: r.email,
    pc: r.pc,
    useDate: r.useDate,
    software: r.software,
    source: r.source,
    purpose: r.purpose,
    status: r.status,
    managerBy: r.managerBy,
    managerComment: r.managerComment,
  };
}
function summaryTable_(r) {
  const rows = [
    ['申請ID', r.id],
    ['申請者', `${r.name || ''} (${r.email})`],
    ['PC名', r.pc],
    ['利用日', r.useDate],
    ['ソフトウェア', r.software],
    ['入手元', r.source],
    ['利用目的', r.purpose],
  ];
  if (r.managerBy) rows.push(['上長承認', `${r.managerBy} ${r.managerComment ? '「' + r.managerComment + '」' : ''}`]);
  return (
    '<table style="border-collapse:collapse;font-size:13px">' +
    rows
      .map(
        ([k, v]) =>
          `<tr><th style="text-align:left;padding:4px 12px 4px 0;color:#555;white-space:nowrap;vertical-align:top">${esc_(k)}</th>` +
          `<td style="padding:4px 0">${esc_(v).replace(/\n/g, '<br>')}</td></tr>`
      )
      .join('') +
    '</table>'
  );
}
function button_(url, label) {
  return `<p style="margin:20px 0"><a href="${esc_(url)}" style="background:#1a73e8;color:#fff;padding:10px 18px;border-radius:4px;text-decoration:none">${esc_(label)}</a></p>`;
}
function sendMail_(to, subject, html, cc) {
  if (!to) return;
  const opt = { to: to, subject: subject, htmlBody: html + '<hr><p style="color:#888;font-size:11px">このメールは管理者権限申請システムから自動送信されています。</p>', name: '管理者権限申請システム' };
  if (cc) opt.cc = cc;
  MailApp.sendEmail(opt);
}
