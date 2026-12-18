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
        if(args.Length==1&&args[0]=="--linger"){Thread.Sleep(60000);return 9;}
        Console.OutputEncoding=new UTF8Encoding(false);
        string trace=Environment.GetEnvironmentVariable("MDL_TEST_TRACE");
        string marker=Environment.GetEnvironmentVariable("MDL_TEST_OBJECT");
        int i=Array.FindIndex(args,x=>x=="cp"||x=="stat"||x=="share");
        if(i<0||trace==null||marker==null||args[0]!="--config-dir"||!Directory.Exists(args[1])||
            Environment.GetEnvironmentVariable("MC_UPDATE")!="off"||Environment.GetEnvironmentVariable("MINIO_UPDATE")!="off"||
            Environment.GetEnvironmentVariable("NO_PROXY")!="*")return 3;
        bool cp=args[i]=="cp",stat=args[i]=="stat";
        if(cp)
        {
            if(args.Contains("--json")||args.Length!=i+5||args[i+1]!="--attr"||!args[i+2].StartsWith("mdl-job=")||
                !File.Exists(args[i+3])||!args[i+4].StartsWith("dlin/test-bucket/"))return 4;
        }
        else if(!args.Contains("--json"))return 5;
        string alias=Environment.GetEnvironmentVariable(cp||stat?"MC_HOST_dlin":"MC_HOST_dlout");
        if(alias!=(cp||stat?"http://test-access:fake@+%_secret@internal.test:9000":"https://test-access:fake@+%_secret@public.test"))return 6;
        if(Environment.GetEnvironmentVariable(cp||stat?"MC_HOST_dlout":"MC_HOST_dlin")!=null)return 6;
        if(Environment.GetEnvironmentVariable("MDL_WAIT")=="1")Thread.Sleep(30000);
        if(cp)
        {
            string target=args[i+4];
            File.AppendAllText(trace,"cp|"+args[i+3]+"|"+target+Environment.NewLine);
            Console.Write("\r\u001b[32mfixture : 256.00 KiB / 1.00 MiB [=> ] 25.00% 2.00 MiB/s 1s\u001b[0m\r");
            Console.Write("\rfixture : 1.00 MiB / 1.00 MiB [==] 100.00% 4.00 MiB/s 2s\r");
            Console.Out.Flush();
            File.WriteAllLines(marker,new[]{target,args[i+2].Substring("mdl-job=".Length),new FileInfo(args[i+3]).Length.ToString()});
            return Environment.GetEnvironmentVariable("MDL_FAIL_AFTER_COMMIT")=="1"?9:0;
        }
        var actual=File.ReadAllLines(marker);
        var json=new JavaScriptSerializer();
        if(stat)
        {
            if(args.Length!=i+3||args[i+1]!="--no-list"||args[i+2]!=actual[0])return 8;
            Console.WriteLine("{\n \"status\":\"success\",\n \"type\":\"file\",\n \"size\":"+actual[2]+",\n \"metadata\":{\"x-amz-meta-mdl-job\":"+json.Serialize(actual[1])+"}\n}");
            return 0;
        }
        string targetForShare="dlout/"+actual[0].Substring("dlin/".Length);
        if(args.Length!=i+5||args[i+1]!="download"||args[i+2]!="--expire"||args[i+3]!="24h"||args[i+4]!=targetForShare)return 10;
        string host=Environment.GetEnvironmentVariable("MDL_WRONG_URL")=="1"?"evil.test":"public.test";
        string path=String.Join("/",targetForShare.Substring("dlout/".Length).Split('/').Select(Uri.EscapeDataString));
        string url="https://"+host+"/"+path+"?X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Date=20261218T123000Z&X-Amz-Expires=86400&X-Amz-Credential=test%2Ftest&X-Amz-SignedHeaders=host&X-Amz-Signature="+new string('a',64);
        File.AppendAllText(trace,"sign|"+targetForShare+Environment.NewLine);
        File.WriteAllText(Path.Combine(args[1],"temporary-share-file"),url);
        Console.WriteLine("{\n \"status\": \"success\",\n \"share\": "+json.Serialize(url)+"\n}");
        return 0;
    }
}
