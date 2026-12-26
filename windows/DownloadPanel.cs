using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

namespace SwiftDown
{
    internal sealed partial class Manager
    {
        const int HistoryLength = 60;
        readonly Queue<double> speeds = new Queue<double>(HistoryLength);
        static readonly Color Amber = Color.FromArgb(255,195,111);
        static readonly Color Failed = Color.FromArgb(255,134,143);

        void SampleSpeed()
        {
            if (speeds.Count == HistoryLength) speeds.Dequeue();
            speeds.Enqueue(queue.Jobs.Sum(j => j.Speed));
            if (ToolBridge.Popup != null && ToolBridge.Popup.Visible) ToolBridge.Popup.RefreshContent();
        }

        void PaintTray(TrayPanel p)
        {
            int active = queue.Jobs.Count(j => j.State == "下载中");
            int waiting = queue.Jobs.Count(j => j.State == "排队");
            int paused = queue.Jobs.Count(j => j.State == "已暂停");
            int failed = queue.Jobs.Count(j => j.State == "失败");
            int done = queue.Jobs.Count(j => j.State == "已完成");
            bool busy = active + waiting > 0;
            int y = ToolPanel.Header(p, active > 0 ? active + " 下载中" : waiting > 0 ? waiting + " 排队中" : failed > 0 ? failed + " 失败" :
                paused > 0 ? paused + " 已暂停" : done > 0 ? "全部完成" : "空闲",
                busy ? TrayPanel.Accent : failed > 0 ? Failed : paused > 0 ? Amber : done > 0 ? TrayPanel.Green : TrayPanel.Muted);
            PaintSpeed(p, y);
            y += 84;
            int width = p.Width - 32;
            string[] labels = { "排队", "暂停", "失败", "完成" };
            int[] totals = { waiting, paused, failed, done };
            Color[] colors = { TrayPanel.Accent, Amber, Failed, TrayPanel.Green };
            for (int i = 0; i < labels.Length; i++)
            {
                int x = 16 + width * i / 4;
                if (i != 0) p.Box(x, y+5, 1, 31, 0, TrayPanel.Line);
                p.Text(totals[i].ToString(), x, y, width/4, 21, 17, totals[i] > 0 ? colors[i] : TrayPanel.Ink, true, 1);
                p.Text(labels[i], x, y+21, width/4, 17, 11, TrayPanel.Muted, false, 1);
            }
            y += 47;
            if (p.Preview)
            {
                // A passive hover shows only aggregate data, never a URL, filename or local path.
                if (active > 0)
                {
                    var jobs = queue.Jobs.Where(j => j.State == "下载中").ToArray();
                    double received = jobs.Sum(j => (double)Interlocked.Read(ref j.Received));
                    double total = jobs.All(j => j.Total > 0) ? jobs.Sum(j => (double)j.Total) : 0;
                    p.Rule(16, y, width);
                    p.Text("传输进度", 16, y+7, 85, 22, 12, TrayPanel.Muted);
                    p.Text(SizeOf(received) + (total > 0 ? " / " + SizeOf(total) : " 已下载"), 101, y+7, width-85, 22, 12, TrayPanel.Ink, false, 2);
                    if (total > 0) ToolPanel.Meter(p, 16, y+35, width, received/total, TrayPanel.Accent);
                    y += total > 0 ? 46 : 32;
                }
                else
                {
                    p.Rule(16, y, width);
                    p.Text("Chrome 下载接管", 16, y+6, 160, 24, 12, TrayPanel.Muted);
                    p.Text(browserEnabled ? "已开启" : "未开启", 182, y+6, 110, 24, 12, browserEnabled ? TrayPanel.Green : TrayPanel.Muted, false, 2);
                    y += 31;
                }
                ToolPanel.Footer(p, y);
                return;
            }

            var jobsToShow = queue.Jobs.OrderBy(j => j.State == "下载中" ? 0 : j.State == "已完成" ? 2 : 1).Take(6).ToArray();
            if (jobsToShow.Length > 0)
            {
                p.Rule(16, y, width);
                p.Text("下载任务", 16, y+6, 88, 30, 13, TrayPanel.Ink, true);
                if (busy) Link(p, "全部暂停", 115, y+7, 72, () => Action("pause"), false);
                if (paused+failed > 0) Link(p, "全部继续", 191, y+7, 72, () => Action("resume"), false);
                if (done > 0) Link(p, "清已完成", 267, y+7, 81, () => Remove(queue.Jobs.Where(j => j.State == "已完成").ToArray()), true);
                y += 42;
                foreach (var job in jobsToShow)
                {
                    PaintJob(p, job, y);
                    y += 65;
                }
                y += 4;
            }

            bool add = p.Hit("新建下载", 16, y, 157, 36, () => Action("add"));
            p.Box(16, y, 157, 36, 9, add ? Color.FromArgb(64,128,222) : Color.FromArgb(41,105,199));
            p.Symbol("\uE710", 46, y+9, 18, TrayPanel.Ink);
            p.Text("新建下载", 72, y, 96, 36, 13, TrayPanel.Ink, true);
            p.Button("粘贴链接并确认", 181, y, 167, 36, PasteLink);
            y += 45;
            bool folderHot = p.Hit("打开下载目录", 16, y, 194, 31, OpenFolder);
            if (folderHot) p.Box(16, y, 194, 31, 8, TrayPanel.Hover);
            using (var folderPen = new Pen(TrayPanel.Accent, 1.4f) { LineJoin = System.Drawing.Drawing2D.LineJoin.Round })
                p.G.DrawPolygon(folderPen, new [] {
                    new Point(21, y+9), new Point(27, y+9), new Point(29, y+11),
                    new Point(37, y+11), new Point(37, y+22), new Point(21, y+22)
                });
            string directory = Path.GetFileName(queue.Folder.TrimEnd('\\'));
            p.Text(String.IsNullOrEmpty(directory) ? queue.Folder : directory, 46, y, 157, 31, 12, TrayPanel.Ink);
            p.Text(browserEnabled ? "Chrome 已接管" : "Chrome 未接管", 214, y, 134, 31, 12, browserEnabled ? TrayPanel.Green : TrayPanel.Muted, false, 2);
            ToolPanel.Footer(p, y+39, queue.Jobs.Count > 6 ? "全部任务 (" + queue.Jobs.Count + ")" : "打开下载管理");
        }

        void PaintSpeed(TrayPanel p, int y)
        {
            int w = p.Width-32;
            p.Box(16, y, w, 75, 12, TrayPanel.Surface);
            p.Text("当前速度", 29, y+7, 90, 22, 12, TrayPanel.Muted);
            double speed = queue.Jobs.Sum(j => j.Speed);
            p.Text(SizeOf(speed) + "/s", 28, y+28, 145, 35, 22, TrayPanel.Ink, true);
            int x = 172, right = p.Width-30;
            p.Text("近 30 秒", x, y+5, right-x, 20, 11, TrayPanel.Muted, false, 2);
            p.Rule(x, y+58, right-x);
            double max = Math.Max(1, speeds.DefaultIfEmpty().Max());
            if (max == 1 && speed == 0)
            {
                p.Text("尚无传输", x, y+27, right-x, 24, 12, TrayPanel.Muted, false, 2);
                return;
            }
            int n = HistoryLength - speeds.Count;
            foreach (double value in speeds)
            {
                int left = x + (right-x)*n/HistoryLength;
                int next = x + (right-x)*(++n)/HistoryLength;
                int height = (int)Math.Round(31*value/max);
                if (value > 0) p.Box(left, y+58-Math.Max(2,height), Math.Max(1,next-left-1), Math.Max(2,height), 1, TrayPanel.Accent);
            }
        }

        void PaintJob(TrayPanel p, Download j, int y)
        {
            bool complete = j.State == "已完成", active = j.State == "下载中", waiting = j.State == "排队";
            Color color = complete ? TrayPanel.Green : j.State == "失败" ? Failed : j.State == "已暂停" ? Amber : TrayPanel.Accent;
            long bytes = complete ? j.Total : Interlocked.Read(ref j.Received);
            double progress = complete ? 1 : j.Total > 0 ? bytes/(double)j.Total : 0;
            string filename = j.Final != null ? Path.GetFileName(j.Final) : j.Name ?? new Uri(j.Url).Host;
            bool hot = p.Hit("定位 " + filename, 16, y, 241, 59, () => Reveal(j));
            p.Box(16, y, 332, 59, 10, hot ? TrayPanel.Hover : TrayPanel.Surface);
            p.Text(filename, 28, y+4, 169, 21, 13, TrayPanel.Ink, true);
            p.Text(active && j.Total > 0 ? progress.ToString("P0") : j.State, 197, y+4, 51, 21, 11, color, false, 2);
            ToolPanel.Meter(p, 28, y+27, 220, progress, color);
            string details = waiting && j.RetryAt > DateTime.UtcNow ? "限流 · " + j.RetryAt.ToLocalTime().ToString("T") + " 重试" :
                SizeOf(bytes) + (j.Total > 0 && !complete ? " / " + SizeOf(j.Total) : "") + (active ? "   " + SizeOf(j.Speed) + "/s" : "");
            p.Text(details, 28, y+35, 220, 20, 11, TrayPanel.Muted);
            if (complete) Link(p, "定位", 260, y+15, 42, () => Reveal(j), true);
            else if (active || waiting) Link(p, "暂停", 260, y+15, 42, () => Pause(new [] { j }), false);
            else Link(p, j.State == "失败" ? "重试" : "继续", 260, y+15, 42, () => Resume(new [] { j }), false);
            if (j.Running == null)
            {
                bool over = p.Hit("移除 " + filename, 308, y+14, 33, 31, () => Remove(new [] { j }));
                if (over) p.Box(308, y+14, 33, 31, 8, TrayPanel.Hover);
                p.Symbol("\uE711", 315, y+20, 19, over ? Failed : TrayPanel.Muted);
            }
        }

        static void Link(TrayPanel p, string label, int x, int y, int w, Action click, bool dismiss)
        {
            bool hot = p.Hit(label, x, y, w, 29, click, dismiss);
            p.Box(x, y, w, 29, 8, Color.FromArgb(hot ? 60 : 25, TrayPanel.Accent));
            p.Text(label, x, y, w, 29, 12, TrayPanel.Accent, false, 1);
        }

        void PasteLink()
        {
            if (ToolBridge.Smoke) return;
            Action("add");
            try
            {
                string text = Clipboard.GetText().Trim();
                if (Download.ValidUrl(text))
                {
                    url.Text = text;
                    url.SelectAll();
                }
                else MessageBox.Show(this, "剪贴板没有有效的 HTTP 或 HTTPS 链接。");
            }
            catch (ExternalException) { MessageBox.Show(this, "剪贴板暂时不可用，请稍后重试。"); }
        }

        void OpenFolder()
        {
            if (Directory.Exists(queue.Folder)) Process.Start("explorer.exe", "\"" + queue.Folder + "\"");
            else { ToolBridge.Show(); Choose(); }
        }
    }
}
