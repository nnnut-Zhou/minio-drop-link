using System;
using System.Collections;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Security.AccessControl;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

namespace MinioDropLink
{
    internal sealed class Profile
    {
        public readonly Uri Upload, Download;
        public readonly string Access, Secret, Bucket, Prefix;
        public const int ExpirySeconds = 86400;
        public Profile(string upload, string download, string access, string secret, string bucket, string prefix)
        {
            Upload = Endpoint(upload, false);
            Download = Endpoint(download, true);
            if (!Regex.IsMatch(access ?? "", @"\A[A-Za-z0-9_.+-]{3,128}\z") ||
                String.IsNullOrEmpty(secret) || secret.Length > 512 || secret.IndexOf(':') >= 0 ||
                secret.Any(Char.IsControl))
                throw new ArgumentException("请填写访问密钥和秘密密钥；当前版不支持 STS 或含冒号的秘密密钥。");
            Access = access; Secret = secret;
            Bucket = (bucket ?? "").Trim();
            if (!Regex.IsMatch(Bucket, @"\A[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]\z") ||
                Bucket.Contains("..") || Regex.IsMatch(Bucket, @"\A[0-9]+(\.[0-9]+){3}\z"))
                throw new ArgumentException("请输入有效的 S3 Bucket 名称。");
            Prefix = (prefix ?? "").Trim().Trim('/');
            if (Prefix.Length > 0 && Prefix.Split('/').Any(s => s.Length == 0 || s == "." || s == ".." ||
                    s.Any(c => Char.IsControl(c) || c == '\\' || c == ':' || c == '?' || c == '#')))
                throw new ArgumentException("前缀用 / 分隔，不支持空路径、点路径或保留符号。");
            if (Encoding.UTF8.GetByteCount(Prefix) > 700)
                throw new ArgumentException("对象前缀太长。");
        }

        private static Uri Endpoint(string input, bool requireHttps)
        {
            Uri u;
            if (!Uri.TryCreate((input ?? "").Trim(), UriKind.Absolute, out u) ||
                (u.Scheme != "https" && (requireHttps || u.Scheme != "http")) ||
                String.IsNullOrEmpty(u.Host) || !String.IsNullOrEmpty(u.UserInfo) || u.AbsolutePath != "/" ||
                !String.IsNullOrEmpty(u.Query) || !String.IsNullOrEmpty(u.Fragment))
                throw new ArgumentException(requireHttps ?
                    "外网签名地址必须是 HTTPS S3 入口，只填协议、域名和可选端口。" :
                    "内网上传地址必须是 HTTP(S) S3 入口，只填协议、域名和可选端口。");
            return u;
        }

        public string RemoteAlias(string alias, string key) { return alias + "/" + Bucket + "/" + key; }

        public string MakeObjectKey(string fullPath)
        {
            string name = Path.GetFileName(fullPath);
            if (String.IsNullOrWhiteSpace(name) || name == "." || name == ".." || name.Any(Char.IsControl))
                throw new ArgumentException("不能使用这个文件名。");
            string key = (Prefix.Length == 0 ? "" : Prefix + "/") + Guid.NewGuid().ToString("N") + "/" + name;
            if (Encoding.UTF8.GetByteCount(key) > 1024) throw new ArgumentException("对象键超过 1024 字节。");
            return key;
        }

        public string HostVariable(Uri endpoint)
        {
            // mc RELEASE.2025-08-13... splits this raw user info itself. Do not URI-escape the password.
            return endpoint.Scheme + "://" + Access + ":" + Secret + "@" + endpoint.Authority;
        }

        public bool SameDestination(Profile other)
        {
            return Upload == other.Upload && Download == other.Download && Bucket == other.Bucket;
        }
    }

    internal static class SignedLink
    {
        public static bool Valid(string raw, Profile p, string key)
        {
            Uri u;
            if (!Uri.TryCreate(raw, UriKind.Absolute, out u) || raw.Length > 16000 ||
                !u.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase) ||
                !u.IdnHost.Equals(p.Download.IdnHost, StringComparison.OrdinalIgnoreCase) ||
                u.Port != p.Download.Port || u.UserInfo.Length != 0 || u.Fragment.Length != 0 ||
                !String.Equals(Uri.UnescapeDataString(u.AbsolutePath), "/" + p.Bucket + "/" + key, StringComparison.Ordinal))
                return false;

            var query = new Dictionary<string, string>(StringComparer.Ordinal);
            foreach (string pair in u.Query.TrimStart('?').Split('&'))
            {
                int equals = pair.IndexOf('=');
                if (equals < 1) return false;
                string name = Uri.UnescapeDataString(pair.Substring(0, equals));
                if (query.ContainsKey(name)) return false;
                query.Add(name, Uri.UnescapeDataString(pair.Substring(equals + 1)));
            }
            string sig, algorithm, expire, credential, signed, date;
            return query.TryGetValue("X-Amz-Algorithm", out algorithm) && algorithm == "AWS4-HMAC-SHA256" &&
                query.TryGetValue("X-Amz-Signature", out sig) && Regex.IsMatch(sig, @"\A[0-9a-fA-F]{64}\z") &&
                query.TryGetValue("X-Amz-Expires", out expire) && expire == Profile.ExpirySeconds.ToString(CultureInfo.InvariantCulture) &&
                query.TryGetValue("X-Amz-Date", out date) && Regex.IsMatch(date, @"\A[0-9]{8}T[0-9]{6}Z\z") &&
                query.TryGetValue("X-Amz-Credential", out credential) && !String.IsNullOrEmpty(credential) &&
                query.TryGetValue("X-Amz-SignedHeaders", out signed) && signed.Split(';').Contains("host");
        }
    }

    internal static class StoragePaths
    {
        #if TEST
        internal static string TestRoot;
#endif
        public static string Root
        {
            get {
#if TEST
                if (!String.IsNullOrEmpty(TestRoot)) return TestRoot;
                throw new InvalidOperationException("未设置测试目录。");
#else
                return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MinioDropLink");
#endif
            }
        }
        public static string Sessions { get { return Path.Combine(Root, "mc-sessions"); } }

        public static DirectoryInfo PrivateDirectory(string directory)
        {
            SecurityIdentifier me = WindowsIdentity.GetCurrent().User;
            var acl = new DirectorySecurity();
            acl.SetAccessRuleProtection(true, false);
            acl.AddAccessRule(new FileSystemAccessRule(me, FileSystemRights.FullControl,
                InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit,
                PropagationFlags.None, AccessControlType.Allow));
            DirectoryInfo dir = Directory.CreateDirectory(directory, acl);
            if ((dir.Attributes & FileAttributes.ReparsePoint) != 0)
                throw new IOException("应用目录不能是链接。");
            dir.SetAccessControl(acl);
            return dir;
        }

        public static string NewSession()
        {
            PrivateDirectory(Root); PrivateDirectory(Sessions);
            return PrivateDirectory(Path.Combine(Sessions, Guid.NewGuid().ToString("N"))).FullName;
        }

        public static void Sweep()
        {
            PrivateDirectory(Root); DirectoryInfo sessions = PrivateDirectory(Sessions);
            foreach (DirectoryInfo dir in sessions.EnumerateDirectories())
                if (Regex.IsMatch(dir.Name, @"\A[0-9a-f]{32}\z") && (dir.Attributes & FileAttributes.ReparsePoint) == 0)
                    try { dir.Delete(true); } catch (IOException) { } catch (UnauthorizedAccessException) { }
        }
    }

    public sealed class SettingsDocument
    {
        public string Upload { get; set; }
        public string Download { get; set; }
        public string Bucket { get; set; }
        public string Prefix { get; set; }
        public string CredentialData { get; set; }
    }

    internal static class SettingsStore
    {
        private static string FileName { get { return Path.Combine(StoragePaths.Root, "settings.json"); } }

        public static Profile Load()
        {
            if (!File.Exists(FileName)) return null;
            if ((File.GetAttributes(FileName) & FileAttributes.ReparsePoint) != 0 || new FileInfo(FileName).Length > 65536)
                throw new IOException("无效设置文件。");
            var json = new JavaScriptSerializer();
            SettingsDocument d = json.Deserialize<SettingsDocument>(File.ReadAllText(FileName, Encoding.UTF8));
            if (d == null || String.IsNullOrEmpty(d.CredentialData)) throw new IOException("无效设置文件。");
            byte[] clear = ProtectedData.Unprotect(Convert.FromBase64String(d.CredentialData), null, DataProtectionScope.CurrentUser);
            try
            {
                string[] credentials = json.Deserialize<string[]>(Encoding.UTF8.GetString(clear));
                if (credentials == null || credentials.Length != 2) throw new IOException("无效凭据。");
                return new Profile(d.Upload, d.Download, credentials[0], credentials[1], d.Bucket, d.Prefix);
            }
            finally { Array.Clear(clear, 0, clear.Length); }
        }

        public static void Save(Profile profile)
        {
            StoragePaths.PrivateDirectory(StoragePaths.Root);
            var json = new JavaScriptSerializer();
            byte[] clear = Encoding.UTF8.GetBytes(json.Serialize(new string[]{profile.Access,profile.Secret}));
            try
            {
                var d = new SettingsDocument { Upload = profile.Upload.GetLeftPart(UriPartial.Authority),
                    Download = profile.Download.GetLeftPart(UriPartial.Authority), Bucket = profile.Bucket,
                    Prefix = profile.Prefix, CredentialData = Convert.ToBase64String(ProtectedData.Protect(clear, null, DataProtectionScope.CurrentUser)) };
                string tmp = FileName + "." + Guid.NewGuid().ToString("N") + ".tmp";
                try
                {
                    File.WriteAllText(tmp, json.Serialize(d), new UTF8Encoding(false));
                    if (File.Exists(FileName))
                    {
                        if ((File.GetAttributes(FileName) & FileAttributes.ReparsePoint) != 0)
                            throw new IOException("设置文件不能是链接。");
                        File.Replace(tmp, FileName, null);
                    }
                    else File.Move(tmp, FileName);
                }
                finally { if (File.Exists(tmp)) File.Delete(tmp); }
            }
            finally { Array.Clear(clear, 0, clear.Length); }
        }
    }

    internal static class McBinary
    {
        public const string Sha256 = "c8db13ebeda31497f354c0e950809db0ae9b2a2a69b8afee68c128c37300c157";
        public static bool Verify(string path)
        {
            using (FileStream file = File.OpenRead(path))
            using (SHA256 sha = SHA256.Create())
                return BitConverter.ToString(sha.ComputeHash(file)).Replace("-", "").Equals(Sha256, StringComparison.OrdinalIgnoreCase);
        }
    }

    internal sealed class McFailure : Exception
    {
        public McFailure(string message) : base(message) { }
    }

    internal sealed class McRunner
    {
        readonly string executable;
        public McRunner(string executablePath) { executable = Path.GetFullPath(executablePath); }

        internal static string Quote(string argument)
        {
            var b = new StringBuilder("\"");
            int slash = 0;
            foreach (char c in argument)
            {
                if (c == '\\') { slash++; continue; }
                if (c == '"') { b.Append('\\', slash * 2 + 1); }
                else b.Append('\\', slash);
                b.Append(c); slash = 0;
            }
            return b.Append('\\', slash * 2).Append('"').ToString();
        }

        public Task Upload(string source, Profile p, string key, CancellationToken cancel)
        {
            return Run(p, false, new [] {"cp", Path.GetFullPath(source), p.RemoteAlias("dlin", key)}, key, cancel);
        }

        public Task<string> Sign(Profile p, string key, CancellationToken cancel)
        {
            return Run(p, true, new [] {"share", "download", "--expire", "24h", p.RemoteAlias("dlout", key)}, key, cancel);
        }

        internal static string ReadShareOutput(string output, Profile p, string key)
        {
            // Upstream share emits formatted (multiline) JSON, potentially alongside other JSON messages.
            var json = new JavaScriptSerializer { MaxJsonLength=65536, RecursionLimit=16 };
            int start=-1, depth=0, matches=0;
            bool quoted=false, escaped=false;
            string result=null;
            for(int i=0;i<output.Length;i++)
            {
                char c=output[i];
                if (depth==0)
                {
                    if(c=='{') {start=i;depth=1;}
                    else if(!Char.IsWhiteSpace(c)) return null;
                    continue;
                }
                if(quoted)
                {
                    if(escaped) {escaped=false;continue;}
                    if(c=='\\') escaped=true;
                    else if(c=='"')quoted=false;
                    continue;
                }
                if(c=='"') {quoted=true;continue;}
                if(c=='{') {depth++;continue;}
                if(c!='}'||--depth!=0)continue;
                try
                {
                    var record=json.Deserialize<Dictionary<string, object>>(output.Substring(start,i-start+1));
                    object status, share;
                    if(record!=null&&record.TryGetValue("status",out status)&&Equals(status,"success")&&
                        record.TryGetValue("share",out share)&&share is string&&SignedLink.Valid((string)share,p,key))
                    { matches++;result=(string)share; }
                }
                catch(InvalidOperationException){return null;}
                catch(ArgumentException){return null;}
                catch(UriFormatException){return null;}
            }
            return depth==0&&matches==1?result:null;
        }

        Task<string> Run(Profile p, bool signing, string[] command, string key, CancellationToken cancel)
        {
            return Task.Run(()=>{
                cancel.ThrowIfCancellationRequested();
                string scratch = StoragePaths.NewSession();
                try
                {
                    var info = new ProcessStartInfo(executable) {
                        WorkingDirectory = scratch, UseShellExecute = false, CreateNoWindow = true,
                        RedirectStandardError = true, RedirectStandardOutput = true,
                        StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
                    };
                    var env = info.EnvironmentVariables;
                    foreach (string n in env.Keys.Cast<string>().ToArray())
                        if (n.StartsWith("MC_", StringComparison.OrdinalIgnoreCase) ||
                            n.StartsWith("MINIO_", StringComparison.OrdinalIgnoreCase) ||
                            n.EndsWith("_PROXY", StringComparison.OrdinalIgnoreCase))
                            env.Remove(n);
                    env["MC_UPDATE"] = "off";
                    env["MINIO_UPDATE"] = "off";
                    env["NO_PROXY"] = "*";
                    env[signing ? "MC_HOST_dlout" : "MC_HOST_dlin"] = p.HostVariable(signing ? p.Download : p.Upload);
                    info.Arguments = String.Join(" ", new[] {"--config-dir", scratch, "--json", "--no-color", "--disable-pager"}.Concat(command).Select(Quote));

                    var output = new StringBuilder();
                    bool overflow = false;
                    using (var proc = new Process { StartInfo = info })
                    {
                        // mc diagnostics can contain URLs or secrets; never log or display raw output.
                        proc.ErrorDataReceived += (sender, args) => { };
                        proc.OutputDataReceived += (sender, args) =>
                        {
                            if (!signing || args.Data==null || overflow) return;
                            if (output.Length + args.Data.Length > 65536) { overflow=true;output.Clear();return; }
                            output.AppendLine(args.Data);
                        };
                        cancel.ThrowIfCancellationRequested();
                        proc.Start();
                        proc.BeginOutputReadLine(); proc.BeginErrorReadLine();
                        using (cancel.Register(()=>{
                            try { if (!proc.HasExited) proc.Kill(); }
                            catch (InvalidOperationException) {}
                            catch (System.ComponentModel.Win32Exception) {}
                        }))
                        {
                            proc.WaitForExit();
                            if (proc.ExitCode != 0)
                            {
                                cancel.ThrowIfCancellationRequested();
                                throw new McFailure(signing ?
                                    "外网签名失败。检查外网 S3 入口是否可达、Bucket 是否相同、凭据是否有读取权限。" :
                                    "上传失败。检查内网 S3 入口、Bucket 和写入权限。");
                            }
                        }
                    }
                    if (!signing) return null;
                    string link = overflow ? null : ReadShareOutput(output.ToString(), p, key);
                    if (link==null)
                        throw new McFailure("签名链接未通过检查：应为配置的 HTTPS 公网 S3 地址和同一个对象。");
                    return link;
                }
                finally
                {
                    // mc also records presigned links under --config-dir; destroy the private directory after each step.
                    try { Directory.Delete(scratch, true); }
                    catch (IOException) { throw new McFailure("临时记录未能清理。请关闭应用后重开，不要转发临时文件。"); }
                    catch (UnauthorizedAccessException) { throw new McFailure("临时记录未能清理。请关闭应用后重开，不要转发临时文件。"); }
                }
            }, cancel);
        }
    }
}
