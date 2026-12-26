using System;
using System.IO;
using System.Globalization;
using System.Linq;
using System.Net;
using System.Net.Mime;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace SwiftDown
{
    internal sealed class RateLimit : Exception
    {
        internal readonly string RetryAfter;
        public RateLimit(string header) : base("HTTP 429") { RetryAfter = header; }
        public DateTime Deadline(int attempts, DateTime now)
        {
            int seconds;
            DateTime date;
            if (int.TryParse(RetryAfter, out seconds) && seconds >= 0)
                return now.AddSeconds(Math.Max(1, seconds));
            if (DateTime.TryParse(RetryAfter, CultureInfo.InvariantCulture,
                DateTimeStyles.AdjustToUniversal | DateTimeStyles.AssumeUniversal, out date) && date > now)
                return date;
            return now.AddSeconds(5 << Math.Min(attempts, 3));
        }
    }

    public sealed class Download
    {
        public Guid Id = Guid.NewGuid();
        public string Url, Folder, Name, Final, Error, Referrer, Agent;
        public string State = "排队";
        public long Total = -1;
        public int Retries;
        public int MaxSegments = 8;
        public DateTime RetryAt;
        [System.Web.Script.Serialization.ScriptIgnore] public long Received;
        internal CancellationTokenSource Running;
        internal long LastReceived;
        internal double Speed;

        public static bool ValidUrl(string text)
        {
            Uri uri;
            return Uri.TryCreate(text, UriKind.Absolute, out uri) &&
                (uri.Scheme == "http" || uri.Scheme == "https") && !String.IsNullOrEmpty(uri.Host)
                && uri.UserInfo.Length == 0 && !text.Any(char.IsControl);
        }

        public static string SafeName(string name)
        {
            string s = new string((name ?? "").Select(c => Path.GetInvalidFileNameChars().Contains(c)
                || Char.GetUnicodeCategory(c) == UnicodeCategory.Format ? '_' : c).ToArray()).Trim(' ', '.');
            if (s.Length == 0) s = "download.bin";
            if (Regex.IsMatch(s, @"^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³]) *(?:\.|$)", RegexOptions.IgnoreCase)) s = "_" + s;
            if (s.Length > 150) s = s.Substring(0, 110) + s.Substring(s.Length - 40);
            return s;
        }

        static string Suggested(HttpWebResponse response)
        {
            string disposition = response.Headers["Content-Disposition"];
            if (!String.IsNullOrEmpty(disposition))
            {
                var m = Regex.Match(disposition, @"filename\*\s*=\s*UTF-8'[^']*'([^;]+)", RegexOptions.IgnoreCase);
                if (m.Success) return Uri.UnescapeDataString(m.Groups[1].Value.Trim('"', ' '));
                try
                {
                    string n = new ContentDisposition(disposition).FileName;
                    if (!String.IsNullOrWhiteSpace(n)) return n;
                }
                catch (FormatException) { }
            }
            return Uri.UnescapeDataString(Path.GetFileName(response.ResponseUri.AbsolutePath));
        }

        string Part(int i) { return Path.Combine(Folder, "." + Id.ToString("N") + "." + i + ".swdownload"); }

        public void ClearParts()
        {
            for (int i = -2; i < 8; i++) File.Delete(Part(i));
        }

        HttpWebRequest Request(long first, long last, string validator)
        {
            if (!ValidUrl(Url)) throw new InvalidDataException("仅支持 HTTP 或 HTTPS 链接");
            var req = (HttpWebRequest)WebRequest.Create(Url);
            req.Timeout = req.ReadWriteTimeout = 30000;
            req.Headers["Accept-Encoding"] = "identity";
            req.UserAgent = String.IsNullOrWhiteSpace(Agent) ? "SwiftDown/1.0 (Windows)" : Agent;
            if (ValidUrl(Referrer)) req.Referer = Referrer;
            if (last >= 0) req.AddRange(first, last);
            if (validator != null) req.Headers["If-Range"] = validator;
            return req;
        }

        static HttpWebResponse Open(HttpWebRequest req)
        {
            try { return (HttpWebResponse)req.GetResponse(); }
            catch (WebException e)
            {
                using (var response = e.Response as HttpWebResponse)
                {
                    if (response != null && (int)response.StatusCode == 429)
                        throw new RateLimit(response.Headers["Retry-After"]);
                    throw;
                }
            }
        }

        static string Validator(HttpWebResponse response)
        {
            string etag = response.Headers["ETag"];
            return etag != null && etag.StartsWith("\"") ? etag : response.Headers["Last-Modified"];
        }

        static long Size(HttpWebResponse response, long first, long last)
        {
            var value = response.Headers["Content-Range"] ?? "";
            Match match = Regex.Match(value, @"^bytes (\d+)-(\d+)/(\d+)$", RegexOptions.IgnoreCase);
            if (response.StatusCode != HttpStatusCode.PartialContent || !match.Success ||
                long.Parse(match.Groups[1].Value) != first || long.Parse(match.Groups[2].Value) != last ||
                (response.ContentLength != -1 && response.ContentLength != last - first + 1))
                throw new InvalidDataException("服务器返回的分片范围有误，请重试");
            return long.Parse(match.Groups[3].Value);
        }

        void Copy(HttpWebResponse response, string path, long offset, long expected, CancellationToken token)
        {
            if (!String.IsNullOrEmpty(response.ContentEncoding) && response.ContentEncoding != "identity")
                throw new InvalidDataException("服务器不支持原始字节传输");
            using (var input = response.GetResponseStream())
            using (var file = new FileStream(path, offset == 0 ? FileMode.CreateNew : FileMode.Append, FileAccess.Write, FileShare.Read))
            {
                if (file.Length != offset) throw new IOException("分片已被修改");
                byte[] buffer = new byte[65536];
                int n;
                while ((n = input.Read(buffer, 0, buffer.Length)) > 0)
                {
                    token.ThrowIfCancellationRequested();
                    if (expected >= 0 && file.Position + n > expected) throw new IOException("响应超过预期大小");
                    file.Write(buffer, 0, n);
                    Interlocked.Add(ref Received, n);
                }
                if (expected >= 0 && file.Length != expected) throw new IOException("下载中断，可尝试继续");
            }
        }

        void Piece(int index, int count, string validator, CancellationToken token)
        {
            long length = Total / count;
            long first = index * length, last = index == count - 1 ? Total - 1 : first + length - 1;
            string path = Part(index);
            long offset = File.Exists(path) ? new FileInfo(path).Length : 0;
            if (offset > last - first + 1) throw new IOException("分片长度异常");
            if (offset == 0) File.Delete(path);
            Interlocked.Add(ref Received, offset);
            if (offset == last - first + 1) return;
            token.ThrowIfCancellationRequested();
            var req = Request(first + offset, last, validator);
            using (token.Register(req.Abort))
            using (var response = Open(req))
            {
                if (Size(response, first + offset, last) != Total || Validator(response) != validator)
                    throw new InvalidDataException("资源已更新，请重试");
                Copy(response, path, offset, last - first + 1, token);
            }
        }

        // Each segment's file length is its durable checkpoint. Only reuse with a server validator.
        public void Run(CancellationToken token)
        {
            Directory.CreateDirectory(Folder);
            Interlocked.Exchange(ref Received, 0);
            var req = Request(0, 0, null);
            string validator;
            try
            {
                using (token.Register(req.Abort))
                using (var response = Open(req))
                {
                    if (String.IsNullOrEmpty(Name)) Name = SafeName(Suggested(response));
                    validator = Validator(response);
                    if (response.StatusCode == HttpStatusCode.OK)
                    {
                        ClearParts();
                        Total = response.ContentLength;
                        Copy(response, Part(0), 0, Total, token);
                        Publish(token);
                        return;
                    }
                    Total = Size(response, 0, 0);
                }
            }
            catch (WebException e)
            {
                if (e.Response == null || ((HttpWebResponse)e.Response).StatusCode != HttpStatusCode.RequestedRangeNotSatisfiable)
                    throw;
                validator = null;
            }

            // Avoid recombining different revisions of unversioned resources.
            if (String.IsNullOrEmpty(validator))
            {
                req = Request(0, -1, null);
                using (token.Register(req.Abort))
                using (var response = Open(req))
                {
                    if (response.StatusCode != HttpStatusCode.OK) throw new IOException("无法获取完整文件");
                    if (String.IsNullOrEmpty(Name)) Name = SafeName(Suggested(response));
                    Total = response.ContentLength;
                    ClearParts();
                    Copy(response, Part(0), 0, Total, token);
                }
                Publish(token);
                return;
            }
            int count = (int)Math.Min(Math.Max(1, Math.Min(8, MaxSegments)), Math.Max(1, Total / 1048576));
            string stamp = validator + "\n" + Total + "\n" + count;
            if (!File.Exists(Part(-1)) || File.ReadAllText(Part(-1)) != stamp)
            {
                ClearParts();
                File.WriteAllText(Part(-1), stamp);
            }
            try
            {
                Parallel.For(0, count, new ParallelOptions { CancellationToken = token, MaxDegreeOfParallelism = Retries > 0 ? 1 : count },
                    i => Piece(i, count, validator, token));
            }
            catch (AggregateException e)
            {
                var errors = e.Flatten().InnerExceptions;
                throw errors.OfType<RateLimit>().FirstOrDefault() ?? errors[0];
            }
            if (count == 1) { Publish(token); return; }
            // Merge to a new file, keeping each checkpoint intact through cancellation or a crash.
            File.Delete(Part(-2));
            using (var output = new FileStream(Part(-2), FileMode.CreateNew, FileAccess.Write, FileShare.None))
            {
                for (int i = 0; i < count; i++)
                using (var source = File.OpenRead(Part(i)))
                {
                    byte[] buffer = new byte[65536];
                    int n;
                    while ((n = source.Read(buffer, 0, buffer.Length)) > 0)
                    {
                        token.ThrowIfCancellationRequested();
                        output.Write(buffer, 0, n);
                    }
                }
                if (output.Length != Total) throw new IOException("合并后的长度有误");
            }
            Publish(token, -2);
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFile(string path, uint access, int share, IntPtr security, int mode, int attrs, IntPtr template);

        static void MarkInternet(string path)
        {
            using (var handle = CreateFile(path + ":Zone.Identifier", 0x40000000, 0, IntPtr.Zero, 2, 0, IntPtr.Zero))
            {
                if (handle.IsInvalid) throw new IOException("无法写入 Internet 来源标记，请使用本机 NTFS 下载目录");
                using (var stream = new FileStream(handle, FileAccess.Write))
                {
                    byte[] data = Encoding.ASCII.GetBytes("[ZoneTransfer]\r\nZoneId=3\r\n");
                    stream.Write(data, 0, data.Length);
                }
            }
        }

        void Publish(CancellationToken token, int index = 0)
        {
            string file = Part(index);
            if (Total < 0) Total = new FileInfo(file).Length;
            token.ThrowIfCancellationRequested();
            try
            {
                MarkInternet(file);
                string safe = SafeName(Name);
                for (int i = 1; i <= 10000; i++)
                {
                    string dest = Path.Combine(Folder, i == 1 ? safe :
                        Path.GetFileNameWithoutExtension(safe) + " (" + i + ")" + Path.GetExtension(safe));
                    try { File.Move(file, dest); Final = dest; break; }
                    catch (IOException) { if (!File.Exists(dest) && !Directory.Exists(dest)) throw; }
                }
                if (Final == null) throw new IOException("文件名冲突过多");
            }
            finally
            {
                if (Final != null)
                    try { ClearParts(); } catch (IOException) { } catch (UnauthorizedAccessException) { }
            }
        }
    }
}
