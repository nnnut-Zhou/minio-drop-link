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

        public string MakeObjectKey(string fullPath) { return MakeObjectKey(fullPath,Guid.NewGuid().ToString("N")); }
        public string MakeObjectKey(string fullPath,string jobId)
        {
            string name = Path.GetFileName(fullPath);
            if (String.IsNullOrWhiteSpace(name) || name == "." || name == ".." || name.Any(Char.IsControl))
                throw new ArgumentException("不能使用这个文件名。");
            string key = (Prefix.Length == 0 ? "" : Prefix + "/") + jobId + "/" + name;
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

    internal sealed class McProgress
    {
        public double Percent;
        public bool Approximate;
        public string Counters, Speed, Eta;
        private static readonly Regex Ansi=new Regex(@"\x1B\[[0-?]*[ -/]*[@-~]",RegexOptions.CultureInvariant);
        private const string Unit=@"(?:[KMGTPE](?:i)?B|B)";
        private const string Qty=@"[0-9]+(?:\.[0-9]+)?";
        private const string Duration=@"(?:[0-9]+(?:\.[0-9]+)?(?:ns|µs|us|ms|s|m|h|d))+";
        private static readonly Regex Frame=new Regex(
            @"(?<count>(?<done>"+Qty+@")\s*(?<doneUnit>"+Unit+@")\s*/\s*(?<total>"+Qty+@")\s*(?<totalUnit>"+Unit+@"))\s*(?:\[[=> \-]*\]\s*)?(?:(?<pct>"+Qty+@")%\s*)?(?:(?<speed>"+Qty+@"\s*"+Unit+@"/s)\s*)?(?<eta>"+Duration+@")?\s*$",
            RegexOptions.CultureInvariant);
        private static double Bytes(Group amount,Group unit)
        {
            double n;
            if(!Double.TryParse(amount.Value,NumberStyles.AllowDecimalPoint,CultureInfo.InvariantCulture,out n))return 0;
            string u=unit.Value;
            int exponent=u=="B"?0:"KMGTPE".IndexOf(u[0])+1;
            return n*Math.Pow(u.Contains("i")?1024.0:1000.0,exponent);
        }
        public static McProgress Parse(string line)
        {
            if(String.IsNullOrEmpty(line)||line.Length>4096)return null;
            Match match=Frame.Match(Ansi.Replace(line,""));
            if(!match.Success)return null;
            double pc;
            bool approx=!match.Groups["pct"].Success;
            if(approx)
            {
                double all=Bytes(match.Groups["total"],match.Groups["totalUnit"]);
                if(all<=0)return null;
                pc=Math.Min(100,100*Bytes(match.Groups["done"],match.Groups["doneUnit"])/all);
            }
            else if(!Double.TryParse(match.Groups["pct"].Value,NumberStyles.AllowDecimalPoint,CultureInfo.InvariantCulture,out pc)||pc<0||pc>100)return null;
            return new McProgress{Percent=pc,Approximate=approx,Counters=match.Groups["count"].Value,
                Speed=match.Groups["speed"].Value,Eta=pc>=100?"":match.Groups["eta"].Value};
        }
    }

    internal sealed class McRunner
    {
        readonly string executable;
        public McRunner(string executablePath) { executable = Path.GetFullPath(executablePath); }
        enum Operation { Upload, Sign, Stat }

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

        public async Task Upload(string source, Profile p, string key, string jobId, IProgress<McProgress> progress, CancellationToken cancel)
        {
            await Run(p, Operation.Upload, new [] {"cp","--attr","mdl-job="+jobId,Path.GetFullPath(source),p.RemoteAlias("dlin",key)}, progress, cancel);
        }

        public async Task<string> Sign(Profile p, string key, CancellationToken cancel)
        {
            string output=await Run(p, Operation.Sign, new [] {"share","download","--expire","24h",p.RemoteAlias("dlout",key)}, null, cancel);
            var records=ReadRecords(output);
            if(records!=null)
            {
                var links=records.Where(j=>Field(j,"status")=="success")
                    .Select(j=>Field(j,"share")).Where(s=>!String.IsNullOrEmpty(s)&&SignedLink.Valid(s,p,key)).ToArray();
                if(links.Length==1)return links[0];
            }
            throw new McFailure("签名链接未通过检查：应为配置的 HTTPS 公网 S3 地址和同一个对象。");
        }

        public async Task<bool> IsCommitted(Profile p, string key, string jobId, long length, CancellationToken cancel)
        {
            string output=await Run(p, Operation.Stat, new[]{"stat","--no-list",p.RemoteAlias("dlin",key)},null,cancel);
            var records=ReadRecords(output);
            if(records==null||records.Count!=1)return false;
            var d=records[0];object size,meta;
            long n;
            if(Field(d,"status")!="success"||Field(d,"type")!="file"||
                !d.TryGetValue("size",out size)||!(size is int||size is long)||
                !Int64.TryParse(Convert.ToString(size,CultureInfo.InvariantCulture),NumberStyles.None,CultureInfo.InvariantCulture,out n)||
                n!=length||!d.TryGetValue("metadata",out meta))return false;
            var labels=meta as Dictionary<string,object>;
            if(labels==null)return false;
            var IDs=labels.Where(k=>String.Equals(k.Key,"X-Amz-Meta-Mdl-Job",StringComparison.OrdinalIgnoreCase)||
                                String.Equals(k.Key,"Mdl-Job",StringComparison.OrdinalIgnoreCase))
                        .Select(k=>k.Value as string).ToArray();
            return IDs.Length==1&&String.Equals(IDs[0],jobId,StringComparison.Ordinal);
        }

        internal static string Field(Dictionary<string,object> d,string name)
        {object v;return d.TryGetValue(name,out v)?v as string:null;}

        internal static List<Dictionary<string,object>> ReadRecords(string output)
        {
            if(String.IsNullOrEmpty(output))return null;
            var json=new JavaScriptSerializer{MaxJsonLength=65536,RecursionLimit=16};
            var list=new List<Dictionary<string,object>>();
            int start=-1,depth=0;bool quoted=false,escaped=false;
            for(int i=0;i<output.Length;i++)
            {
                char c=output[i];
                if(depth==0){if(c=='{'){start=i;depth=1;}else if(!Char.IsWhiteSpace(c))return null;continue;}
                if(quoted)
                {
                    if(escaped){escaped=false;continue;}
                    if(c=='\\')escaped=true;else if(c=='"')quoted=false;continue;
                }
                if(c=='"'){quoted=true;continue;}
                if(c=='{'){depth++;continue;}
                if(c!='}'||--depth!=0)continue;
                try { var row=json.Deserialize<Dictionary<string,object>>(output.Substring(start,i-start+1));if(row==null)return null;list.Add(row); }
                catch(InvalidOperationException){return null;}
                catch(ArgumentException){return null;}
            }
            return depth==0?list:null;
        }

        Task<string> Run(Profile p, Operation op, string[] command, IProgress<McProgress> progress, CancellationToken cancel)
        {
            return Task.Run(()=>{
                cancel.ThrowIfCancellationRequested();
                string scratch=StoragePaths.NewSession();
                try
                {
                    var info=new ProcessStartInfo(executable) {
                        WorkingDirectory=scratch, UseShellExecute=false, CreateNoWindow=true,
                        RedirectStandardError=true, RedirectStandardOutput=true,
                        StandardOutputEncoding=Encoding.UTF8, StandardErrorEncoding=Encoding.UTF8
                    };
                    var env=info.EnvironmentVariables;
                    foreach(string name in env.Keys.Cast<string>().ToArray())
                        if(name.StartsWith("MC_",StringComparison.OrdinalIgnoreCase)||
                            name.StartsWith("MINIO_",StringComparison.OrdinalIgnoreCase)||
                            name.EndsWith("_PROXY",StringComparison.OrdinalIgnoreCase))env.Remove(name);
                    env["MC_UPDATE"]="off";env["MINIO_UPDATE"]="off";env["NO_PROXY"]="*";
                    bool signing=op==Operation.Sign, numericProgress=op==Operation.Upload;
                    env[signing?"MC_HOST_dlout":"MC_HOST_dlin"]=p.HostVariable(signing?p.Download:p.Upload);
                    var flags=new List<string>{"--config-dir",scratch,"--no-color","--disable-pager"};
                    if(!numericProgress)flags.Add("--json");
                    info.Arguments=String.Join(" ",flags.Concat(command).Select(Quote));

                    var output=new StringBuilder();bool overflow=false;
                    using(var proc=new Process{StartInfo=info})
                    {
                        // Redact by construction: no original output leaves these readers.
                        proc.ErrorDataReceived+=(sender,args)=>{};
                        proc.OutputDataReceived+=(sender,args)=>{
                            if(numericProgress)
                            {
                                if(progress!=null)
                                {
                                    var parsed=McProgress.Parse(args.Data);
                                    if(parsed!=null)progress.Report(parsed);
                                }
                                return;
                            }
                            if(args.Data==null||overflow)return;
                            if(output.Length+args.Data.Length>65536){overflow=true;output.Clear();return;}
                            output.AppendLine(args.Data);
                        };
                        cancel.ThrowIfCancellationRequested();
                        proc.Start();proc.BeginOutputReadLine();proc.BeginErrorReadLine();
                        using(cancel.Register(()=>{
                            try{if(!proc.HasExited)proc.Kill();}
                            catch(InvalidOperationException){}
                            catch(System.ComponentModel.Win32Exception){}
                        }))
                        {
                            proc.WaitForExit();
                            if(proc.ExitCode!=0)
                            {
                                cancel.ThrowIfCancellationRequested();
                                if(op==Operation.Stat)throw new McFailure("无法查证远端对象，可能尚未上传、没有读取权限或连接故障。");
                                throw new McFailure(signing?"外网签名失败，请检查外网 S3 入口和读取权限。":"上传未能确认成功，请先查验远端。");
                            }
                        }
                    }
                    return overflow?null:output.ToString();
                }
                finally
                {
                    try{Directory.Delete(scratch,true);}
                    catch(IOException){}
                    catch(UnauthorizedAccessException){}
                    // A leftover private directory is swept at the next single-instance startup.
                }
            },cancel);
        }
    }
}
