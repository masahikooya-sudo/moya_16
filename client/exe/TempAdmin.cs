// 一時管理者権限ツール（TempAdmin.exe）
//
// 一般ユーザー権限で動く画面。実際の権限操作は行わず、SYSTEM 権限のタスク
//   \TempAdmin\Grant     （「付与」）
//   \TempAdmin\Complete  （「完了」）
// を起動し、C:\ProgramData\TempAdmin\result-*.txt に書かれる結果を待って表示する。
//
// ビルド: build.cmd（Windows 標準の .NET Framework 4.x の csc.exe を使用。C# 5 の範囲で記述）

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Text;
using System.Threading;
using System.Windows.Forms;

namespace TempAdmin
{
    internal static class Program
    {
        [STAThread]
        private static void Main()
        {
            bool created;
            using (var mutex = new Mutex(true, "Local\\TempAdminTool", out created))
            {
                if (!created)
                {
                    MessageBox.Show("管理者権限ツールはすでに起動しています。", MainForm.AppTitle,
                        MessageBoxButtons.OK, MessageBoxIcon.Information);
                    return;
                }
                Application.EnableVisualStyles();
                Application.SetCompatibleTextRenderingDefault(false);
                Application.Run(new MainForm());
            }
        }
    }

    internal sealed class MainForm : Form
    {
        public const string AppTitle = "管理者権限ツール";
        private const string TaskFolder = "\\TempAdmin\\";
        private const int TimeoutSeconds = 120;

        private static readonly string DataDir =
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "TempAdmin");

        private readonly Label statusLabel;
        private readonly Label detailLabel;
        private readonly Button grantButton;
        private readonly Button completeButton;
        private readonly Button closeButton;
        private readonly Label busyLabel;

        public MainForm()
        {
            Text = AppTitle;
            Font = new Font("Yu Gothic UI", 10F);
            FormBorderStyle = FormBorderStyle.FixedDialog;
            MaximizeBox = false;
            MinimizeBox = true;
            StartPosition = FormStartPosition.CenterScreen;
            AutoScaleMode = AutoScaleMode.Dpi;

            var title = new Label
            {
                Text = "一時的な管理者権限",
                Font = new Font("Yu Gothic UI", 14F, FontStyle.Bold),
                Location = new Point(20, 16),
                AutoSize = true
            };

            statusLabel = new Label { Location = new Point(22, 58), Size = new Size(440, 26), Font = new Font("Yu Gothic UI", 11F, FontStyle.Bold) };
            detailLabel = new Label { Location = new Point(22, 86), Size = new Size(440, 70), ForeColor = Color.DimGray };

            var help = new Label
            {
                Text = "・承認済みの申請がある日だけ「付与」できます。付与後は PC の再起動が必要です。\r\n" +
                       "・作業が終わったら「完了」を押してください（PC が再起動します）。\r\n" +
                       "・押し忘れても、日付が変わると自動で解除されます。",
                Location = new Point(22, 160),
                Size = new Size(440, 66),
                ForeColor = Color.FromArgb(80, 80, 80),
                Font = new Font("Yu Gothic UI", 9F)
            };

            grantButton = new Button { Text = "付与", Location = new Point(22, 240), Size = new Size(130, 40) };
            completeButton = new Button { Text = "完了", Location = new Point(166, 240), Size = new Size(130, 40) };
            closeButton = new Button { Text = "閉じる", Location = new Point(352, 240), Size = new Size(108, 40) };
            busyLabel = new Label { Text = "処理中です…", Location = new Point(22, 286), AutoSize = true, ForeColor = Color.SteelBlue, Visible = false };
            ClientSize = new Size(480, 310);

            grantButton.Click += delegate { OnGrant(); };
            completeButton.Click += delegate { OnComplete(); };
            closeButton.Click += delegate { Close(); };

            Controls.AddRange(new Control[] { title, statusLabel, detailLabel, help, grantButton, completeButton, closeButton, busyLabel });
            RefreshStatus();
        }

        // ------------------------------------------------------------
        // 状態表示
        // ------------------------------------------------------------
        private static Dictionary<string, string> ReadStatus()
        {
            var d = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            string path = Path.Combine(DataDir, "status.txt");
            try
            {
                if (File.Exists(path))
                {
                    foreach (var line in File.ReadAllLines(path, Encoding.UTF8))
                    {
                        int i = line.IndexOf('=');
                        if (i > 0) d[line.Substring(0, i).Trim()] = line.Substring(i + 1).Trim();
                    }
                }
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            return d;
        }

        private static string Get(Dictionary<string, string> d, string key)
        {
            string v;
            return d.TryGetValue(key, out v) ? v : "";
        }

        private void RefreshStatus()
        {
            var st = ReadStatus();
            bool active = Get(st, "state") == "ACTIVE";
            string today = DateTime.Now.ToString("yyyy-MM-dd");

            if (active)
            {
                statusLabel.Text = "● 管理者権限を付与中です";
                statusLabel.ForeColor = Color.FromArgb(200, 80, 0);
                detailLabel.Text = string.Format("ユーザー: {0}\r\n利用日: {1}（{2} 23:59 に自動解除）\r\nソフトウェア: {3}",
                    Get(st, "user"), Get(st, "date"), Get(st, "date"), Get(st, "software"));
                if (Get(st, "date") != today)
                    detailLabel.Text += "\r\n※ 利用日を過ぎています。まもなく自動で解除されます。";
            }
            else
            {
                statusLabel.Text = "管理者権限は付与されていません";
                statusLabel.ForeColor = Color.FromArgb(40, 40, 40);
                detailLabel.Text = string.Format("ユーザー: {0}\\{1}\r\nPC 名: {2}",
                    Environment.UserDomainName, Environment.UserName, Environment.MachineName);
            }
            grantButton.Enabled = !active;
            completeButton.Enabled = active;
        }

        private void SetBusy(bool busy)
        {
            busyLabel.Visible = busy;
            UseWaitCursor = busy;
            grantButton.Enabled = !busy;
            completeButton.Enabled = !busy;
            closeButton.Enabled = !busy;
            if (!busy) RefreshStatus();
        }

        // ------------------------------------------------------------
        // 付与
        // ------------------------------------------------------------
        private void OnGrant()
        {
            SetBusy(true);
            RunAgentAsync("Grant", delegate(bool ok, string message)
            {
                SetBusy(false);
                if (!ok)
                {
                    MessageBox.Show(this, "管理者権限を付与できませんでした。\r\n\r\n" + message, AppTitle,
                        MessageBoxButtons.OK, MessageBoxIcon.Warning);
                    return;
                }
                var answer = MessageBox.Show(this,
                    "再起動するとAdmin権限が付きます。\r\n\r\n" + message +
                    "\r\n\r\n今すぐ再起動しますか？（作業中のファイルは保存してください）",
                    AppTitle, MessageBoxButtons.YesNo, MessageBoxIcon.Information);
                if (answer == DialogResult.Yes) Restart(0, null);
                else MessageBox.Show(this, "PC を再起動するまで管理者権限は有効になりません。準備ができたら再起動してください。",
                    AppTitle, MessageBoxButtons.OK, MessageBoxIcon.Information);
            });
        }

        // ------------------------------------------------------------
        // 完了
        // ------------------------------------------------------------
        private void OnComplete()
        {
            var answer = MessageBox.Show(this,
                "Admin権限の解除を行います。PCを再起動します。\r\n\r\n作業中のファイルを保存してから OK を押してください。",
                AppTitle, MessageBoxButtons.OKCancel, MessageBoxIcon.Information);
            if (answer != DialogResult.OK) return;

            SetBusy(true);
            RunAgentAsync("Complete", delegate(bool ok, string message)
            {
                SetBusy(false);
                if (!ok)
                {
                    MessageBox.Show(this, "管理者権限を解除できませんでした。情シスへ連絡してください。\r\n\r\n" + message, AppTitle,
                        MessageBoxButtons.OK, MessageBoxIcon.Error);
                    return;
                }
                Restart(5, "管理者権限を解除しました。PC を再起動します。");
                closeButton.Enabled = false;
                grantButton.Enabled = false;
                completeButton.Enabled = false;
                statusLabel.Text = "まもなく PC を再起動します…";
            });
        }

        // ------------------------------------------------------------
        // SYSTEM タスクの起動と結果待ち
        // ------------------------------------------------------------
        private delegate void ResultHandler(bool ok, string message);

        private void RunAgentAsync(string action, ResultHandler onDone)
        {
            var worker = new Thread(delegate()
            {
                bool ok;
                string message;
                try
                {
                    message = RunAgent(action, out ok);
                }
                catch (Exception ex)
                {
                    ok = false;
                    message = ex.Message;
                }
                BeginInvoke((MethodInvoker)delegate { onDone(ok, message); });
            });
            worker.IsBackground = true;
            worker.Start();
        }

        private static string RunAgent(string action, out bool ok)
        {
            ok = false;
            string resultPath = Path.Combine(DataDir, "result-" + action + ".txt");
            DateTime startUtc = DateTime.UtcNow.AddSeconds(-1);

            var psi = new ProcessStartInfo("schtasks.exe", "/Run /TN \"" + TaskFolder + action + "\"")
            {
                CreateNoWindow = true,
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using (var p = Process.Start(psi))
            {
                p.WaitForExit(30000);
                if (p.ExitCode != 0)
                    return "処理を開始できませんでした。ツールが正しくインストールされていない可能性があります。情シスへ連絡してください。(schtasks " + p.ExitCode + ")";
            }

            DateTime deadline = DateTime.UtcNow.AddSeconds(TimeoutSeconds);
            while (DateTime.UtcNow < deadline)
            {
                Thread.Sleep(1000);
                try
                {
                    if (File.Exists(resultPath) && File.GetLastWriteTimeUtc(resultPath) >= startUtc)
                    {
                        Thread.Sleep(300); // 書き込み完了待ち
                        string[] lines = File.ReadAllLines(resultPath, Encoding.UTF8);
                        ok = lines.Length > 0 && lines[0].Trim() == "OK";
                        return lines.Length > 1 ? string.Join("\r\n", lines, 1, lines.Length - 1).Trim() : "";
                    }
                }
                catch (IOException) { }
            }
            return "処理がタイムアウトしました。しばらくしてからもう一度お試しください。";
        }

        private static void Restart(int seconds, string comment)
        {
            string args = "/r /t " + seconds;
            if (!string.IsNullOrEmpty(comment)) args += " /c \"" + comment.Replace("\"", "") + "\"";
            var psi = new ProcessStartInfo("shutdown.exe", args) { CreateNoWindow = true, UseShellExecute = false };
            Process.Start(psi);
        }
    }
}
