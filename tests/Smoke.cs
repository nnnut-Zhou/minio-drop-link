using System;
using System.IO;
using System.Linq;
using System.Threading;
using System.Web.Script.Serialization;
using MinioDropLink;

internal static class Smoke
{
    static void Check(bool value,string description){if(!value)throw new Exception(description);}
    static int Main(string[] args)
    {
        string temp=Path.Combine(Path.GetTempPath(),"mdl-qa-"+Guid.NewGuid().ToString("N"));
        try
        {
            StoragePaths.TestRoot=Path.Combine(temp,"settings");
            StoragePaths.Sweep();
            string file=Path.Combine(temp,"中文 空格 # 试验.txt");
            string trace=Path.Combine(temp,"args.txt");
            File.WriteAllText(file,"synthetic fixture");
            Environment.SetEnvironmentVariable("MDL_TEST_TRACE",trace);
            Profile p=new Profile("http://internal.test:9000","https://public.test","test-access","fake@+%_secret","test-bucket","演示 前缀");
            SettingsStore.Save(p);
            string saved=File.ReadAllText(Path.Combine(StoragePaths.Root,"settings.json"));
            Check(!saved.Contains(p.Access)&&!saved.Contains(p.Secret),"settings leaked plaintext creds");
            Profile reload=SettingsStore.Load();
            Check(reload.Secret==p.Secret&&reload.Access==p.Access,"DPAPI roundtrip");
            string key=p.MakeObjectKey(file);
            Check(key!=p.MakeObjectKey(file)&&key.EndsWith("/中文 空格 # 试验.txt"),"unique object keys preserve the basename");
            var runner=new McRunner(args[0]);
            runner.Upload(file,p,key,CancellationToken.None).GetAwaiter().GetResult();
            string link=runner.Sign(p,key,CancellationToken.None).GetAwaiter().GetResult();
            Check(SignedLink.Valid(link,p,key),"signed link didn't pass exact host/key validation");
            Check(!SignedLink.Valid(link.Replace("public.test","evil.test"),p,key),"other host accepted");
            Check(!SignedLink.Valid(link,p,key+"/wrong"),"other object accepted");
            var rows=File.ReadAllLines(trace);
            Check(rows.Length==2,"expected two operations");
            Check(rows[0]=="cp|"+file+"|dlin/test-bucket/"+key,"upload Windows argument roundtrip");
            Check(rows[1]=="share|dlout/test-bucket/"+key,"signing key differs from uploaded object");
            Check(Directory.GetDirectories(StoragePaths.Sessions).Length==0,"mc sessions not cleared");
            Environment.SetEnvironmentVariable("MDL_TEST_WRONG_URL","1");
            try {runner.Sign(p,key,CancellationToken.None).GetAwaiter().GetResult();throw new Exception("wrong link was copied");}
            catch(McFailure){}
            Environment.SetEnvironmentVariable("MDL_TEST_WRONG_URL",null);
            using(var ct=new CancellationTokenSource())
            {
                ct.Cancel();
                try{runner.Upload(file,p,key,ct.Token).GetAwaiter().GetResult();throw new Exception("cancel ignored");}
                catch(OperationCanceledException){}
            }
            using(var ct=new CancellationTokenSource())
            {
                Environment.SetEnvironmentVariable("MDL_TEST_WAIT","1");
                ct.CancelAfter(2200);
                try{runner.Upload(file,p,key,ct.Token).GetAwaiter().GetResult();throw new Exception("child cancellation ignored");}
                catch(OperationCanceledException){}
                Environment.SetEnvironmentVariable("MDL_TEST_WAIT",null);
            }
            Check(Directory.GetDirectories(StoragePaths.Sessions).Length==0,"cancel left mc session files");
            try {new Profile("http://internal.test","http://public.test","test-access","test-secret","test-bucket","");throw new Exception("insecure public endpoint accepted");}
            catch(ArgumentException){}
            Console.WriteLine("PASS: Unicode mc args, internal/public aliases, signed URL host+key, DPAPI, failure/retry input, cancellation and cleanup.");
            return 0;
        }
        finally {if(Directory.Exists(temp))Directory.Delete(temp,true);}
    }
}
