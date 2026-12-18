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


    public sealed class NamedTemplate
    {
        public string Name { get; set; }
        public ProfileRecord Profile { get; set; }
    }
    public enum ClosePreference { Ask, Exit, Background }
    public enum ThemePreference { System, Light, Dark }

    public sealed class TemplateBook
    {
        public int Version { get; set; }
        public string SelectedTemplate { get; set; }
        public ClosePreference CloseBehavior { get; set; }
        public ThemePreference Theme { get; set; }
        public List<NamedTemplate> Templates { get; set; }
        internal const int Limit=50;
        internal NamedTemplate Find(string name)
        { return Templates.FirstOrDefault(t=>String.Equals(t.Name,name,StringComparison.OrdinalIgnoreCase)); }
        internal static string CheckedName(string name)
        {
            name=(name??"").Trim();
            if(name.Length==0||name.Length>40||name.Any(Char.IsControl))throw new ArgumentException("模板名需要 1 到 40 个字符。");
            return name;
        }
        internal void SaveNamed(string name, Profile p)
        {
            name=CheckedName(name);
            NamedTemplate template=Find(name);
            if(template==null)
            {
                if(Templates.Count>=Limit)throw new ArgumentException("最多保存 50 个模板。");
                template=new NamedTemplate{Name=name};Templates.Add(template);
            }
            template.Profile=ProfileRecord.From(p);SelectedTemplate=template.Name;
        }
    }
    internal static class TemplateStore
    {
        const int Limit=1024*1024;
        static string PathName{get{return Path.Combine(StoragePaths.Root,"templates.dat");}}
        static JavaScriptSerializer Json(){return new JavaScriptSerializer{MaxJsonLength=Limit,RecursionLimit=16};}
        public static TemplateBook Load()
        {
            StoragePaths.PrivateDirectory(StoragePaths.Root);
            if(!File.Exists(PathName))
            {
                var blank=new TemplateBook{Version=1,Templates=new List<NamedTemplate>()};
                var prior=SettingsStore.Load();
                if(prior!=null){blank.SaveNamed("默认",prior);Save(blank);}
                return blank;
            }
            var f=new FileInfo(PathName);
            if(f.Length>Limit||(f.Attributes&FileAttributes.ReparsePoint)!=0)throw new IOException("模板文件不合法。");
            byte[] bytes=ProtectedData.Unprotect(File.ReadAllBytes(PathName),null,DataProtectionScope.CurrentUser);
            try
            {
                var d=Json().Deserialize<TemplateBook>(Encoding.UTF8.GetString(bytes));
                if(d==null||d.Version!=1||!Enum.IsDefined(typeof(ClosePreference),d.CloseBehavior)||d.Templates==null||d.Templates.Count>TemplateBook.Limit||
                    d.Templates.Select(x=>x.Name).Distinct(StringComparer.OrdinalIgnoreCase).Count()!=d.Templates.Count)
                    throw new IOException("模板文件不合法。");
                if(!Enum.IsDefined(typeof(ThemePreference),d.Theme))d.Theme=ThemePreference.System;
                foreach(var t in d.Templates){TemplateBook.CheckedName(t.Name);t.Profile.ToProfile();}
                return d;
            }
            finally{Array.Clear(bytes,0,bytes.Length);}
        }
        public static void Save(TemplateBook d)
        {
            StoragePaths.PrivateDirectory(StoragePaths.Root);
            byte[] bytes=Encoding.UTF8.GetBytes(Json().Serialize(d));
            string tmp=PathName+"."+Guid.NewGuid().ToString("N")+".tmp";
            try
            {
                byte[] sealedData=ProtectedData.Protect(bytes,null,DataProtectionScope.CurrentUser);
                if(sealedData.Length>Limit)throw new IOException("模板文件太大。");
                using(var output=new FileStream(tmp,FileMode.CreateNew,FileAccess.Write,FileShare.None,4096,FileOptions.WriteThrough))
                {output.Write(sealedData,0,sealedData.Length);output.Flush(true);}
                if(File.Exists(PathName))
                {
                    if((File.GetAttributes(PathName)&FileAttributes.ReparsePoint)!=0)throw new IOException("模板文件不能是链接。");
                    File.Replace(tmp,PathName,null);
                }
                else File.Move(tmp,PathName);
            }
            finally{Array.Clear(bytes,0,bytes.Length);if(File.Exists(tmp))File.Delete(tmp);}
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
