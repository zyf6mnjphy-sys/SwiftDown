using System;
using System.Collections.Generic;
using System.IO;
using System.Diagnostics;
using System.Linq;
using System.Security.Cryptography;
using System.Text;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32;

namespace SwiftDown
{
    internal static class Storage
    {
        public static JavaScriptSerializer Json()
        {
            return new JavaScriptSerializer { MaxJsonLength = 32 * 1024 * 1024 };
        }

        // Links may include signed query strings. Never put them in process arguments or logs.
        public static void Save(string path, object obj)
        {
            byte[] data = Encoding.UTF8.GetBytes(Json().Serialize(obj));
            string temp = path + "." + Guid.NewGuid().ToString("N") + ".tmp";
            try
            {
                File.WriteAllBytes(temp, ProtectedData.Protect(data, null, DataProtectionScope.CurrentUser));
                if (File.Exists(path)) File.Replace(temp, path, null);
                else File.Move(temp, path);
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }

        public static T Read<T>(string path)
        {
            byte[] data = ProtectedData.Unprotect(File.ReadAllBytes(path), null, DataProtectionScope.CurrentUser);
            return Json().Deserialize<T>(Encoding.UTF8.GetString(data));
        }
    }

    internal static class Browser
    {
        public static readonly string[] Origins = {
            "chrome-extension://ahmpjcflkgiildlgicmcieglgoilbfdp/",
            "chrome-extension://mdfcjfioplkdchnhcpcobaheocanedjg/"
        };
        const string Host = "org.freedownloadmanager.fdm5.cnh";
        const string Key = @"Software\Google\Chrome\NativeMessagingHosts\" + Host;
        static string Manifest { get { return Path.Combine(ToolBridge.DataDir, Host + ".json"); } }
        static string Settings { get { return Path.Combine(ToolBridge.DataDir, "browser.dat"); } }

        public static bool Enabled()
        {
            using (var key = Registry.CurrentUser.OpenSubKey(Key))
                return key != null && String.Equals(Manifest, key.GetValue(null) as string, StringComparison.OrdinalIgnoreCase);
        }

        public static void Configure(bool enable)
        {
            if (enable)
            {
                using (var existing = Registry.CurrentUser.OpenSubKey(Key))
                using (var machine = Registry.LocalMachine.OpenSubKey(Key))
                    if (machine != null || (existing != null && !Enabled())) throw new InvalidOperationException("已注册其他 FDM 助手，未修改。");
                var json = Storage.Json().Serialize(new {
                    name = Host, description = "SwiftDown", path = Application.ExecutablePath, type = "stdio", allowed_origins = Origins
                });
                File.WriteAllText(Manifest, json, new UTF8Encoding(false));
                using (var key = Registry.CurrentUser.CreateSubKey(Key)) key.SetValue("", Manifest);
            }
            else if (Enabled())
            {
                using (var key = Registry.CurrentUser.OpenSubKey(Key, true))
                    key.DeleteValue("", false);
                File.Delete(Manifest);
            }
        }

        static string Value(Dictionary<string,object> d, params string[] keys)
        {
            foreach (string key in keys)
            {
                object val;
                if (d.TryGetValue(key, out val) && val is string && !String.IsNullOrWhiteSpace(val as string)) return ((string)val).Trim();
            }
            return null;
        }

        static bool Enqueue(Dictionary<string,object> message)
        {
            var content = message["create_downloads"] as Dictionary<string,object>;
            var downloads = content["downloads"] as System.Collections.IList;
            if (downloads == null || downloads.Count == 0) return false;
            var jobs = new List<Download>();
            foreach (var d in downloads.Cast<Dictionary<string,object>>())
            {
                // Let the browser handle POST bodies, authentication and private sessions.
                string url = Value(d, "url", "originalUrl");
                if (!Download.ValidUrl(url) || Value(d, "postData", "httpPostData") != null) return false;
                string name = Value(d, "suggestedName", "filename");
                jobs.Add(new Download { Url = url, Name = name == null ? null : Download.SafeName(name),
                    Referrer = Value(d, "httpReferer", "referrer"), Agent = Value(d, "userAgent") });
            }
            string path = Path.Combine(ToolBridge.DataDir, Guid.NewGuid().ToString("N") + ".incoming");
            Storage.Save(path, jobs);
            try { StartApp("--tray"); }
            catch { File.Delete(path); throw; }
            return true;
        }

        static void StartApp(string arg)
        {
            using (Process.Start(new ProcessStartInfo(Application.ExecutablePath, arg) { UseShellExecute = true })) { }
        }

        static object Defaults()
        {
            return new {
                browser = new {
                    menu = new { dllink = "1", dlall = "1", dlselected = "1", dlpage = "0", dlvideo = "0", dlYtChannel = "0" },
                    monitor = new {
                        enable = "1", allowDownload = "1", skipSmallerThan = "0", skipExtensions = "pls m3u", catchExtensions = "",
                        skipServersEnabled = "0", skipServers = "", skipIfKeyPressed = "0",
                        video = new { enable = "0", enableSnifferDll = "0", showButton = "0" }
                    }
                }, locale = ""
            };
        }

        static object Respond(Dictionary<string,object> msg, string type, object id)
        {
            switch (type)
            {
                case "handshake":
                    return new { id, type, error = "", result = "", version = "6.34.3.6948", bt = false, yt = false };
                case "ui_strings":
                    return new { id, type, error = "", strings = new {
                        dlbyfdm = "使用 SwiftDown 下载", dllink = "使用 SwiftDown 下载",
                        dlall = "全部使用 SwiftDown 下载", dlselected = "使用 SwiftDown 下载所选"
                    }};
                case "query_settings":
                    return new { id, type, error = "", result = "", settings = File.Exists(Settings) ? Storage.Read<object>(Settings) : Defaults() };
                case "post_settings":
                    if (msg.ContainsKey("post_settings")) Storage.Save(Settings, msg["post_settings"]);
                    break;
                case "key_state":
                    return new { id, type, error = "", pressed = false };
                case "create_downloads":
                    bool accepted = Enqueue(msg);
                    return new { id, type, result = accepted ? "1" : "0", error = accepted ? "" : "swiftdown_unavailable" };
                case "fdm_json_task":
                    string inner = Value(msg, "json");
                    if (inner != null && Value(Storage.Json().Deserialize<Dictionary<string,object>>(inner), "type") == "optionsClick")
                        StartApp("--show");
                    break;
                case "shutdown": break;
                default:
                    if (id == null || id.ToString() == "" || id.ToString() == "0") return null;
                    break;
            }
            return new { id, type, error = "", result = "" };
        }

        public static int Run(Stream input, Stream output)
        {
            var json = Storage.Json();
            using (var reader = new BinaryReader(input, Encoding.UTF8, true))
            using (var writer = new BinaryWriter(output, Encoding.UTF8, true))
            try
            {
                while (true)
                {
                    int length = reader.ReadInt32();
                    if (length <= 0 || length > 16000000) break;
                    byte[] data = reader.ReadBytes(length);
                    if (data.Length != length) break;
                    Dictionary<string,object> msg;
                    try { msg = json.Deserialize<Dictionary<string,object>>(Encoding.UTF8.GetString(data)); }
                    catch (ArgumentException) { continue; }
                    catch (InvalidOperationException) { continue; }
                    if (msg == null) continue;
                    string type = Value(msg, "type") ?? "";
                    object id, result;
                    msg.TryGetValue("id", out id);
                    try { result = Respond(msg, type, id); }
                    catch (Exception) { result = new { id, type, error = "swiftdown_unavailable", result = "0" }; }
                    if (result == null) continue;
                    byte[] bytes = Encoding.UTF8.GetBytes(json.Serialize(result));
                    writer.Write(bytes.Length);
                    writer.Write(bytes);
                    writer.Flush();
                    if (type == "shutdown") break;
                }
            }
            catch (EndOfStreamException) { }
            catch (IOException) { return 1; }
            return 0;
        }
    }
}
