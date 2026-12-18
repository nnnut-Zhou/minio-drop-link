using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using MinioDropLink;

internal static class Smoke
{
    sealed class ProgressLog : IProgress<McProgress>
    {
        public readonly List<McProgress> Items=new List<McProgress>();
        public void Report(McProgress value){Items.Add(value);}
    }
    static void Check(bool condition,string label){if(!condition)throw new Exception(label);}
    static void ExpectFailure(Action action)
    {
        try{action();throw new Exception("expected a safe mc failure");}catch(McFailure){}
    }
    static void ExpectCancel(Action action)
    {
        try{action();throw new Exception("expected cancellation");}catch(OperationCanceledException){}
    }
    static string NewFixture(string path,int bytes)
    {
        using(FileStream f=File.Create(path)){f.SetLength(bytes);}return path;
    }

    static int Main(string[] args)
    {
        if(args.Length==3&&args[0]=="--worker")
        {
            if(!WorkerIsolation.Install())return 70;
            using(var child=Process.Start(new ProcessStartInfo(args[1],"--linger"){UseShellExecute=false,CreateNoWindow=true}))
            {
                File.WriteAllText(args[2],child.Id.ToString());child.WaitForExit();return 71;
            }
        }
        string temp=Path.Combine(Path.GetTempPath(),"mdl-recovery-qa-"+Guid.NewGuid().ToString("N"));
        try
        {
            StoragePaths.TestRoot=Path.Combine(temp,"protected-state");
            StoragePaths.Sweep();
            if(args.Length==3&&args[0]=="--real")return RealClient(temp,args[1],args[2]);
            FakeClient(temp,args[0]);
            return 0;
        }
        finally{if(Directory.Exists(temp))Directory.Delete(temp,true);}
    }

    static void FakeClient(string temp,string exe)
    {
        string trace=Path.Combine(temp,"trace.txt");
        string objectMark=Path.Combine(temp,"object.txt");
        Environment.SetEnvironmentVariable("MDL_TEST_TRACE",trace);
        Environment.SetEnvironmentVariable("MDL_TEST_OBJECT",objectMark);
        var original=new Profile("http://internal.test:9000","https://public.test","test-access","fake@+%_secret","test-bucket","现场 资料");
        var other=new Profile("https://other-lan.test","https://other-public.test","second-access","second-secret","other-bucket","另一个");
        SettingsStore.Save(original);
        var w=WorkspaceStore.Load();
        Check(w.SelectedTemplate=="默认"&&w.Find("默认").Profile.Secret==original.Secret,"v0.1 settings migration");
        w.Upsert("另一个模板",other);
        var j=UploadJob.New(NewFixture(Path.Combine(temp,"中文 空格 # 试验.bin"),1048576),original,"默认");
        Check(j.ObjectKey!=UploadJob.New(j.FilePath,original,"默认").ObjectKey,"unique key");
        w.Jobs.Add(j);
        WorkspaceStore.Transition(w,j,JobPhase.Uploading);
        var runner=new McRunner(exe);
        var frames=new ProgressLog();
        // The fake remote commits the object, then returns a failure before the GUI persists Uploaded.
        Environment.SetEnvironmentVariable("MDL_FAIL_AFTER_COMMIT","1");
        ExpectFailure(()=>runner.Upload(j.FilePath,original,j.ObjectKey,j.Id,frames,CancellationToken.None).GetAwaiter().GetResult());
        Environment.SetEnvironmentVariable("MDL_FAIL_AFTER_COMMIT",null);
        Check(frames.Items.Any(x=>x.Percent==25&&x.Speed=="2.00 MiB/s"&&x.Eta=="1s"),"real CR-delimited progress transport");
        Check(frames.Items.Any(x=>x.Percent==100&&x.Eta==""),"terminal progress isn't server confirmation");
        Check(McProgress.Parse("error: some host, some key")==null,"non-numeric diagnostic parsed");
        McProgress counted=McProgress.Parse("fixture : 512.00 KiB / 2.00 MiB 4.40 MiB/s");
        Check(counted!=null&&counted.Approximate&&counted.Percent==25&&counted.Speed=="4.40 MiB/s"&&counted.Eta=="","missing optional upstream percentage/ETA");

        var recovered=WorkspaceStore.Load();var r=recovered.Jobs.Single();
        Check(r.Phase==JobPhase.Uncertain&&recovered.SelectedTemplate=="另一个模板"&&recovered.Templates.Count==2,"crash restoration and template");
        Check(r.Snapshot.Secret==original.Secret&&r.Snapshot.ToProfile().Download.Host=="public.test","snapshot drifted to selected template");
        Check(r.ObjectKey==j.ObjectKey&&r.Id==j.Id,"upload identity changed at restart");
        Check(File.ReadAllLines(trace).Length==1,"load performed network operations");
        Profile p=r.Snapshot.ToProfile();
        Check(runner.IsCommitted(p,r.ObjectKey,r.Id,r.Length,CancellationToken.None).GetAwaiter().GetResult(),"matching metadata object was not recovered");
        Check(!runner.IsCommitted(p,r.ObjectKey,Guid.NewGuid().ToString("N"),r.Length,CancellationToken.None).GetAwaiter().GetResult(),"size-only false positive");
        Check(!runner.IsCommitted(p,r.ObjectKey,r.Id,r.Length+1,CancellationToken.None).GetAwaiter().GetResult(),"wrong-size false positive");
        WorkspaceStore.Transition(recovered,r,JobPhase.Uploaded);
        WorkspaceStore.Transition(recovered,r,JobPhase.Signing);
        Environment.SetEnvironmentVariable("MDL_WRONG_URL","1");
        ExpectFailure(()=>runner.Sign(p,r.ObjectKey,CancellationToken.None).GetAwaiter().GetResult());
        Environment.SetEnvironmentVariable("MDL_WRONG_URL",null);
        recovered=WorkspaceStore.Load();r=recovered.Jobs.Single();
        Check(r.Phase==JobPhase.Uploaded,"restart after failed/interrupted signing should leave uploaded");
        r.Link=runner.Sign(r.Snapshot.ToProfile(),r.ObjectKey,CancellationToken.None).GetAwaiter().GetResult();
        Check(SignedLink.Valid(r.Link,original,r.ObjectKey),"signed outcome mismatch");
        WorkspaceStore.Transition(recovered,r,JobPhase.Complete);
        var again=WorkspaceStore.Load();
        Check(again.Jobs.Single().Phase==JobPhase.Complete&&again.Jobs.Single().Link==null,"presigned URL was persisted");
        var rows=File.ReadAllLines(trace);
        Check(rows.Count(x=>x.StartsWith("cp|"))==1&&rows.All(x=>!x.Contains("other-bucket"))&&
             rows[0].Contains("中文 空格 # 试验.bin")&&rows.Any(x=>x=="sign|dlout/test-bucket/"+j.ObjectKey),"same object retry used wrong routing");
        var ciphertext=File.ReadAllBytes(Path.Combine(StoragePaths.Root,"workspace-v2.dat"));
        var raw=System.Text.Encoding.UTF8.GetString(ciphertext);
        Check(!raw.Contains(original.Secret)&&!raw.Contains(other.Secret)&&!raw.Contains(r.Link),"credential or link leaked into journal");
        File.AppendAllText(j.FilePath,"changed");
        Check(!j.MatchesFile(j.FilePath),"changed original accepted");

        using(var c=new CancellationTokenSource())
        {
            Environment.SetEnvironmentVariable("MDL_WAIT","1");c.CancelAfter(1300);
            ExpectCancel(()=>runner.Upload(j.FilePath,original,j.ObjectKey,j.Id,null,c.Token).GetAwaiter().GetResult());
            Environment.SetEnvironmentVariable("MDL_WAIT",null);
        }
        Check(Directory.GetDirectories(StoragePaths.Sessions).Length==0,"mc temporary sessions were not cleaned");

        string marker=Path.Combine(temp,"pid.txt");
        string self=typeof(Smoke).Assembly.Location;
        using(var worker=Process.Start(new ProcessStartInfo(self,"--worker "+McRunner.Quote(exe)+" "+McRunner.Quote(marker))
            {UseShellExecute=false,CreateNoWindow=true}))
        {
            for(int i=0;i<80&&(!File.Exists(marker)||new FileInfo(marker).Length==0)&&!worker.HasExited;i++)Thread.Sleep(100);
            Check(!worker.HasExited&&File.Exists(marker),"Windows job child wasn't started");
            using(var child=Process.GetProcessById(Int32.Parse(File.ReadAllText(marker))))
            {
                worker.Kill();Check(worker.WaitForExit(5000)&&child.WaitForExit(5000),"orphan mc remained after abrupt GUI death");
            }
        }
        Console.WriteLine("PASS: migration, named profile isolation, failure after remote commit, restart and metadata/size check, sign-only retry, missing/changed source, DPAPI, cancellation and Windows job kill-on-close.");
    }

    static int RealClient(string temp,string exe,string endpoint)
    {
        var p=new Profile(endpoint,"https://public.test","fixture-key","fixture-secret","test-bucket","fixture");
        string file=NewFixture(Path.Combine(temp,"合成 源.bin"),10*1024*1024);
        var job=UploadJob.New(file,p,"fixture");
        var client=new McRunner(exe);
        var output=new ProgressLog();
        client.Upload(file,p,job.ObjectKey,job.Id,output,CancellationToken.None).GetAwaiter().GetResult();
        Check(output.Items.Any(q=>q.Percent>0&&q.Percent<100&&!String.IsNullOrEmpty(q.Speed)),"real pinned mc emitted no intermediate progress/speed");
        Check(output.Items.Any(q=>q.Approximate&&q.Percent>0&&q.Percent<100),"real pinned mc counters without native percent were not parsed");
        Check(client.IsCommitted(p,job.ObjectKey,job.Id,job.Length,CancellationToken.None).GetAwaiter().GetResult(),"real pinned mc couldn't verify object metadata");
        Console.WriteLine("PASS: pinned Windows mc on loopback with throttled synthetic upload, live counters and speed through redirected stdout, and remote task ID via HEAD.");
        return 0;
    }
}
