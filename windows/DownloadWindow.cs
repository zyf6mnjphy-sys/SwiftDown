using System;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Linq;
using System.Threading;
using System.Windows.Forms;

namespace SwiftDown
{
    internal sealed partial class Manager
    {
        readonly Panel overview = new Panel();
        readonly DeskCard content = new DeskCard();
        readonly DeskButton[] filters = new DeskButton[3];
        readonly string[] categories = { "全部", "未完成", "已完成" };
        DeskButton pause, resume, remove, locate, folder;
        int filter;

        void BuildWindow()
        {
            Ui.Setup(this, "SwiftDown  ·  下载管理", 940, 620, 765, 466);
            DoubleBuffered = true;
            AllowDrop = true;
            DragEnter += (s,e) => {
                if (e.Data.GetDataPresent(DataFormats.UnicodeText)) e.Effect = DragDropEffects.Copy;
            };
            DragDrop += (s,e) => {
                string link = (e.Data.GetData(DataFormats.UnicodeText) as string ?? "").Trim();
                if (Download.ValidUrl(link)) { url.Text = link; url.Focus(); url.SelectAll(); }
            };
            var settings = Ui.Button("下载设置", () => { using (var d = SettingsWindow()) d.ShowDialog(this); });
            var allPause = Ui.Button("全部暂停", () => Action("pause"));
            var allResume = Ui.Button("全部继续", () => Action("resume"));
            Ui.Paint(overview, DrawOverview);

            var entry = new DeskCard();
            var linkBox = Ui.Input(url, "下载链接");
            var nameBox = Ui.Input(customName, "文件名");
            var paste = Ui.Button("粘贴", PasteLink);
            var add = Ui.Button("开始下载", AddLink, true);
            AcceptButton = add;
            entry.Controls.AddRange(new Control[] { linkBox, paste, nameBox, add });
            Ui.Arrange(entry, () => {
                int w = Ui.W(entry);
                Ui.At(linkBox, 15, 35, w-416, 36);
                Ui.At(paste, w-394, 35, 60, 36);
                Ui.At(nameBox, w-318, 35, 185, 36);
                Ui.At(add, w-122, 35, 107, 36);
            });
            Ui.Paint(entry, (g,w,h) => {
                Desk.Text(g, "下载链接", 16, 7, 68, 23, 12, Desk.Ink, true);
                Desk.Text(g, "HTTP / HTTPS", 83, 7, 141, 23, 11, Desk.Muted);
                Desk.Text(g, "文件名", w-317, 7, 54, 23, 12, Desk.Ink, true);
                Desk.Text(g, "留空自动识别", w-262, 7, 120, 23, 11, Desk.Muted);
            });
            for (int i=0; i<filters.Length; i++)
            {
                int selected = i;
                filters[i] = Ui.Button(categories[i], () => { filter = selected; RefreshList(); });
                Controls.Add(filters[i]);
            }
            pause = Ui.Button("暂停", () => Pause(Selected()));
            resume = Ui.Button("继续 / 重试", () => Resume(Selected()));
            locate = Ui.Button("定位文件", Reveal);
            remove = Ui.Button("移除记录", Remove);
            list.BackColor = Desk.Card;
            list.AccessibleName = "下载任务";
            list.DoubleClick += (s,e) => Reveal();
            list.SelectedIndexChanged += (s,e) => EnableActions();
            list.KeyDown += (s,e) => {
                if (e.KeyCode == Keys.Delete) Remove();
                if (e.KeyCode == Keys.Enter) { Reveal(); e.SuppressKeyPress = true; }
            };
            content.Controls.Add(list);
            Ui.Arrange(content, () => Ui.At(list, 8, 8, Ui.W(content)-16, Ui.H(content)-16));
            Ui.Paint(content, Empty);
            folder = Ui.Button("", OpenFolder);
            folder.ForeColor = Desk.Accent;
            folder.TextAlign = ContentAlignment.MiddleLeft;
            folder.AutoEllipsis = true;
            summary.ForeColor = Desk.Muted;
            Controls.AddRange(new Control[] { overview, settings, allPause, allResume, entry, pause, resume, locate, remove, content, folder, summary });
            Ui.Arrange(this, () => {
                int w = Ui.W(this), h = Ui.H(this);
                Ui.At(overview, 20, 7, w-324, 76);
                Ui.At(allPause, w-306, 27, 88, 34);
                Ui.At(allResume, w-210, 27, 88, 34);
                Ui.At(settings, w-114, 27, 94, 34);
                Ui.At(entry, 20, 88, w-40, 86);
                for (int i=0; i<filters.Length; i++) Ui.At(filters[i], 20+i*98, 188, 92, 33);
                Ui.At(pause, w-371, 188, 62, 33);
                Ui.At(resume, w-302, 188, 98, 33);
                Ui.At(locate, w-197, 188, 85, 33);
                Ui.At(remove, w-105, 188, 85, 33);
                Ui.At(content, 20, 235, w-40, h-300);
                Ui.At(folder, 20, h-51, w/2-9, 34);
                Ui.At(summary, w/2+21, h-51, w/2-41, 34);
            });
            Desk.Apply(this);
            list.DrawMode = DrawMode.OwnerDrawFixed;
            list.ItemHeight = Ui.Px(73);
            list.DrawItem += DrawTask;
        }

        void DrawOverview(Graphics g, int w, int h)
        {
            Desk.Logo(g, 0, 15, 45);
            Desk.Text(g, "下载管理", 59, 9, 168, 32, 22, Desk.Ink, true);
            Desk.Text(g, browserEnabled ? "Chrome 接管已开启" : "Chrome 接管未开启", 59, 41, 170, 23, 12,
                browserEnabled ? Desk.Green : Desk.Muted);
            Desk.Box(g, 220, 14, 1, 47, 0, Desk.Rim);
            Desk.Text(g, SizeOf(queue.Jobs.Sum(j => j.Speed)) + "/s", 239, 8, 132, 32, 20, Desk.Accent, true);
            Desk.Text(g, "当前速度", 240, 41, 119, 22, 12, Desk.Muted);
            int x = 373, end = w-10;
            if (end <= x+50) return;
            double max = Math.Max(1, speeds.DefaultIfEmpty().Max());
            int n = HistoryLength-speeds.Count;
            foreach (var value in speeds)
            {
                int left = x + (end-x)*n/HistoryLength;
                int next = x + (end-x)*(++n)/HistoryLength;
                int height = (int)Math.Round(34*value/max);
                if (height>0) Desk.Box(g, left, 45-height, Math.Max(1,next-left-1), height, 1, Desk.Accent);
            }
            Desk.Box(g,x,45,end-x,1,1,Desk.Rim);
            Desk.Text(g, "近 30 秒", x, 47, end-x, 18, 11, Desk.Muted, false, 2);
        }

        void Empty(Graphics g, int w, int h)
        {
            if (list.Items.Count != 0 || h < 90) return;
            int center = w/2, y = Math.Max(5, (h-145)/2);
            if (h >= 144)
            {
                Desk.Box(g, center-35, y, 70, 70, 35, Color.FromArgb(34, Desk.Accent));
                using (var pen = new Pen(Desk.Accent, 2.8f) {
                    StartCap = LineCap.Round, EndCap = LineCap.Round, LineJoin = LineJoin.Round })
                {
                    g.DrawLine(pen, center, y+17, center, y+40);
                    g.DrawLines(pen, new [] {new Point(center-10,y+31),new Point(center,y+41),new Point(center+10,y+31)});
                    g.DrawLines(pen, new [] {new Point(center-17,y+43),new Point(center-17,y+50),new Point(center+17,y+50),new Point(center+17,y+43)});
                }
                y += 81;
            }
            Desk.Text(g, filter==0 ? "暂无下载任务" : filter==1 ? "暂无未完成的任务" : "暂无已完成的任务", 0, y, w, 30, 17, Desk.Ink, true, 1);
            Desk.Text(g, filter==0 ? "粘贴或拖入链接，按 Enter 开始下载" : "切换到「全部」查看其他任务", 0, y+32, w, 24, 13, Desk.Muted, false, 1);
        }

        void DrawTask(object sender, DrawItemEventArgs e)
        {
            if (e.Index < 0 || e.Index >= list.Items.Count) return;
            var job = (Download)list.Items[e.Index];
            int w = (int)(e.Bounds.Width/Ui.Scale);
            Graphics g = e.Graphics;
            var state = g.Save();
            g.TranslateTransform(e.Bounds.Left, e.Bounds.Top);
            g.ScaleTransform(Ui.Scale, Ui.Scale);
            bool selected = (e.State & DrawItemState.Selected)!=0;
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.AntiAliasGridFit;
            using (var bg = new SolidBrush(Desk.Card)) g.FillRectangle(bg, 0, 0, w+1, 74);
            if (selected) Desk.Box(g, 0, 2, w, 69, 10, Color.FromArgb(49,70,99));
            else Desk.Box(g, 68, 72, w-83, 1, 0, Color.FromArgb(55,Desk.Muted));
            bool done = job.State == "已完成", limited = job.State == "排队" && job.RetryAt>DateTime.UtcNow;
            Color tint = done ? Desk.Green : job.State=="失败" ? Failed : job.State=="已暂停" || limited ? Amber : Desk.Accent;
            long bytes = done ? job.Total : Interlocked.Read(ref job.Received);
            double progress = done ? 1 : job.Total>0 ? Math.Min(1, bytes/(double)job.Total) : 0;
            string name = job.Final == null ? job.Name : Path.GetFileName(job.Final);
            string label = !String.IsNullOrEmpty(name) ? name : new Uri(job.Url).Host;
            string ext = String.IsNullOrEmpty(name) ? "HTTP" : Path.GetExtension(name).TrimStart('.').ToUpperInvariant();
            Desk.Box(g, 12, 15, 44, 44, 10, Color.FromArgb(32,tint));
            Desk.Text(g, String.IsNullOrEmpty(ext) ? "FILE" : ext, 14, 15, 40, 44, 11, tint, true, 1);
            Desk.Text(g, label, 70, 6, w-249, 24, 14, Desk.Ink, true);
            Desk.Text(g, job.Total>0 ? progress.ToString("P0") : "—", w-175, 6, 74, 24, 12, Desk.Muted, false, 2);
            Desk.Box(g, w-88, 9, 70, 21, 10, Color.FromArgb(29,tint));
            Desk.Text(g, limited ? "限流" : job.State, w-88, 9, 70, 21, 11, tint, true, 1);
            Desk.Box(g, 70, 35, w-88, 5, 2, Desk.Field);
            if (progress>0) Desk.Box(g, 70, 35, Math.Max(3,(int)((w-88)*progress)), 5, 2, tint);
            string size = SizeOf(bytes) + (done || job.Total<0 ? "" : " / "+SizeOf(job.Total));
            string message = limited ? job.RetryAt.ToLocalTime().ToString("T")+" 重试" : job.Error;
            if (job.Speed > 0) message = SizeOf(job.Speed)+"/s";
            Desk.Text(g, size, 70, 43, 230, 23, 12, Desk.Muted);
            Desk.Text(g, message ?? "", 305, 43, w-323, 23, 12, tint, false, 2);
            g.Restore(state);
        }

        void EnableActions()
        {
            var jobs = Selected();
            pause.Enabled = jobs.Any(j => j.State=="下载中" || j.State=="排队");
            resume.Enabled = jobs.Any(j => j.State=="已暂停" || j.State=="失败");
            remove.Enabled = jobs.Length>0 && jobs.All(j => j.Running==null);
            locate.Enabled = jobs.Length>0;
        }

        void RefreshList()
        {
            folder.Text = "   保存到   " + queue.Folder;
            summary.Text = notice ?? Summary();
            summary.ForeColor = notice == null ? Desk.Muted : Amber;
            int completed = queue.Jobs.Count(j => j.State == "已完成");
            int[] count = {queue.Jobs.Count, queue.Jobs.Count-completed, completed};
            for (int i=0; i<3; i++)
            {
                filters[i].Text = categories[i]+"   "+count[i];
                filters[i].BackColor = filter==i ? Color.FromArgb(43,74,116) : Desk.Card;
                filters[i].ForeColor = filter==i ? Desk.Accent : Desk.Ink;
            }
            var visible = queue.Jobs.Where(j => filter==0 || (j.State=="已完成") == (filter==2)).ToArray();
            if (!list.Items.Cast<Download>().SequenceEqual(visible))
            {
                var old = Selected();
                list.BeginUpdate();
                list.Items.Clear();
                list.Items.AddRange(visible);
                foreach (var item in old) if (list.Items.Contains(item)) list.SelectedItems.Add(item);
                list.EndUpdate();
            }
            list.Visible = visible.Length > 0;
            EnableActions();
            overview.Invalidate();
            list.Invalidate();
            if (visible.Length == 0) content.Invalidate();
        }

        Form SettingsWindow()
        {
            var d = new Form { MaximizeBox = false, MinimizeBox = false, FormBorderStyle = FormBorderStyle.FixedDialog, ShowInTaskbar = false };
            Ui.Setup(d, "下载设置", 542, 434, 542, 434);
            d.StartPosition = FormStartPosition.CenterParent;
            var card = new DeskCard();
            var chrome = new DeskSwitch { Text = "通过 Chrome FDM 扩展接管公开下载", Checked = browserEnabled,
                CheckAlign = ContentAlignment.MiddleRight };
            string path = queue.Folder;
            int parallel = queue.ParallelDownloads, segments = queue.Segments;
            var choose = Ui.Button("更改目录", () => {
                using (var picker = new FolderBrowserDialog { SelectedPath = path, Description = "新任务的下载目录（建议 NTFS）" })
                    if (picker.ShowDialog(d) == DialogResult.OK) { path = picker.SelectedPath; card.Invalidate(); }
            });
            d.Controls.Add(card);
            Ui.At(card, 20, 68, 502, 292);
            card.Controls.AddRange(new Control[] { choose, chrome });
            Ui.At(choose, 388, 17, 96, 34);
            Ui.At(chrome, 16, 206, 468, 32);
            for (int i=0; i<4; i++)
            {
                int delta = i%2 == 0 ? -1 : 1;
                bool jobs = i<2;
                var stepper = Ui.Button(delta < 0 ? "−" : "+", () => {
                    if (jobs) parallel = Math.Max(1, Math.Min(8, parallel+delta));
                    else segments = Math.Max(1, Math.Min(8, segments+delta));
                    card.Invalidate();
                });
                stepper.AccessibleName = (jobs ? "最大同时下载数" : "单文件最大分片数") + stepper.Text;
                card.Controls.Add(stepper);
                Ui.At(stepper, 359+(i%2)*89, 84+(i/2)*50, 36, 32);
            }
            Ui.Paint(d, (g,w,h) => {
                Desk.Logo(g, 22, 17, 34);
                Desk.Text(g, "下载设置", 69, 15, 220, 37, 19, Desk.Ink, true);
                Desk.Text(g, "分片设置仅对新建任务生效", 21, 375, 262, 36, 12, Desk.Muted);
            });
            Ui.Paint(card, (g,w,h) => {
                Desk.Text(g, "保存目录", 17, 11, 350, 22, 14, Desk.Ink, true);
                Desk.Text(g, path, 17, 33, 358, 24, 12, Desk.Muted);
                Desk.Box(g, 17, 66, w-34, 1, 0, Desk.Rim);
                Desk.Text(g, "最大同时下载数", 17, 84, 300, 32, 14, Desk.Ink);
                Desk.Text(g, "单文件最大分片数", 17, 134, 300, 32, 14, Desk.Ink);
                Desk.Text(g, parallel.ToString(), 396, 84, 51, 32, 15, Desk.Accent, true, 1);
                Desk.Text(g, segments.ToString(), 396, 134, 51, 32, 15, Desk.Accent, true, 1);
                Desk.Box(g, 17, 188, w-34, 1, 0, Desk.Rim);
                Desk.Text(g, "仅接收公开的 HTTP / HTTPS 链接。需登录的网站请在浏览器中下载。", 17, 244, w-34, 28, 12, Desk.Muted);
            });
            var cancel = Ui.Button("取消", d.Close);
            var apply = Ui.Button("保存设置", () => {
                try
                {
                    if (!ToolBridge.Smoke && chrome.Checked != browserEnabled)
                    {
                        Browser.Configure(chrome.Checked);
                        browserEnabled = Browser.Enabled();
                    }
                    queue.ParallelDownloads = parallel; queue.Segments = segments; queue.Folder = path;
                    RefreshList();
                    if (ToolBridge.Smoke || Save()) d.Close();
                    else MessageBox.Show(d, notice);
                }
                catch (Exception ex) { MessageBox.Show(d, ex.Message); }
            }, true);
            d.Controls.AddRange(new Control[] { cancel, apply });
            Ui.At(cancel, 316, 378, 93, 35);
            Ui.At(apply, 418, 378, 104, 35);
            d.AcceptButton = apply; d.CancelButton = cancel;
            Desk.Apply(d);
            return d;
        }
    }
}
