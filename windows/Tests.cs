using System;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace SwiftDown
{
    internal static class Tests
    {
        static void Check(bool success, string name)
        {
            if (!success) throw new Exception("Test failed: " + name);
        }

        public static int Run()
        {
            string root = Path.Combine(Path.GetTempPath(), "SwiftDown-" + Guid.NewGuid().ToString("N"));
            Directory.CreateDirectory(root);
            try
            {
                Check(!Download.ValidUrl("file:///C:/bad") && Download.ValidUrl("https://example.com/"), "scheme");
                Check(Download.SafeName("../CON:a").IndexOfAny(Path.GetInvalidFileNameChars()) < 0 &&
                    Download.SafeName("aux.txt") == "_aux.txt", "safe names");
                DateTime now = DateTime.UtcNow;
                Check(new RateLimit("7").Deadline(0, now) == now.AddSeconds(7) &&
                    new RateLimit(null).Deadline(3, now) == now.AddSeconds(40), "backoff");
                using (var input = new MemoryStream())
                using (var output = new MemoryStream())
                {
                    var writer = new BinaryWriter(input);
                    foreach (string request in new [] { "{", "{\"type\":\"handshake\",\"id\":1}", "{\"type\":\"shutdown\",\"id\":2}" })
                    {
                        byte[] packet = Encoding.UTF8.GetBytes(request);
                        writer.Write(packet.Length); writer.Write(packet);
                    }
                    input.Position = 0;
                    Check(Browser.Run(input, output) == 0 && Encoding.UTF8.GetString(output.ToArray()).Contains("6.34.3"), "native handshake");
                }
                using (var server = new Fixture())
                {
                    File.WriteAllText(Path.Combine(root, "sample.bin"), "original");
                    var item = new Download { Url = server.Url + "parts", Folder = root };
                    try { item.Run(CancellationToken.None); throw new Exception("Missing HTTP 429"); }
                    catch (RateLimit rate) { Check(rate.RetryAfter == "2", "HTTP Retry-After"); }
                    item.Retries = 1;
                    try { item.Run(CancellationToken.None); throw new Exception("Missing truncated transfer error"); }
                    catch (IOException) { }
                    catch (WebException) { }
                    item.Retries = 0;
                    string path = Path.Combine(root, "queue.dat");
                    Storage.Save(path, item);
                    item = Storage.Read<Download>(path);
                    item.Run(CancellationToken.None);
                    Check(server.Resumed, "resumed the interrupted segment");
                    Check(File.ReadAllBytes(item.Final).SequenceEqual(server.Content), "range bytes");
                    Check(Path.GetFileName(item.Final) == "sample (2).bin" && File.ReadAllText(Path.Combine(root, "sample.bin")) == "original", "conflict");
                    Check(Directory.GetFiles(root, "*.swdownload").Length == 0, "partial cleanup");
                    var plain = new Download { Url = server.Url + "plain", Folder = root };
                    plain.Run(CancellationToken.None);
                    Check(File.ReadAllBytes(plain.Final).SequenceEqual(server.Content), "non-range transfer");
                }
                return 0;
            }
            finally { Directory.Delete(root, true); }
        }

        sealed class Fixture : IDisposable
        {
            public readonly byte[] Content = new byte[3145728 + 117];
            public readonly string Url;
            public volatile bool Resumed;
            readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
            readonly Task worker;
            bool throttle = true, truncate = true;
            volatile bool done;

            public Fixture()
            {
                new Random(11).NextBytes(Content);
                listener.Start();
                Url = "http://127.0.0.1:" + ((IPEndPoint)listener.LocalEndpoint).Port + "/";
                worker = Task.Run(() => {
                    while (!done)
                    {
                        try
                        {
                            using (var client = listener.AcceptTcpClient())
                            using (var stream = client.GetStream()) Serve(stream);
                        }
                        catch (SocketException) { if (!done) throw; }
                        catch (ObjectDisposedException) { if (!done) throw; }
                    }
                });
            }

            void Serve(NetworkStream stream)
            {
                stream.ReadTimeout = 5000;
                var reader = new StreamReader(stream, Encoding.ASCII);
                string request = reader.ReadLine(), line;
                int start = 0, end = Content.Length - 1;
                bool range = !request.Contains("/plain");
                while (!String.IsNullOrEmpty(line = reader.ReadLine()))
                {
                    var m = Regex.Match(line, @"^Range:\s*bytes=(\d+)-(\d+)", RegexOptions.IgnoreCase);
                    if (range && m.Success)
                    {
                        start = int.Parse(m.Groups[1].Value); end = int.Parse(m.Groups[2].Value);
                    }
                }
                if (start == 65536) Resumed = true;
                string status = range ? "206 Partial Content\r\nContent-Range: bytes " + start + "-" + end + "/" + Content.Length : "200 OK";
                int length = end - start + 1;
                if (throttle) { status = "429 Too Many Requests\r\nRetry-After: 2"; throttle = false; length = 0; }
                byte[] headers = Encoding.ASCII.GetBytes("HTTP/1.1 " + status +
                    "\r\nETag: \"abc\"\r\nContent-Disposition: attachment; filename=\"sample.bin\"\r\nContent-Length: " + length +
                    "\r\nConnection: close\r\n\r\n");
                stream.Write(headers, 0, headers.Length);
                if (length > 65536 && truncate) { length = 65536; truncate = false; }
                stream.Write(Content, start, length);
            }

            public void Dispose()
            {
                done = true; listener.Stop(); worker.Wait(1000);
            }
        }
    }
}
