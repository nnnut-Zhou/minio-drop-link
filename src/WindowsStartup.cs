using System;
using System.IO;
using Microsoft.Win32;

namespace MinioDropLink
{
    internal static class WindowsStartup
    {
        internal const string InstallKey=@"Software\MinioDropLink";
        internal const string RunKey=@"Software\Microsoft\Windows\CurrentVersion\Run";
        internal const string RunName="MinioDropLink";

        internal static string Command(string path){return "\""+Path.GetFullPath(path)+"\" --startup";}
        static string Value(string subkey,string name)
        {
            using(var key=Registry.CurrentUser.OpenSubKey(subkey))
                return key==null?null:key.GetValue(name,null,RegistryValueOptions.DoNotExpandEnvironmentNames) as string;
        }
        internal static bool IsInstalled(string path)
        {
            try
            {
                var registered=Value(InstallKey,"InstalledExe");
                return File.Exists(path)&&!String.IsNullOrEmpty(registered)&&
                    String.Equals(Path.GetFullPath(path),Path.GetFullPath(registered),StringComparison.OrdinalIgnoreCase);
            }
            catch(System.Security.SecurityException){return false;}
            catch(UnauthorizedAccessException){return false;}
            catch(ArgumentException){return false;}
            catch(IOException){return false;}
            catch(NotSupportedException){return false;}
        }
        internal static bool IsEnabled(string path)
        {
            if(!IsInstalled(path))return false;
            try{return String.Equals(Value(RunKey,RunName),Command(path),StringComparison.OrdinalIgnoreCase);}
            catch(System.Security.SecurityException){return false;}
            catch(UnauthorizedAccessException){return false;}
            catch(IOException){return false;}
        }
        internal static void SetEnabled(string path,bool enabled)
        {
            if(!IsInstalled(path))throw new InvalidOperationException("开机启动仅支持安装版。");
            var command=Command(path);
            using(var key=enabled?Registry.CurrentUser.CreateSubKey(RunKey):Registry.CurrentUser.OpenSubKey(RunKey,true))
            {
                if(key==null){if(enabled)throw new IOException("无法打开启动设置。");return;}
                var prior=key.GetValue(RunName,null,RegistryValueOptions.DoNotExpandEnvironmentNames);
                bool ours=String.Equals(prior as string,command,StringComparison.OrdinalIgnoreCase);
                if(enabled)
                {
                    if(prior!=null&&!ours)throw new IOException("已存在另一条同名启动入口。");
                    key.SetValue(RunName,command,RegistryValueKind.String);
                }
                else if(ours)key.DeleteValue(RunName,false);
            }
        }
    }
}
