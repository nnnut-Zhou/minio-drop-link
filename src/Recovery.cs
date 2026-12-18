using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Web.Script.Serialization;

namespace MinioDropLink
{
    public sealed class ProfileRecord
    {
        public string Upload { get; set; }
        public string Download { get; set; }
        public string Access { get; set; }
        public string Secret { get; set; }
        public string Bucket { get; set; }
        public string Prefix { get; set; }

        internal static ProfileRecord From(Profile p)
        {
            return new ProfileRecord {
                Upload=p.Upload.GetLeftPart(UriPartial.Authority), Download=p.Download.GetLeftPart(UriPartial.Authority),
                Access=p.Access, Secret=p.Secret, Bucket=p.Bucket, Prefix=p.Prefix
            };
        }
        internal Profile ToProfile() { return new Profile(Upload,Download,Access,Secret,Bucket,Prefix); }
    }

    public enum JobPhase { Queued, Uploading, Uncertain, Uploaded, Signing, Complete, SourceChanged, Replaced }

    public sealed class UploadJob
    {
        public string FilePath { get; set; }
        public string ObjectKey { get; set; }
        public string Id { get; set; }
        public string Template { get; set; }
        public ProfileRecord Snapshot { get; set; }
        public long Length { get; set; }
        public long WriteTicks { get; set; }
        public JobPhase Phase { get; set; }
        [ScriptIgnore] public string Link { get; set; }
        [ScriptIgnore] public string Detail { get; set; }

        internal static UploadJob New(string path, Profile profile, string template)
        {
            var file=new FileInfo(path);
            string full=file.FullName;
            string jobId=Guid.NewGuid().ToString("N");
            return new UploadJob { FilePath=full, ObjectKey=profile.MakeObjectKey(full,jobId), Id=jobId,
                Template=template, Snapshot=ProfileRecord.From(profile), Length=file.Length,
                WriteTicks=file.LastWriteTimeUtc.Ticks, Phase=JobPhase.Queued };
        }

        internal bool MatchesFile(string path)
        {
            var f=new FileInfo(path);
            return f.Exists && f.Length==Length && f.LastWriteTimeUtc.Ticks==WriteTicks;
        }

        internal FileStream LockOriginal()
        {
            if (!MatchesFile(FilePath)) throw new SourceChangedException();
            var file=new FileStream(FilePath,FileMode.Open,FileAccess.Read,FileShare.Read);
            try { if (file.Length!=Length || !MatchesFile(FilePath)) throw new SourceChangedException(); return file; }
            catch { file.Dispose(); throw; }
        }

        internal static string Label(JobPhase value)
        {
            switch(value) {
            case JobPhase.Queued: return "待上传";
            case JobPhase.Uploading: return "上传中";
            case JobPhase.Uncertain: return "上传结果未确认";
            case JobPhase.Uploaded: return "已上传，待签名";
            case JobPhase.Signing: return "正在签名";
            case JobPhase.Complete: return "已完成";
            case JobPhase.SourceChanged: return "原文件移动或已更改";
            case JobPhase.Replaced: return "已另建重传任务，旧对象未删除";
            default: return "未知状态";
            }
        }
        public override string ToString()
        {
            return Label(Phase)+" · "+Path.GetFileName(FilePath)+" · "+Template+(String.IsNullOrEmpty(Detail)?"":" · "+Detail);
        }
    }

    internal sealed class SourceChangedException : IOException {}
    internal sealed class JournalFailure : IOException {}
    public sealed class NamedTemplate
    {
        public string Name { get; set; }
        public ProfileRecord Profile { get; set; }
    }
    public sealed class WorkspaceDocument
    {
        public int Version { get; set; }
        public string SelectedTemplate { get; set; }
        public List<NamedTemplate> Templates { get; set; }
        public List<UploadJob> Jobs { get; set; }

        internal const int JobLimit=250, TemplateLimit=50;
        internal NamedTemplate Find(string name)
        {
            return Templates.FirstOrDefault(t=>String.Equals(t.Name,name,StringComparison.OrdinalIgnoreCase));
        }
        internal void Upsert(string name, Profile profile)
        {
            name=CheckedName(name);
            var t=Find(name);
            if(t==null)
            {
                if(Templates.Count>=TemplateLimit)throw new ArgumentException("最多保存 50 个模板。");
                Templates.Add(new NamedTemplate{Name=name,Profile=ProfileRecord.From(profile)});
                SelectedTemplate=name;
            }
            else {t.Profile=ProfileRecord.From(profile);SelectedTemplate=t.Name;}
        }
        internal static string CheckedName(string name)
        {
            name=(name??"").Trim();
            if(name.Length==0||name.Length>40||name.Any(Char.IsControl))
                throw new ArgumentException("模板名需要 1 到 40 个字符。");
            return name;
        }
    }

    internal static class WorkspaceStore
    {
        private const int Limit=8*1024*1024;
        private static string PathName {get {return Path.Combine(StoragePaths.Root,"workspace-v2.dat");}}
        private static JavaScriptSerializer Json() {return new JavaScriptSerializer{MaxJsonLength=Limit,RecursionLimit=32};}
        public static WorkspaceDocument Load()
        {
            StoragePaths.PrivateDirectory(StoragePaths.Root);
            if (!File.Exists(PathName))
            {
                var blank=new WorkspaceDocument {Version=2,Templates=new List<NamedTemplate>(),Jobs=new List<UploadJob>()};
                Profile legacy=SettingsStore.Load();
                if(legacy!=null)
                {
                    blank.Upsert("默认",legacy);
                    Save(blank); // Keep the v0.1 settings for rollback. Credential bytes are encrypted in both files.
                }
                return blank;
            }
            var f=new FileInfo(PathName);
            if((f.Attributes&FileAttributes.ReparsePoint)!=0||f.Length>Limit)
                throw new IOException("任务文件无效。");
            byte[] clear=ProtectedData.Unprotect(File.ReadAllBytes(PathName),null,DataProtectionScope.CurrentUser);
            try
            {
                var d=Json().Deserialize<WorkspaceDocument>(Encoding.UTF8.GetString(clear));
                if(d==null||d.Version!=2||d.Jobs==null||d.Templates==null||d.Jobs.Count>WorkspaceDocument.JobLimit||
                        d.Templates.Count>WorkspaceDocument.TemplateLimit||
                        d.Templates.Select(t=>t.Name).Distinct(StringComparer.OrdinalIgnoreCase).Count()!=d.Templates.Count||
                        d.Jobs.Select(j=>j.Id).Distinct(StringComparer.Ordinal).Count()!=d.Jobs.Count)
                    throw new IOException("任务文件无效。");
                foreach(var t in d.Templates){ WorkspaceDocument.CheckedName(t.Name);t.Profile.ToProfile(); }
                bool normalized=false;
                foreach(var j in d.Jobs)
                {
                    WorkspaceDocument.CheckedName(j.Template);
                    var p=j.Snapshot.ToProfile();
                    Guid value;
                    string start=(p.Prefix.Length==0?"":p.Prefix+"/")+j.Id+"/";
                    if(!Enum.IsDefined(typeof(JobPhase),j.Phase)||!Guid.TryParseExact(j.Id,"N",out value)||
                        String.IsNullOrEmpty(j.FilePath)||!Path.IsPathRooted(j.FilePath)||
                        j.ObjectKey!=start+Path.GetFileName(j.FilePath) && (String.IsNullOrEmpty(j.ObjectKey)||
                            !j.ObjectKey.StartsWith(start,StringComparison.Ordinal)||j.ObjectKey.Substring(start.Length).Contains("/"))||
                        j.Length<0||j.WriteTicks<=0)
                        throw new IOException("任务记录无效。");
                    if(j.Phase==JobPhase.Uploading){j.Phase=JobPhase.Uncertain;normalized=true;}
                    if(j.Phase==JobPhase.Signing){j.Phase=JobPhase.Uploaded;normalized=true;}
                }
                if(normalized)Save(d);
                return d;
            }
            finally {Array.Clear(clear,0,clear.Length);}
        }

        public static void Save(WorkspaceDocument state)
        {
            StoragePaths.PrivateDirectory(StoragePaths.Root);
            byte[] plain=Encoding.UTF8.GetBytes(Json().Serialize(state));
            string tmp=PathName+"."+Guid.NewGuid().ToString("N")+".tmp";
            try
            {
                byte[] ciphertext=ProtectedData.Protect(plain,null,DataProtectionScope.CurrentUser);
                if(ciphertext.Length>Limit)throw new IOException("任务文件超过大小限制。");
                using(var stream=new FileStream(tmp,FileMode.CreateNew,FileAccess.Write,FileShare.None,4096,FileOptions.WriteThrough))
                {stream.Write(ciphertext,0,ciphertext.Length);stream.Flush(true);}
                if(File.Exists(PathName))
                {
                    if((File.GetAttributes(PathName)&FileAttributes.ReparsePoint)!=0)throw new IOException("任务文件不能是链接。");
                    File.Replace(tmp,PathName,null);
                }
                else File.Move(tmp,PathName);
            }
            finally
            {
                Array.Clear(plain,0,plain.Length);
                if(File.Exists(tmp))File.Delete(tmp);
            }
        }

        public static void Transition(WorkspaceDocument state, UploadJob job, JobPhase next)
        {
            JobPhase former=job.Phase;
            job.Phase=next;
            try { Save(state); }
            catch { job.Phase=former;throw new JournalFailure(); }
        }
    }

    internal static class WorkerIsolation
    {
        private const uint KillOnJobClose=0x00002000;
        private static IntPtr lifetime;
        [StructLayout(LayoutKind.Sequential)]
        private struct BasicLimit
        {
            public long PerProcessUserTime,PerJobUserTime;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSet,MaximumWorkingSet;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass,SchedulingClass;
        }
        [StructLayout(LayoutKind.Sequential)]
        private struct IoCounters {public ulong ReadOps,WriteOps,OtherOps,ReadBytes,WriteBytes,OtherBytes;}
        [StructLayout(LayoutKind.Sequential)]
        private struct ExtendedLimit
        {
            public BasicLimit Basic;
            public IoCounters Io;
            public UIntPtr ProcessMemory,JobMemory,PeakProcess,PeakJob;
        }
        [DllImport("kernel32.dll",SetLastError=true,CharSet=CharSet.Unicode)] private static extern IntPtr CreateJobObject(IntPtr sa,string name);
        [DllImport("kernel32.dll",SetLastError=true)] private static extern bool SetInformationJobObject(IntPtr job,int infoClass,ref ExtendedLimit limit,uint length);
        [DllImport("kernel32.dll",SetLastError=true)] private static extern bool AssignProcessToJobObject(IntPtr job,IntPtr process);
        [DllImport("kernel32.dll")] private static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);
        public static bool Install()
        {
            if(lifetime!=IntPtr.Zero)return true;
            IntPtr handle=CreateJobObject(IntPtr.Zero,null); // Non-inheritable handle, inherited job membership.
            if(handle==IntPtr.Zero)return false;
            var l=new ExtendedLimit();
            l.Basic.LimitFlags=KillOnJobClose;
            if(!SetInformationJobObject(handle,9,ref l,(uint)Marshal.SizeOf(typeof(ExtendedLimit)))||
                !AssignProcessToJobObject(handle,GetCurrentProcess()))
            {CloseHandle(handle);return false;}
            // The OS closes this handle when the GUI dies, terminating any remaining children.
            lifetime=handle;
            return true;
        }
    }
}
