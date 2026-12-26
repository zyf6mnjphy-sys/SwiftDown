using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Net;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;

namespace SwiftDown
{
    internal static class Program
    {
        [STAThread]
        static int Main(string[] args)
        {
            ServicePointManager.DefaultConnectionLimit = 32;
            try
            {
                if (args.Contains("--self-test")) return Tests.Run();
                if (args.Contains("--disable-browser")) { if (Browser.Enabled()) Browser.Configure(false); return 0; }
                if (args.Length != 0 && Browser.Origins.Contains(args[0]))
                    return Browser.Run(Console.OpenStandardInput(), Console.OpenStandardOutput());
                return ToolBridge.Run(args, () => new Manager());
            }
            catch (Exception e) { Console.Error.WriteLine(e); return 1; }
        }
    }

    public sealed class QueueState
    {
        public string Folder = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
        public List<Download> Jobs = new List<Download>();
        public int ParallelDownloads = 3;
        public int Segments = 8;
    }

    internal sealed partial class Manager : Form
    {
        readonly string file = Path.Combine(ToolBridge.DataDir, "queue.dat");
        readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer { Interval = 500 };
        readonly Dictionary<Download,Task> workers = new Dictionary<Download,Task>();
        readonly QueueState queue;
        readonly TextBox url = new TextBox(), customName = new TextBox();
        readonly ListBox list = new ListBox { BorderStyle = BorderStyle.None, IntegralHeight = false, SelectionMode = SelectionMode.MultiExtended };
        readonly Label summary = new Label { TextAlign = ContentAlignment.MiddleRight, AutoEllipsis = true };
        bool browserEnabled;
        DateTime previous = DateTime.UtcNow;
        string notice;

        internal Manager()
        {
            queue = File.Exists(file) ? Storage.Read<QueueState>(file) : new QueueState();
            foreach (var j in queue.Jobs) if (j.State == "下载中") j.State = "排队";
            queue.ParallelDownloads = Math.Max(1, Math.Min(8, queue.ParallelDownloads));
            queue.Segments = Math.Max(1, Math.Min(8, queue.Segments));
            browserEnabled = !ToolBridge.Smoke && Browser.Enabled();
            BuildWindow();
            ToolBridge.Action = Action;
            ToolBridge.Status = Summary;
            ToolBridge.PaintTray = PaintTray;
            timer.Tick += (s,e) => Poll();
            timer.Start();
            RefreshList();
        }

        void Action(string cmd)
        {
            if (cmd == "pause") Pause(queue.Jobs);
            if (cmd == "resume") Resume(queue.Jobs);
            if (cmd == "add") { ToolBridge.Show(); url.Focus(); }
        }

        Download[] Selected() { return list.SelectedItems.Cast<Download>().ToArray(); }

        void Pause(IEnumerable<Download> jobs)
        {
            foreach (var j in jobs.Where(j => j.State == "排队" || j.State == "下载中"))
            {
                j.State = "已暂停";
                if (j.Running != null) j.Running.Cancel();
            }
            Save(); RefreshList();
        }

        void Resume(IEnumerable<Download> jobs)
        {
            foreach (var j in jobs.Where(j => j.State == "已暂停" || j.State == "失败"))
            {
                if (j.State == "失败") j.Retries = 0;
                j.State = "排队"; j.Error = null;
            }
            Save(); RefreshList();
        }

        void Reveal()
        {
            Reveal(Selected().FirstOrDefault());
        }

        void Reveal(Download job)
        {
            if (job == null) return;
            if (File.Exists(job.Final)) Process.Start("explorer.exe", "/select,\"" + job.Final + "\"");
            else if (Directory.Exists(job.Folder)) Process.Start("explorer.exe", "\"" + job.Folder + "\"");
        }

        void Remove()
        {
            Remove(Selected());
        }

        void Remove(Download[] jobs)
        {
            if (jobs.Length == 0) return;
            if (jobs.Any(j => j.Running != null)) { MessageBox.Show(this, "请先暂停并等待下载停止。"); return; }
            if (MessageBox.Show(this, "移除记录和未完成的分片？已完成的文件将原样保留。", Text,
                MessageBoxButtons.OKCancel) != DialogResult.OK) return;
            foreach (var j in jobs)
            {
                try { j.ClearParts(); queue.Jobs.Remove(j); }
                catch (Exception e) { notice = e.Message; }
            }
            Save(); RefreshList();
        }

        void AddLink()
        {
            string link = url.Text.Trim();
            if (!Download.ValidUrl(link)) { MessageBox.Show(this, "请粘贴有效的 HTTP 或 HTTPS 链接。"); return; }
            queue.Jobs.Insert(0, new Download { Url = link, Folder = queue.Folder, MaxSegments = queue.Segments,
                Name = String.IsNullOrWhiteSpace(customName.Text) ? null : Download.SafeName(customName.Text) });
            url.Clear(); customName.Clear(); filter = 0; Save(); RefreshList();
        }

        void Choose()
        {
            using (var d = new FolderBrowserDialog { SelectedPath = queue.Folder, Description = "新任务的下载目录（建议 NTFS）" })
                if (d.ShowDialog(this) == DialogResult.OK) { queue.Folder = d.SelectedPath; Save(); RefreshList(); }
        }

        static string SizeOf(double n)
        {
            if (n < 0) return "未知";
            var units = new [] { "B", "KB", "MB", "GB", "TB" };
            int i = 0;
            while (n >= 1024 && i < units.Length - 1) { n /= 1024; i++; }
            return n.ToString(i == 0 ? "0" : "0.0") + " " + units[i];
        }

        string Summary()
        {
            return String.Format("{0} 下载中  ·  {1}/s  ·  {2} 已完成", queue.Jobs.Count(j => j.State=="下载中"), SizeOf(queue.Jobs.Sum(j => j.Speed)),
                queue.Jobs.Count(j => j.State == "已完成"));
        }

        bool Save()
        {
            try { Storage.Save(file, queue); return true; }
            catch (Exception e) { notice = "保存失败 · " + e.Message; return false; }
        }

        void Poll()
        {
            DateTime now = DateTime.UtcNow;
            try
            {
                foreach (string incoming in Directory.GetFiles(ToolBridge.DataDir, "*.incoming"))
                {
                    var jobs = Storage.Read<List<Download>>(incoming);
                    foreach (var job in jobs.Where(job => !queue.Jobs.Any(j => j.Id == job.Id)))
                    {
                        job.Folder = queue.Folder;
                        job.MaxSegments = queue.Segments;
                        queue.Jobs.Insert(0, job);
                    }
                    if (Save()) File.Delete(incoming);
                }
            }
            catch (Exception e) { notice = "接收浏览器任务失败 · " + e.Message; }
            foreach (var j in workers.Keys.ToArray())
            {
                long n = Interlocked.Read(ref j.Received);
                j.Speed = Math.Max(0, n - j.LastReceived) / Math.Max(0.1, (now - previous).TotalSeconds);
                j.LastReceived = n;
                var worker = workers[j];
                if (!worker.IsCompleted) continue;
                Exception error = worker.IsFaulted ? worker.Exception.GetBaseException() : null;
                if (j.Final != null) { j.State = "已完成"; j.Error = null; }
                else if (!j.Running.IsCancellationRequested)
                {
                    var limit = error as RateLimit;
                    if (limit != null && j.Retries < 4)
                    {
                        j.RetryAt = limit.Deadline(j.Retries++, now);
                        j.State = "排队";
                    }
                    else { j.State = "失败"; j.Error = error == null ? "未完成" : error.Message; }
                }
                workers.Remove(j);
                j.Running.Dispose(); j.Running = null; j.Speed = 0;
                Save();
            }
            previous = now;
            foreach (var j in queue.Jobs.AsEnumerable().Reverse().Where(j => j.State == "排队" &&
                j.Running == null && j.RetryAt <= now).Take(Math.Max(0, queue.ParallelDownloads - workers.Count)))
            {
                j.State = "下载中";
                j.Running = new CancellationTokenSource();
                workers[j] = Task.Run(() => j.Run(j.Running.Token));
            }
            SampleSpeed();
            RefreshList();
        }

        protected override void OnFormClosed(FormClosedEventArgs e)
        {
            timer.Dispose();
            foreach (var j in workers.Keys) j.Running.Cancel();
            try { Task.WaitAll(workers.Values.ToArray(), 3500); } catch (AggregateException) { }
            foreach (var j in workers.Keys) if (j.Final != null) j.State = "已完成";
            if (!ToolBridge.Smoke) Save();
            base.OnFormClosed(e);
        }
    }
}
