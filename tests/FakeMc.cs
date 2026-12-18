using System;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Web.Script.Serialization;

internal static class FakeMc
{
    static int Main(string[] args)
    {
        Console.OutputEncoding=new UTF8Encoding(false);
        string ln=Environment.GetEnvironmentVariable("MDL_TEST_TRACE");
        bool cp=args.Length==8&&args[5]=="cp";
        bool share=args.Length==10&&args[5]=="share"&&args[6]=="download"&&args[7]=="--expire"&&args[8]=="24h";
        if(!cp&&!share)return 2;
        if(ln==null||args[0]!="--config-dir"||!Directory.Exists(args[1])||
            Environment.GetEnvironmentVariable("MC_UPDATE")!="off"||Environment.GetEnvironmentVariable("MINIO_UPDATE")!="off"||
            Environment.GetEnvironmentVariable("NO_PROXY")!="*")return 3;
        if(cp && (Environment.GetEnvironmentVariable("MC_HOST_dlin")!="http://test-access:fake@+%_secret@internal.test:9000"||
                Environment.GetEnvironmentVariable("MC_HOST_dlout")!=null||
                !File.Exists(args[6])||!args[7].StartsWith("dlin/test-bucket/")))return 4;
        if(share && (Environment.GetEnvironmentVariable("MC_HOST_dlout")!="https://test-access:fake@+%_secret@public.test"||
                Environment.GetEnvironmentVariable("MC_HOST_dlin")!=null||!args[9].StartsWith("dlout/test-bucket/")))return 5;
        if(Environment.GetEnvironmentVariable("MDL_TEST_WAIT")=="1")Thread.Sleep(30000);
        if(cp) File.AppendAllText(ln,"cp|"+args[6]+"|"+args[7]+Environment.NewLine);
        else
        {
            string target=args[9];
            string domain=Environment.GetEnvironmentVariable("MDL_TEST_WRONG_URL")=="1"?"evil.test":"public.test";
            string canonical=String.Join("/",target.Substring("dlout/".Length).Split('/').Select(Uri.EscapeDataString));
            string url="https://"+domain+"/"+canonical+"?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Date=20261218T123000Z&X-Amz-Expires=86400&X-Amz-Credential=test%2Ftest&X-Amz-SignedHeaders=host&X-Amz-Signature="+new string('a',64);
            File.AppendAllText(ln,"share|"+target+Environment.NewLine);
            File.WriteAllText(Path.Combine(args[1],"sample-share-file"),url);
            Console.WriteLine("{\n \"status\": \"success\",\n \"share\": "+new JavaScriptSerializer().Serialize(url)+"\n}");
        }
        return 0;
    }
}
